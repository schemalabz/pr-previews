# The shared storage in a VM: access rules, limits, and cleanup, through the
# create and destroy scripts and the public address.
{ pkgs, module }:
let
  app = supportsStorage: pkgs.runCommand "storage-preview" { } ''
    mkdir -p $out/bin $out/share
    echo ready > $out/share/index.html
    ${pkgs.lib.optionalString supportsStorage "touch $out/share/storage"}
    cat > $out/bin/start <<EOF
    #!${pkgs.runtimeShell}
    env | grep '^S3_' > "\$PR_DIR/seen-by-app"
    exec ${pkgs.python3}/bin/python3 -m http.server "\$PORT" --directory ${placeholder "out"}/share
    EOF
    chmod +x $out/bin/start
  '';
  current = app true;
  old = app false;

  # Prints a presigned PUT of a public file, as the S3 client of an application makes it.
  presign = pkgs.writers.writePython3Bin "presign" { libraries = [ pkgs.python3Packages.boto3 ]; } ''
    import sys
    import boto3
    from botocore.config import Config
    url, key, secret = sys.argv[1:]
    scheme, _, host, bucket, name = url.split("/", 4)
    client = boto3.client(
        "s3", endpoint_url=f"{scheme}//{host}", region_name="fra-1",
        aws_access_key_id=key, aws_secret_access_key=secret,
        config=Config(signature_version="s3v4", s3={"addressing_style": "path"}))
    print(client.generate_presigned_url("put_object", Params={
        "Bucket": bucket, "Key": name, "ACL": "public-read"}, ExpiresIn=300))
  '';
in
{
  name = "pr-previews-storage";
  hostPkgs = pkgs;

  nodes.machine = { config, lib, ... }: {
    imports = [ module ];
    virtualisation = { writableStore = true; memorySize = 2048; diskSize = 4096; };
    networking.hosts."127.0.0.1" = [ "storage.preview.test" ];

    services.pr-previews = {
      enable = true;
      storage = {
        enable = true;
        host = "storage.preview.test";
        softLimit = 40;
        hardLimit = 160;
        minFreeDisk = 400;
        reserve = 40;
        volumeSize = 32;
      };
      projects.demo = {
        hostPattern = "pr-@id@.preview.test";
        basePort = 20000;
        startupTimeout = 30;
        # The settings of the preview must win over this storage.
        envFile = pkgs.writeText "shared.env" "S3_BUCKET=another-bucket\nS3_ACCESS_KEY_ID=another-key\n";
        storage.enable = true;
        storage.environment.S3_FORCE_PATH_STYLE = "true";
        storage.supported = _: _: ''test -e "$store_path/share/storage"'';
        startScript = _: _: ''
          export PR_DIR
          exec "$APP_DIR/bin/start"
        '';
      };
      # Its PR 7 is linked to PR 5 of demo, and other PRs as /tmp/link-<N> says.
      projects.worker = {
        hostPattern = "worker-pr-@id@.preview.test";
        basePort = 40000;
        startupTimeout = 30;
        storage.enable = true;
        storage.shareWith = _: _: ''
          if [ "$pr_num" = 7 ]; then echo demo-pr-5; fi
          if [ -f "/tmp/link-$pr_num" ]; then cat "/tmp/link-$pr_num"; fi
        '';
        startScript = _: _: ''
          export PR_DIR
          exec "$APP_DIR/bin/start"
        '';
      };
    };

    # Own certificates: no ACME in the sandbox.
    services.caddy.globalConfig = "local_certs";
    # The store of the VM is in memory, below the min-free of the module, so
    # each create would collect garbage.
    nix.settings.min-free = pkgs.lib.mkForce 0;
    # The test starts each sweep itself.
    systemd.timers.pr-previews-storage-sweep.enable = false;
    specialisation.larger.configuration.services.pr-previews.storage = {
      hardLimit = lib.mkForce 220;
      memoryMax = 1536;
    };
    environment.systemPackages = [ presign config.services.pr-previews.storage.package ];
    environment.etc."anchors/current".source = current;
    environment.etc."anchors/old".source = old;
  };

  testScript = ''
    current = "${current}"
    old = "${old}"
    BASE = "https://storage.preview.test"

    def env(project, pr):
        text = machine.succeed(f"cat /var/lib/{project}-previews/pr-{pr}/storage.env")
        return dict(line.split("=", 1) for line in text.splitlines())

    def upload(project, pr, key, mib=1, public=True, bucket=None):
        e = env(project, pr)
        bucket = bucket or e["S3_BUCKET"]
        acl = "-H 'x-amz-acl: public-read'" if public else ""
        machine.succeed(f"[ -f /tmp/{mib}.bin ] || head -c {mib}M /dev/urandom > /tmp/{mib}.bin")
        return machine.succeed(
            f"curl -sk -o /dev/null -w '%{{http_code}}' --aws-sigv4 aws:amz:fra-1:s3 "
            f"-H 'x-amz-content-sha256: UNSIGNED-PAYLOAD' {acl} "
            f"--user {e['S3_ACCESS_KEY_ID']}:{e['S3_SECRET_ACCESS_KEY']} -T /tmp/{mib}.bin {BASE}/{bucket}/{key}"
        )

    def read(path):
        return machine.succeed(f"curl -sk -o /dev/null -w '%{{http_code}}' {BASE}/{path}")

    def request(project, pr, method, path):
        e = env(project, pr)
        return machine.succeed(
            f"curl -sk -o /dev/null -w '%{{http_code}}' --aws-sigv4 aws:amz:fra-1:s3 -X {method} "
            f"-H 'x-amz-content-sha256: UNSIGNED-PAYLOAD' "
            f"--user {e['S3_ACCESS_KEY_ID']}:{e['S3_SECRET_ACCESS_KEY']} {BASE}/{path}"
        )

    def buckets():
        # A failed call must not look like a bucket that is gone.
        return machine.succeed("pr-previews-storage list")

    def size_of_files():
        return int(machine.succeed("df -m --output=size /var/lib/pr-previews-storage/files | tail -1"))

    def memory():
        # From the running server and the kernel, in MiB: the target, then the limit.
        pid = machine.succeed("systemctl show -P MainPID pr-previews-storage.service").strip()
        target = machine.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ | sed -n 's/^GOMEMLIMIT=//p'").strip()
        assert target.endswith("KiB"), f"the server has no memory target: '{target}'"
        limit = machine.succeed("cat /sys/fs/cgroup/system.slice/pr-previews-storage.service/memory.max")
        return int(target.removesuffix("KiB")) / 1024, int(limit) / 1024 ** 2

    def healthy_boot():
        machine.wait_for_unit("multi-user.target")
        machine.wait_for_unit("caddy.service")
        machine.wait_for_unit("pr-previews-storage.service")
        machine.succeed("systemctl is-active local-fs.target")
        machine.fail("journalctl -b | grep 'ordering cycle'")

    def sweep():
        machine.succeed("systemctl start pr-previews-storage-sweep.service")

    healthy_boot()

    with subtest("a preview gets a bucket, and its app gets the settings"):
        machine.succeed(f"demo-preview-create 5 {current} >&2")
        machine.succeed(f"demo-preview-create 6 {current} >&2")
        seen = machine.succeed("cat /var/lib/demo-previews/pr-5/seen-by-app")
        assert "S3_BUCKET=demo-pr-5" in seen and f"S3_ENDPOINT={BASE}" in seen, seen
        assert "S3_FORCE_PATH_STYLE=true" in seen, seen
        assert "another" not in seen, seen
        machine.succeed("demo-preview-create 5 x --help | grep -e --large-files")
        assert machine.succeed("stat -c %a /var/lib/demo-previews/pr-5/storage.env").strip() == "600"

    with subtest("a public file opens for everyone, a private file does not"):
        assert upload("demo", 5, "a.bin") == "200"
        assert read("demo-pr-5/a.bin") == "200"
        assert upload("demo", 5, "minutes.bin", public=False) == "200"
        assert read("demo-pr-5/minutes.bin") == "403"
        assert read("demo-pr-5/") == "403"

    with subtest("the key of a preview does not reach another bucket"):
        # Each right alone: one request with more than one can fail for another reason.
        assert request("demo", 5, "GET", "demo-pr-5/minutes.bin") == "200"
        assert request("demo", 6, "GET", "demo-pr-5/minutes.bin") == "403"
        assert request("demo", 6, "DELETE", "demo-pr-5/minutes.bin") == "403"
        assert upload("demo", 6, "x.bin", public=False, bucket="demo-pr-5") == "403"
        assert upload("demo", 6, "x.bin", bucket="demo-pr-5") == "403"
        assert request("demo", 5, "GET", "demo-pr-5/minutes.bin") == "200"
        assert upload("demo", 6, "own.bin") == "200"

    with subtest("the server has its own user, which reaches the files and no key"):
        pid = machine.succeed("systemctl show -P MainPID pr-previews-storage.service").strip()
        assert machine.succeed(f"ps -o user:32= -p {pid}").strip() == "pr-previews-storage"
        for user in ("pr-previews-storage", "preview"):
            machine.fail(f"runuser -u {user} -- cat /var/lib/pr-previews-storage/buckets/demo-pr-5/key")
            machine.fail(f"runuser -u {user} -- cat /var/lib/pr-previews-storage/admin.env")
        machine.fail("runuser -u preview -- ls /var/lib/pr-previews-storage/files")

    with subtest("the server has a memory target below its limit"):
        target, limit = memory()
        assert 0 < target < limit == 1024, f"{target} of {limit}"

    with subtest("a browser on another origin can upload"):
        preflight = machine.succeed(
            f"curl -sk -D - -o /dev/null -X OPTIONS -H 'Origin: https://pr-5.preview.test' "
            f"-H 'Access-Control-Request-Method: PUT' -H 'Access-Control-Request-Headers: content-type,x-amz-acl' "
            f"{BASE}/demo-pr-5/browser.pdf"
        ).lower()
        assert "access-control-allow-origin: https://pr-5.preview.test" in preflight, preflight
        assert "x-amz-acl" in preflight, preflight
        # The signature is in the address, as a presigned URL has it.
        e = env("demo", 5)
        url = machine.succeed(
            f"presign '{BASE}/demo-pr-5/browser.pdf' {e['S3_ACCESS_KEY_ID']} {e['S3_SECRET_ACCESS_KEY']}"
        ).strip()
        status = machine.succeed(
            f"curl -sk -o /dev/null -w '%{{http_code}}' -H 'Origin: https://pr-5.preview.test' "
            f"-H 'x-amz-acl: public-read' -T /tmp/1.bin '{url}'"
        )
        assert status == "200", status
        assert read("demo-pr-5/browser.pdf") == "200"

    with subtest("a new deploy keeps the files and the key"):
        before = env("demo", 5)
        machine.succeed(f"demo-preview-create 5 {current} >&2")
        assert env("demo", 5) == before
        assert read("demo-pr-5/a.bin") == "200"

    with subtest("linked previews share the files until both are gone"):
        machine.succeed(f"worker-preview-create 7 {current} >&2")
        assert env("worker", 7)["S3_BUCKET"] == "demo-pr-5"
        assert upload("worker", 7, "result.bin") == "200"
        machine.succeed("demo-preview-destroy 5 >&2")
        assert read("demo-pr-5/a.bin") == "200"
        assert upload("worker", 7, "later.bin") == "200"
        machine.succeed("worker-preview-destroy 7 >&2")
        assert read("demo-pr-5/a.bin") in ("403", "404")
        assert "demo-pr-5" not in buckets()
        machine.succeed("test ! -e /var/lib/pr-previews-storage/buckets/demo-pr-5")
        assert read("demo-pr-6/own.bin") == "200"

    with subtest("a link that comes later keeps the old files until the preview goes away"):
        machine.succeed(f"worker-preview-create 11 {current} >&2")
        assert upload("worker", 11, "before.bin") == "200"
        machine.succeed("echo demo-pr-6 > /tmp/link-11")
        machine.succeed(f"worker-preview-create 11 {current} >&2")
        assert env("worker", 11)["S3_BUCKET"] == "demo-pr-6"
        assert read("worker-pr-11/before.bin") == "200"
        machine.succeed("worker-preview-destroy 11 >&2")
        assert read("worker-pr-11/before.bin") in ("403", "404")
        assert read("demo-pr-6/own.bin") == "200"

    with subtest("the sweep keeps a linked bucket while one of its previews is left"):
        machine.succeed("echo demo-pr-12 > /tmp/link-13")
        machine.succeed(f"demo-preview-create 12 {current} >&2")
        machine.succeed(f"worker-preview-create 13 {current} >&2")
        assert upload("worker", 13, "shared.bin") == "200"
        machine.succeed("systemctl stop demo-preview@20012 && rm -rf /var/lib/demo-previews/pr-12")
        sweep()
        assert read("demo-pr-12/shared.bin") == "200"
        machine.succeed("worker-preview-destroy 13 >&2")
        assert read("demo-pr-12/shared.bin") in ("403", "404")

    with subtest("the sweep removes the files that an interrupted destroy left"):
        machine.succeed(f"demo-preview-create 14 {current} >&2")
        assert upload("demo", 14, "left.bin") == "200"
        machine.succeed("rm /var/lib/pr-previews-storage/buckets/demo-pr-14/users/demo-pr-14")
        machine.succeed("systemctl stop demo-preview@20014 && rm -rf /var/lib/demo-previews/pr-14")
        sweep()
        assert read("demo-pr-14/left.bin") in ("403", "404")
        assert "demo-pr-14" not in buckets()

    with subtest("the sweep removes the files of a preview that went away without destroy"):
        machine.succeed(f"demo-preview-create 8 {current} >&2")
        assert upload("demo", 8, "left.bin") == "200"
        machine.succeed("systemctl stop demo-preview@20008 && rm -rf /var/lib/demo-previews/pr-8")
        sweep()
        assert read("demo-pr-8/left.bin") in ("403", "404")
        assert read("demo-pr-6/own.bin") == "200"

    with subtest("a build without support gets no key"):
        machine.succeed(f"demo-preview-create 9 {old} >&2")
        e = env("demo", 9)
        assert e["S3_ACCESS_KEY_ID"] == "" and "S3_BUCKET" not in e and "S3_FORCE_PATH_STYLE" not in e, e
        assert "demo-pr-9" not in buckets()
        machine.succeed("demo-preview-destroy 9 >&2")

    with subtest("below the soft limit, the files of one preview do not stop the uploads of another"):
        machine.succeed(f"demo-preview-create 18 {current} >&2")
        machine.succeed(f"demo-preview-create 19 {current} >&2")
        assert upload("demo", 19, "video.bin", mib=30) == "200"
        # The sweep must see these files, or the test proves nothing.
        machine.wait_until_succeeds(
            r"[ $(pr-previews-storage list | grep -oP 'demo-pr-19\s.*size:\K\d+') -ge $((30 * 1024 * 1024)) ]", timeout=60)
        sweep()
        machine.succeed(f"demo-preview-create 20 {current} >&2")
        assert upload("demo", 18, "older.bin") == "200"
        assert upload("demo", 20, "newer.bin") == "200"
        for pr in (18, 19, 20):
            machine.succeed(f"demo-preview-destroy {pr} >&2")

    with subtest("over the soft limit only a preview with --large-files takes uploads"):
        machine.succeed(f"demo-preview-create 10 {current} >&2")
        assert upload("demo", 10, "video.bin", mib=45) == "200"
        # The server counts a new file some seconds after the upload.
        machine.wait_until_succeeds(
            "systemctl start pr-previews-storage-sweep.service"
            " && test -e /var/lib/pr-previews-storage/buckets/demo-pr-6/readonly", timeout=60)
        assert upload("demo", 6, "refused.bin") == "403"
        assert upload("demo", 10, "refused.bin") == "403"
        assert read("demo-pr-10/video.bin") == "200"
        assert read("demo-pr-6/own.bin") == "200"
        machine.succeed(f"demo-preview-create 10 {current} --large-files >&2")
        assert upload("demo", 10, "more.bin", mib=20) == "200"
        assert upload("demo", 6, "refused.bin") == "403"

    with subtest("a host with little free space stops every upload, and only uploads"):
        free = int(machine.succeed("df -m --output=avail / | tail -1"))
        machine.succeed(f"fallocate -l {free - 300}M /var/filler")
        sweep()
        assert upload("demo", 6, "refused.bin") == "403"
        assert upload("demo", 10, "refused.bin") == "403"
        assert read("demo-pr-10/video.bin") == "200"
        machine.succeed(f"demo-preview-create 17 {current} >&2")
        machine.succeed("demo-preview-destroy 17 >&2")
        machine.succeed("rm /var/filler")
        sweep()
        assert upload("demo", 10, "after-low-disk.bin") == "200"
        assert upload("demo", 6, "refused.bin") == "403"

    with subtest("the image is a hard stop, and the previews continue to run"):
        codes = [upload("demo", 10, f"fill-{i}.bin", mib=20) for i in range(8)]
        assert "200" in codes and codes[-1] == "500", codes
        assert read("demo-pr-10/video.bin") == "200"
        machine.succeed("curl -sf http://127.0.0.1:20006/ && curl -sf http://127.0.0.1:20010/")

    with subtest("closing a preview gives the space back"):
        used = int(machine.succeed("du -m /var/lib/pr-previews-storage/files.img | cut -f1"))
        machine.succeed("demo-preview-destroy 10 >&2")
        # The server looks at the free space of the image once a minute.
        for _ in range(9):
            code = upload("demo", 6, "again.bin", mib=20)
            if code == "200":
                break
            machine.sleep(10)
        assert code == "200", code
        machine.succeed("sync; fstrim /var/lib/pr-previews-storage/files")
        after = int(machine.succeed("du -m /var/lib/pr-previews-storage/files.img | cut -f1"))
        assert after < used - 60, f"{used} -> {after} MiB on the disk of the host"

    with subtest("the files stay after a restart of the server"):
        machine.succeed("systemctl restart pr-previews-storage.service")
        machine.wait_until_succeeds("pr-previews-storage list | grep demo-pr-6")
        machine.wait_until_succeeds(f"curl -skf -o /dev/null {BASE}/demo-pr-6/own.bin")
        machine.succeed("systemctl start pr-previews-storage-sweep.service; sleep 2")
        assert upload("demo", 6, "after-restart.bin") == "200"

    # The server saves its change log once a minute. At a start it reads the last
    # minute of that log again, and a change that is not in it is lost. A normal
    # stop loses it only when it is slow; a kill always does. So the first change
    # comes shortly before a save and the second one right after it, and then the
    # server starts with the first one. A repair proves nothing when the wrong
    # state does not show, so the test needs it.
    def lose_a_change(before, first, second, wrong):
        for _ in range(3):
            before()
            restart_server()
            # Any change of a rule, to see when the server saves. The next save is
            # a minute later.
            saved = change_log()
            weed_shell("fs.configure -locationPrefix=/probe/ -readOnly=true -apply")
            weed_shell("fs.configure -locationPrefix=/probe/ -delete -apply")
            wait_for_save(saved)
            machine.sleep(45)
            saved = change_log()
            first()
            wait_for_save(saved)
            second()
            machine.succeed("systemctl kill -s KILL pr-previews-storage.service")
            restart_server()
            # The server can answer some seconds before it has read its log.
            machine.sleep(20)
            code = upload("demo", 6, "early.bin")
            machine.log(f"first upload after the restart: {code}, the wrong state is {wrong}")
            if code == wrong:
                return
        raise Exception("the server never lost a change, so this test proves nothing")

    def weed_shell(command):
        return machine.succeed(
            f"echo '{command}' | weed shell -master=127.0.0.1:13501.13511 -filer=127.0.0.1:13503.13513")

    def change_log():
        # An error before the first save of the server's life: also a state.
        return machine.execute(
            "echo 'fs.du /topics/.system/log' | weed shell -master=127.0.0.1:13501.13511 -filer=127.0.0.1:13503.13513")[1]

    def wait_for_save(before):
        for _ in range(100):
            if change_log() != before:
                return
            machine.sleep(1)
        raise Exception("the server did not save its change log")

    def restart_server():
        machine.succeed("systemctl restart pr-previews-storage.service")
        machine.wait_until_succeeds("pr-previews-storage list | grep demo-pr-6", timeout=120)

    def fill_host():
        free = int(machine.succeed("df -m --output=avail / | tail -1"))
        machine.succeed(f"[ -e /var/filler ] || fallocate -l {free - 300}M /var/filler")
        sweep()

    def free_host():
        machine.succeed("rm -f /var/filler")
        sweep()

    with subtest("a bucket that opened just before a restart of the server is open after a sweep"):
        lose_a_change(before=free_host, first=fill_host, second=free_host, wrong="403")
        sweep()
        assert upload("demo", 6, "repaired.bin") == "200"

    with subtest("the repair runs once for a start of the server, and leaves nothing behind"):
        machine.sleep(60)
        sweep()
        assert upload("demo", 6, "still-open.bin") == "200"
        written = machine.succeed("stat -c %y /var/lib/pr-previews-storage/refreshed")
        machine.sleep(2)
        sweep()
        assert machine.succeed("stat -c %y /var/lib/pr-previews-storage/refreshed") == written
        rules = weed_shell("fs.configure")
        assert "locations" in rules and "refresh" not in rules, rules

    with subtest("a bucket that closed just before a restart of the server is closed after a sweep"):
        lose_a_change(before=fill_host, first=free_host, second=fill_host, wrong="200")
        sweep()
        assert upload("demo", 6, "refused.bin") == "403"
        free_host()
        assert upload("demo", 6, "open-again.bin") == "200"

    with subtest("a destroy during a restart of the server waits for it"):
        machine.succeed(f"demo-preview-create 15 {current} >&2")
        assert upload("demo", 15, "x.bin") == "200"
        machine.succeed("systemctl restart --no-block pr-previews-storage.service; sleep 5")
        machine.succeed("demo-preview-destroy 15 > /tmp/destroy.log 2>&1")
        machine.fail("grep -i warning /tmp/destroy.log")
        assert "demo-pr-15" not in buckets()

    with subtest("a deploy at any moment of a restart of the server succeeds"):
        for delay in ("0", "0.3", "0.6", "1", "10"):
            machine.succeed(f"systemctl restart --no-block pr-previews-storage.service; sleep {delay}")
            machine.succeed(f"demo-preview-create 6 {current} >&2")

    with subtest("a larger hardLimit grows the image, also after a growth that failed"):
        before = size_of_files()
        machine.succeed("/run/booted-system/specialisation/larger/bin/switch-to-configuration test >&2")
        machine.wait_until_succeeds("pr-previews-storage list | grep demo-pr-6", timeout=120)
        grown = size_of_files()
        assert grown > before + 40, f"{before} -> {grown}"
        assert memory() == (1152, 1536), "the memory target does not follow memoryMax"
        assert read("demo-pr-6/own.bin") == "200"
        # The state after a growth that stopped behind truncate.
        machine.succeed("systemctl stop pr-previews-storage.service")
        machine.succeed("systemctl stop 'var-lib-pr\\x2dpreviews\\x2dstorage-files.mount'")
        machine.succeed("truncate -s 260M /var/lib/pr-previews-storage/files.img")
        machine.succeed("systemctl restart pr-previews-storage-prepare.service")
        machine.succeed("systemctl start pr-previews-storage.service")
        machine.wait_until_succeeds("pr-previews-storage list | grep demo-pr-6", timeout=120)
        assert size_of_files() > grown + 20, f"{grown} -> {size_of_files()}"
        assert read("demo-pr-6/own.bin") == "200"

    with subtest("the storage is healthy after a restart of the host"):
        machine.shutdown()
        machine.start()
        healthy_boot()
        machine.wait_until_succeeds(f"curl -skf -o /dev/null {BASE}/demo-pr-6/own.bin", timeout=120)
        machine.succeed("systemctl start demo-preview@20006")
        machine.wait_until_succeeds("curl -sf http://127.0.0.1:20006/")

    # Not earlier: from here on the clock of the machine is a day ahead.
    with subtest("the sweep removes an upload that nobody finished for a day, and no other file"):
        e = env("demo", 6)
        s3 = (
            f"curl -sk --aws-sigv4 aws:amz:fra-1:s3 -H 'x-amz-content-sha256: UNSIGNED-PAYLOAD' "
            f"--user {e['S3_ACCESS_KEY_ID']}:{e['S3_SECRET_ACCESS_KEY']}"
        )

        def start_upload(key):
            # One part arrives. The result is the address of the upload.
            answer = machine.succeed(
                f"{s3} -X POST -H 'x-amz-acl: public-read' '{BASE}/demo-pr-6/{key}?uploads='")
            upload_id = answer.split("<UploadId>")[1].split("</UploadId>")[0]
            machine.succeed(
                f"{s3} -f -T /tmp/1.bin '{BASE}/demo-pr-6/{key}?partNumber=1&uploadId={upload_id}'")
            return f"{BASE}/demo-pr-6/{key}?uploadId={upload_id}"

        def parts(address):
            return machine.succeed(f"{s3} -o /dev/null -w '%{{http_code}}' '{address}'")

        finished = start_upload("in-parts.bin")
        etag = machine.succeed("md5sum < /tmp/1.bin").split()[0]
        machine.succeed(
            f"{s3} -f -X POST -d '<CompleteMultipartUpload><Part><PartNumber>1</PartNumber>"
            f"<ETag>{etag}</ETag></Part></CompleteMultipartUpload>' '{finished}'")
        unfinished = start_upload("unfinished.bin")
        # The bucket is read-only, as it is when such uploads fill the storage.
        fill_host()
        assert upload("demo", 6, "refused.bin") == "403"
        assert parts(unfinished) == "200"
        machine.succeed("date -s '+13 hours'")
        sweep()
        assert parts(unfinished) == "200"
        machine.succeed("date -s '+12 hours'")
        sweep()
        assert parts(unfinished) == "404"
        free_host()
        assert read("demo-pr-6/own.bin") == "200"
        machine.succeed(f"curl -skf {BASE}/demo-pr-6/in-parts.bin | cmp - /tmp/1.bin")

    with subtest("a cleanup of uploads that fails does not stop the limits"):
        machine.succeed(
            "sed 's/s3.clean.uploads/no.such.command/' $(readlink -f $(type -P pr-previews-storage)) > /tmp/failing-sweep",
            "grep no.such.command /tmp/failing-sweep",
        )
        free = int(machine.succeed("df -m --output=avail / | tail -1"))
        machine.succeed(f"fallocate -l {free - 300}M /var/filler")
        machine.fail("bash /tmp/failing-sweep sweep >&2")
        assert upload("demo", 6, "refused.bin") == "403"
        free_host()
        assert upload("demo", 6, "after-failure.bin") == "200"

    with subtest("a server that crash-loops does not block the scripts"):
        machine.succeed(
            "mkdir -p /run/systemd/system/pr-previews-storage.service.d",
            "printf '[Service]\\nExecStart=\\nExecStart=/run/current-system/sw/bin/false\\n'"
            " > /run/systemd/system/pr-previews-storage.service.d/crash.conf",
            "systemctl daemon-reload; systemctl restart pr-previews-storage.service || true",
        )
        machine.succeed("(timeout 200 demo-preview-destroy 16; echo $? > /tmp/destroy-status) > /tmp/crash.log 2>&1 &")
        machine.succeed("start=$(date +%s); ! timeout 90 pr-previews-storage list >&2; [ $(($(date +%s) - start)) -lt 90 ]")
        machine.wait_until_succeeds("grep -v 124 /tmp/destroy-status", timeout=100)
        machine.succeed("rm -r /run/systemd/system/pr-previews-storage.service.d; systemctl daemon-reload")
        machine.succeed("systemctl reset-failed pr-previews-storage; systemctl restart pr-previews-storage")
        machine.wait_until_succeeds("pr-previews-storage list | grep demo-pr-6", timeout=120)

    with subtest("a deploy without a storage server fails and keeps the preview running"):
        machine.succeed("systemctl stop pr-previews-storage.service")
        machine.fail(f"demo-preview-create 6 {current} >&2")
        machine.succeed("curl -sf http://127.0.0.1:20006/")
  '';
}
