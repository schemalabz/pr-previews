# Shared S3 storage for previews: one SeaweedFS server on the host, one bucket
# per preview. The files sit in an image file of a fixed size. The image takes
# disk space only for the files in it, so the sweep also looks at the free
# space of the host. It runs once a minute: a fast upload can pass it.
#
# `pr-previews-storage` owns every change (attach, detach, sweep). It keeps its
# records outside the image, under /var/lib/pr-previews-storage:
#   buckets/<bucket>/key            the access key pair of the bucket
#   buckets/<bucket>/users/<user>   one file per preview that uses the bucket;
#                                   it holds the instance directory
#   buckets/<bucket>/large/<user>   the preview may go over the soft limit
#   buckets/<bucket>/readonly       the sweep stopped writes to the bucket
# A bucket goes away when its last user does.
{ lib, pkgs, topCfg, allProjects }:
with lib;
let
  cfg = topCfg.storage;
  ports = {
    s3 = cfg.basePort;
    master = cfg.basePort + 1;
    volume = cfg.basePort + 2;
    filer = cfg.basePort + 3;
  };
  grpc = port: port + 10;
  weed = getExe' cfg.package "weed";
  stateDir = "/var/lib/pr-previews-storage";
  serverUser = "pr-previews-storage";
  users = filterAttrs (_: p: p.storage.enable) allProjects;

  serverDir = pkgs.writeTextDir "master.toml" ''
    # One volume at a time for a bucket. By default the first bucket reserves
    # several, and buckets that come later find no space.
    [master.volume_growth]
    copy_1 = 1
    copy_2 = 1
    copy_3 = 1
    copy_other = 1
  '';

  prepare = pkgs.writeShellApplication {
    name = "pr-previews-storage-prepare";
    runtimeInputs = [ pkgs.coreutils pkgs.e2fsprogs pkgs.gawk pkgs.openssl ];
    text = ''
      umask 077
      mkdir -p ${stateDir}
      cd ${stateDir}
      mkdir -p buckets files
      # The server has its own user, which must reach files/ and nothing else.
      chmod 711 .
      chmod 700 buckets
      if [ ! -f admin.env ]; then
        printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' \
          "admin$(openssl rand -hex 8)" "$(openssl rand -hex 32)" > admin.env.tmp
        mv admin.env.tmp admin.env
      fi
      size=$((${toString cfg.hardLimit} * 1024 * 1024))
      if [ ! -f files.img ]; then
        # Sparse: the image takes disk space only for the files that it holds.
        truncate -s "$size" files.img.tmp
        mkfs.ext4 -q -F -m 0 files.img.tmp
        mv files.img.tmp files.img
      fi
      if [ "$(stat -c %s files.img)" -lt "$size" ]; then truncate -s "$size" files.img; fi
      # Compare with the file system and not with the option: a growth that
      # failed after truncate is tried again at the next start. ext4 leaves out a
      # last block group that is too small, so up to 8 MiB of difference are normal.
      file_system=$(dumpe2fs -h files.img | awk '/^Block count:/ { count = $3 } /^Block size:/ { size = $3 } END { printf "%.0f", count * size }')
      if [ $(($(stat -c %s files.img) - file_system)) -gt $((8 * 1024 * 1024)) ]; then
        e2fsck -fp files.img || [ "$?" -le 1 ]
        resize2fs files.img
      fi
    '';
  };

  cli = pkgs.writeShellApplication {
    name = "pr-previews-storage";
    runtimeInputs = [ pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.openssl pkgs.systemd pkgs.util-linux cfg.package ];
    text = ''
      usage() {
        echo "Usage: pr-previews-storage list | sweep" >&2
        echo "       pr-previews-storage attach <user> <instance-dir> <bucket> <large: true|false>" >&2
        echo "       pr-previews-storage detach <user>" >&2
        exit 2
      }

      umask 077
      shopt -s nullglob
      # Every path below is relative to this directory.
      cd ${stateDir}/buckets

      # Every name below becomes a part of a path.
      check_name() {
        if [[ ! "$1" =~ ^[a-z][a-z0-9-]{2,62}$ ]]; then
          echo "Error: invalid name: '$1'" >&2
          exit 1
        fi
      }

      # The time limits hold for a server that hangs, too.
      weed_shell() {
        printf '%s\n' "$@" | timeout 60 weed shell -connectTimeout=3s \
          -master=127.0.0.1:${toString ports.master}.${toString (grpc ports.master)} \
          -filer=127.0.0.1:${toString ports.filer}.${toString (grpc ports.filer)}
      }

      # A restart of the server takes about 16 s to stop and 16 s to start, so
      # this waits longer. The server still answers in the first second of a
      # stop, so an answer counts only while the unit runs and has no job.
      # A switch of the host stops the server for some seconds with no job, so a
      # stopped server gets 20 s before this gives up.
      wait_ready() {
        local deadline=$((SECONDS + 75)) stopped="" state job
        while [ "$SECONDS" -lt "$deadline" ]; do
          if weed_shell s3.bucket.list >/dev/null 2>&1; then state=answers; else state=silent; fi
          job=$(systemctl show -P Job pr-previews-storage.service)
          case "$state:$(systemctl show -P ActiveState pr-previews-storage.service):''${job:-0}" in
            answers:active:0) return 0 ;;
            *:inactive:0 | *:failed:0)
              stopped="''${stopped:-$SECONDS}"
              if [ $((SECONDS - stopped)) -ge 20 ]; then break; fi
              ;;
            *) stopped="" ;;
          esac
          sleep 1
        done
        echo "Error: the preview storage does not answer (systemctl status pr-previews-storage)" >&2
        exit 1
      }

      # The names of the buckets that the server holds, one per line.
      server_buckets() { weed_shell s3.bucket.list | awk '/size:/ { print $1 }'; }

      # allow_writes <bucket> <true|false> <reason>
      allow_writes() {
        check_name "$1"
        if [ "$2" = false ] && [ ! -f "$1/readonly" ]; then
          weed_shell "fs.configure -locationPrefix=/buckets/$1/ -readOnly=true -apply" >/dev/null
          touch "$1/readonly"
          echo "Storage: $1 is read-only, $3"
        elif [ "$2" = true ] && [ -f "$1/readonly" ]; then
          weed_shell "fs.configure -locationPrefix=/buckets/$1/ -delete -apply" >/dev/null
          rm -f "./''${1:?}/readonly"
          echo "Storage: $1 accepts uploads again"
        fi
      }

      # Its callers use `||`, which turns errexit off in here: each step that
      # must succeed says so. The records go last, so a failure is tried again.
      delete_bucket() {
        local names
        check_name "$1"
        weed_shell "fs.configure -locationPrefix=/buckets/$1/ -delete -apply" >/dev/null || true
        weed_shell "s3.configure -user=$1 -delete -apply" >/dev/null || true
        names=$(server_buckets) || return 1
        if grep -xF -- "$1" <<< "$names" >/dev/null; then
          weed_shell "s3.bucket.delete -name=$1" >/dev/null || return 1
        fi
        rm -rf "./''${1:?}" || return 1
        echo "Storage: removed the bucket $1 and its files"
      }

      try_delete_bucket() {
        delete_bucket "$1" || {
          echo "Error: could not remove the bucket $1; the next sweep tries again" >&2
          return 1
        }
      }

      is_empty() { local found=("$1"/*); [ "''${#found[@]}" -eq 0 ]; }

      # The one rule for a bucket: it stays while a preview uses it.
      delete_unused() {
        local dir failed=0
        for dir in */; do
          if is_empty "''${dir}users"; then try_delete_bucket "''${dir%/}" || failed=1; fi
        done
        return "$failed"
      }

      # Over the soft limit, only a bucket with a "large" user takes uploads. When
      # the disk of the host is low, no bucket does.
      apply_limit() {
        local free used over=false dir
        free=$(df -Pm . | awk 'NR == 2 { print $4 }')
        used=$(weed_shell s3.bucket.list | awk '{ for (i = 2; i <= NF; i++) if ($i ~ /^size:/) { sub("size:", "", $i); sum += $i } } END { printf "%.0f", sum }')
        if [ "$used" -ge $((${toString cfg.softLimit} * 1024 * 1024)) ]; then over=true; fi
        for dir in */; do
          if [ "$free" -lt ${toString cfg.minFreeDisk} ]; then
            allow_writes "''${dir%/}" false "the host has less than ${toString cfg.minFreeDisk} MiB free"
          elif [ "$over" = true ] && is_empty "''${dir}large"; then
            allow_writes "''${dir%/}" false "the previews use more than ${toString cfg.softLimit} MiB"
          else
            allow_writes "''${dir%/}" true ""
          fi
        done
        refresh_rules
      }

      # At a start, the server replays the last minute of its change log, and the
      # newest changes can be missing there. A read-only rule that was lifted just
      # before a restart then holds again, although the stored rules are right.
      # Any change of the rules makes the server read the stored ones. The replay
      # ends some seconds after the start, so the first minute does not count.
      refresh_rules() {
        local run started now
        run=$(systemctl show -P InvocationID pr-previews-storage.service)
        if [ -f ../refreshed ] && [ "$(cat ../refreshed)" = "$run" ]; then return 0; fi
        weed_shell "fs.configure -locationPrefix=/refresh/ -readOnly=true -apply" \
          "fs.configure -locationPrefix=/refresh/ -delete -apply" >/dev/null
        started=$(systemctl show -P ActiveEnterTimestampMonotonic pr-previews-storage.service)
        now=$(awk '{ printf "%.0f", $1 * 1000000 }' /proc/uptime)
        if [ $((now - started)) -gt 60000000 ]; then printf '%s\n' "$run" > ../refreshed; fi
      }

      # Prints the access key and the secret key of the bucket on one line.
      attach() {
        local user="$1" instance="$2" bucket="$3" large="$4" names access_key secret_key
        check_name "$user"
        check_name "$bucket"
        mkdir -p "$bucket/users" "$bucket/large"
        printf '%s\n' "$instance" > "$bucket/users/$user"
        if [ "$large" = true ]; then
          touch "$bucket/large/$user"
        else
          rm -f "./''${bucket:?}/large/''${user:?}"
        fi
        if [ ! -f "$bucket/key" ]; then
          printf '%s %s\n' "preview$(openssl rand -hex 8)" "$(openssl rand -hex 32)" > "$bucket/key.tmp"
          mv "$bucket/key.tmp" "$bucket/key"
        fi
        names=$(server_buckets)
        if ! grep -xF -- "$bucket" <<< "$names" >/dev/null; then
          weed_shell "s3.bucket.create -name $bucket -owner=$bucket" >/dev/null
        fi
        read -r access_key secret_key < "$bucket/key"
        weed_shell "s3.configure -user=$bucket -access_key=$access_key -secret_key=$secret_key -buckets=$bucket -actions=Read,Write,List,ReadAcp,WriteAcp -apply" >/dev/null
        apply_limit >&2
        printf '%s %s\n' "$access_key" "$secret_key"
      }

      remove_records() {
        local dir
        check_name "$1"
        for dir in */; do rm -f "./''${dir:?}users/''${1:?}" "./''${dir:?}large/''${1:?}"; done
      }

      detach() {
        local failed=0
        remove_records "$1"
        delete_unused || failed=1
        apply_limit
        return "$failed"
      }

      # An upload in parts that nobody finished takes space, and no list of files
      # shows it. A day is longer than an application lets an upload run: its
      # signed addresses work for some hours.
      remove_unfinished_uploads() {
        local answer failed=0
        answer=$(weed_shell "s3.clean.uploads -timeAgo=24h") || failed=1
        if [ -n "$answer" ]; then printf '%s\n' "$answer"; fi
        # The command succeeds also when it failed for a bucket.
        if grep '^failed' <<< "$answer" >/dev/null; then failed=1; fi
        return "$failed"
      }

      sweep() {
        local marker names bucket failed=0
        # A preview that went away without its destroy script.
        for marker in */users/*; do
          if [ -e "$marker" ] && [ ! -d "$(cat "$marker")" ]; then remove_records "$(basename "$marker")"; fi
        done
        delete_unused || failed=1
        names=$(server_buckets)
        for bucket in $names; do
          if [ ! -d "$bucket" ]; then try_delete_bucket "$bucket" || failed=1; fi
        done
        remove_unfinished_uploads || {
          echo "Error: could not remove the unfinished uploads; the next sweep tries again" >&2
          failed=1
        }
        apply_limit
        return "$failed"
      }

      [ $# -ge 1 ] || usage
      command="$1"
      shift
      # Before the lock: a server that is down must not make the others wait.
      wait_ready
      exec {lock}>../lock
      if ! flock -w 180 "$lock"; then
        echo "Error: another storage command holds ${stateDir}/lock for more than 180 s" >&2
        exit 1
      fi
      # The server can have stopped while this waited for the lock.
      wait_ready
      case "$command:$#" in
        list:0)
          # First the answer, then the search: a failed call is not an empty storage.
          answer=$(weed_shell s3.bucket.list)
          grep 'size:' <<< "$answer" || echo "No buckets"
          df -h ../files | tail -n 1
          ;;
        attach:4) attach "$@" ;;
        detach:1) detach "$@" ;;
        sweep:0) sweep ;;
        *) usage ;;
      esac
    '';
  };
in
{
  inherit cli;

  assertions = [
    {
      assertion = users == { } || cfg.enable;
      message = "services.pr-previews: ${concatStringsSep ", " (attrNames users)} uses the shared storage; set services.pr-previews.storage.enable.";
    }
    {
      assertion = !cfg.enable || cfg.softLimit < cfg.hardLimit;
      message = "services.pr-previews.storage: softLimit must be below hardLimit.";
    }
  ];

  # The server takes basePort..basePort+3, and the same ports +10 for gRPC.
  portRange = optional cfg.enable { label = "storage"; first = cfg.basePort; last = cfg.basePort + 13; };

  users = optionalAttrs cfg.enable {
    users.${serverUser} = { isSystemUser = true; group = serverUser; };
    groups.${serverUser} = { };
  };

  virtualHosts = optionalAttrs cfg.enable {
    ${cfg.host}.extraConfig = ''
      reverse_proxy 127.0.0.1:${toString ports.s3}
    '';
  };

  systemd = optionalAttrs cfg.enable {
    services.pr-previews-storage-prepare = {
      description = "Image file and admin key of the preview storage";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = getExe prepare;
      };
    };
    mounts = [{
      description = "Files of the previews";
      what = "${stateDir}/files.img";
      where = "${stateDir}/files";
      type = "ext4";
      # discard gives the space of deleted files back to the disk of the host.
      # nofail: the image needs a service that starts after local-fs.target, so
      # this mount must not be a part of that target.
      options = "loop,discard,nosuid,nodev,noexec,nofail";
      requires = [ "pr-previews-storage-prepare.service" ];
      after = [ "pr-previews-storage-prepare.service" ];
    }];
    services.pr-previews-storage = {
      description = "S3 storage of the previews";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      unitConfig.RequiresMountsFor = "${stateDir}/files";
      # The Go runtime does not know MemoryMax: without a target, unused memory
      # grows until the kernel stops the server. This is 75 % of MemoryMax. In
      # KiB, because a fraction is not valid here.
      environment.GOMEMLIMIT = "${toString (cfg.memoryMax * 768)}KiB";
      serviceConfig = {
        User = serverUser;
        Group = serverUser;
        # "+": as root. 0700, because every user of the host can pass the
        # directory above.
        ExecStartPre = "+${pkgs.coreutils}/bin/install -d -m 0700 -o ${serverUser} -g ${serverUser} ${stateDir}/files";
        WorkingDirectory = serverDir;
        EnvironmentFile = "${stateDir}/admin.env";
        ExecStart = concatStringsSep " " [
          "${weed} server"
          "-dir=${stateDir}/files"
          "-ip=127.0.0.1 -ip.bind=127.0.0.1"
          "-master.port=${toString ports.master} -master.port.grpc=${toString (grpc ports.master)}"
          "-volume.port=${toString ports.volume} -volume.port.grpc=${toString (grpc ports.volume)}"
          "-filer.port=${toString ports.filer} -filer.port.grpc=${toString (grpc ports.filer)}"
          "-s3 -s3.port=${toString ports.s3} -s3.port.grpc=${toString (grpc ports.s3)}"
          "-s3.port.iceberg=0 -s3.port.lance=0"
          # Volumes are files that grow, so many small ones reserve nothing.
          "-master.volumeSizeLimitMB=${toString cfg.volumeSize} -volume.max=10000"
          # One server has no peers that must learn of a stop first.
          "-volume.preStopSeconds=1"
          # The server looks at this about once a minute, so a fast upload can
          # pass it. The size of the image is the real limit.
          "-volume.minFreeSpace=${toString cfg.reserve}MiB"
        ];
        Restart = "on-failure";
        RestartSec = "5s";
        MemoryMax = "${toString cfg.memoryMax}M";
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ "${stateDir}/files" ];
        CapabilityBoundingSet = "";
      };
    };
    services.pr-previews-storage-sweep = {
      description = "Limits and cleanup of the preview storage";
      after = [ "pr-previews-storage.service" ];
      requisite = [ "pr-previews-storage.service" ];
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "10min";
        ExecStart = "${getExe cli} sweep";
      };
    };
    timers.pr-previews-storage-sweep = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = "2min"; OnUnitInactiveSec = cfg.sweepInterval; AccuracySec = "5s"; };
    };
  };

  # Shell fragments of the create, start and destroy scripts of one project.
  forProject = name: project: ctx:
    let
      s = project.storage;
      user = "${name}-pr-$pr_num";
    in
    {
      init = optionalString s.enable "storage_large=false";
      usage = optionalString s.enable ''echo "  --large-files   uploads may go over the limit that all previews share"'';
      parseArgs = optionalString s.enable ''--large-files) storage_large=true ;;'';

      create = optionalString s.enable ''
        storage_supported() {
          ${if s.supported != null then s.supported pkgs ctx else "true"}
        }
        # Reads lines for storage.env. The keys never go to the output.
        write_storage_env() {
          (umask 077; cat > "$pr_dir/storage.env.tmp")
          chown ${topCfg.user}:${topCfg.group} "$pr_dir/storage.env.tmp"
          mv "$pr_dir/storage.env.tmp" "$pr_dir/storage.env"
        }

        if ! storage_supported; then
          # No key: the uploads of this build fail at once, and it never writes
          # to a storage that the shared envFile names.
          printf '%s=\n' ${s.variables.accessKey} ${s.variables.secretKey} | write_storage_env
          echo "  Storage: off, this build does not support the shared storage"
        else
          storage_bucket=$(
            ${optionalString (s.shareWith != null) (s.shareWith pkgs ctx)}
          )
          storage_bucket="''${storage_bucket:-${user}}"
          storage_key=$(${getExe cli} attach "${user}" "$pr_dir" "$storage_bucket" "$storage_large")
          read -r storage_access_key storage_secret_key <<< "$storage_key"
          printf '%s=%q\n' \
            ${s.variables.endpoint} "https://${cfg.host}" \
            ${s.variables.bucket} "$storage_bucket" \
            ${s.variables.accessKey} "$storage_access_key" \
            ${s.variables.secretKey} "$storage_secret_key" \
            ${concatStringsSep " " (mapAttrsToList (key: value: "${key} ${escapeShellArg value}") s.environment)} \
            | write_storage_env
          echo "  Storage: https://${cfg.host}/$storage_bucket (large files: $storage_large)"
        fi
      '';

      # Before the app's own start script, and over the shared envFile.
      start = optionalString s.enable ''
        # Missing for a preview that was created before the storage was on.
        if [ -f "$PR_DIR/storage.env" ]; then
          set -a
          . "$PR_DIR/storage.env"
          set +a
        fi
      '';

      destroy = optionalString s.enable ''
        ${getExe cli} detach "${user}" || echo "Warning: could not remove the stored files; the sweep retries" >&2
      '';
    };
}
