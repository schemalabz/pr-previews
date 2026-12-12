# Rehearses moving a project's basePort with live previews (docs/port-ranges.md):
# create previews on the old base, switch to the new base, let CI act in the
# window before migrating, then run docs/move-base-port.sh.
#   nix build -f dev/port-migration.nix -L
let
  flake = builtins.getFlake (toString ../.);
  nixpkgs = flake.inputs.nixpkgs;
  pkgs = import nixpkgs { system = "x86_64-linux"; };
  nixos-lib = import (nixpkgs + "/nixos/lib") { };

  fakeApp = pkgs.runCommand "fake-preview-app" { } ''
    mkdir -p $out/bin $out/share
    echo "hello from preview" > $out/share/index.html
    cat > $out/bin/start <<EOF
    #!${pkgs.runtimeShell}
    exec ${pkgs.python3}/bin/python3 -m http.server "\$PORT" --directory ${placeholder "out"}/share
    EOF
    chmod +x $out/bin/start
  '';
in
nixos-lib.runTest {
  name = "pr-previews-port-migration";
  hostPkgs = pkgs;

  nodes.machine = { lib, ... }: {
    imports = [ flake.nixosModules.default ];
    virtualisation.writableStore = true;
    virtualisation.memorySize = 1024;
    services.pr-previews = {
      enable = true;
      projects.demo = {
        hostPattern = "pr-@id@.preview.test";
        basePort = 4000;
        startupTimeout = 15;
        startScript = _: _: ''exec "$APP_DIR/bin/start"'';
      };
    };
    specialisation.moved.configuration.services.pr-previews.projects.demo.basePort = lib.mkForce 40000;
    services.caddy.globalConfig = "auto_https off";
    environment.etc."fake-app-anchor".source = fakeApp;
    environment.etc."move-base-port.sh".source = ../docs/move-base-port.sh;
  };

  testScript = ''
    app = "${fakeApp}"
    answers = lambda port: machine.succeed(f"curl -sf http://127.0.0.1:{port}/index.html | grep -q 'hello from preview'")
    silent = lambda port: machine.fail(f"curl -sf --max-time 2 http://127.0.0.1:{port}/index.html")

    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("caddy.service")
    for n in (5, 7, 9, 11):
        machine.succeed(f"demo-preview-create {n} {app}")

    with subtest("switch keeps old-port instances running"):
        machine.succeed("/run/current-system/specialisation/moved/bin/switch-to-configuration test")
        for port in (4005, 4007, 4009, 4011):
            answers(port)

    with subtest("window: redeploy leaks the old instance"):
        machine.succeed(f"demo-preview-create 7 {app}")
        answers(40007)
        answers(4007)
        machine.succeed("grep -q 'localhost:40007' /etc/caddy/conf.d/demo-pr-7.conf")

    with subtest("window: destroy misses the old instance"):
        machine.succeed("demo-preview-destroy 9")
        machine.succeed("test ! -e /var/lib/demo-previews/pr-9")
        answers(4009)

    with subtest("window: a crashed old instance cannot restart"):
        machine.succeed("systemctl kill -s KILL demo-preview@4011.service")
        machine.wait_until_succeeds("journalctl -u demo-preview@4011.service | grep -q 'app not found at /var/lib/demo-previews/pr--35989/app'")
        silent(4011)

    with subtest("migration moves live PRs and stops orphans"):
        machine.succeed("bash /etc/move-base-port.sh demo 4000 >&2")
        for n in (5, 7, 11):
            answers(40000 + n)
            silent(4000 + n)
            machine.succeed(f"grep -q 'localhost:{40000 + n}' /etc/caddy/conf.d/demo-pr-{n}.conf")
        silent(4009)
        machine.succeed("test -z \"$(systemctl list-units 'demo-preview@*' --plain --no-legend | grep -v '@400[0-9][0-9]\\.service')\"")

    with subtest("migration is idempotent and destroy works on the new layout"):
        machine.succeed("bash /etc/move-base-port.sh demo 4000 >&2")
        machine.succeed("demo-preview-destroy 5")
        silent(40005)
        machine.succeed("test ! -e /var/lib/demo-previews/pr-5")
  '';
}
