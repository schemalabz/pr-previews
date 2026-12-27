# services.pr-previews — generic per-PR preview environments.
# One module instance owns shared infrastructure (user, Nix/Cachix trust,
# Caddy base, GC); each entry in `projects` generates a port-keyed systemd
# template unit, management scripts, Caddy vhost drop-ins, and sudo rules.
# Instances are created imperatively by the generated scripts — no rebuild
# per preview.
#
# Module-system constraint encoded here: every top-level config attribute is
# static; per-project fan-out happens INSIDE each attribute (mapAttrs'/
# concatLists), never by building the mkMerge list from config. This is also
# why `extraConfig` contributions are merged per known namespace (see
# `extraOf` below) instead of as whole config documents.
{ config, lib, pkgs, ... }:
with lib;
let
  cfg = config.services.pr-previews;
  enabledProjects = filterAttrs (_: p: p.enable) cfg.projects;

  database = import ./database.nix { inherit lib pkgs; topCfg = cfg; allProjects = enabledProjects; };

  storage = import ./storage.nix { inherit lib pkgs; topCfg = cfg; allProjects = enabledProjects; };

  # "pr-@id@.preview.example.com" -> "preview.example.com"
  baseDomainOf = pattern:
    concatStringsSep "." (tail (splitString "." (replaceStrings [ "@id@" ] [ "0" ] pattern)));

  projectCtxCfg = project: project // { inherit (cfg) user group; };

  # extraConfig results are merged per top-level namespace. Supported
  # namespaces: systemd, environment, security, users, networking, nix.
  # NOT `services`: this module's own options live under `services`, so
  # making that namespace's merge structure depend on cfg.projects would be
  # self-referential (infinite recursion). Static top-level structure is a
  # module-system requirement.
  extraOf = ns:
    mapAttrsToList
      (name: project:
        if project.extraConfig == null then { }
        else
          (project.extraConfig {
            inherit config lib pkgs;
            cfg = projectCtxCfg project;
          }).${ns} or { })
      enabledProjects;

  forEachProject = f: mapAttrsToList f enabledProjects;

  # create/destroy accept PR numbers 1..maxId (scripts.nix), so a project
  # or cluster claims basePort+1..basePort+maxId for good, not just the
  # ports of today's PRs. Projects from different repos have separate PR
  # counters and grow into each other's range without any error, so the
  # full ranges must be disjoint.
  maxId = 9999;
  prRange = label: base: { inherit label; first = base + 1; last = base + maxId; };
  portRanges =
    forEachProject (name: p: prRange "project ${name}" p.basePort)
    ++ mapAttrsToList (name: p: prRange "cluster ${name}" p.database.cluster.basePort)
      (filterAttrs (_: p: p.database.cluster != null) enabledProjects)
    ++ storage.portRange;
  showRange = r: "${r.label} (${toString r.first}-${toString r.last})";
  rangePairs = concatLists (imap0 (i: a: map (b: { inherit a b; }) (drop (i + 1) portRanges)) portRanges);

  scriptsFor = name: project: import ./scripts.nix {
    inherit pkgs lib name project;
    topCfg = cfg;
    allProjects = enabledProjects;
  };
in
{
  options.services.pr-previews = {
    enable = mkEnableOption "per-PR preview environments";

    user = mkOption {
      type = types.str;
      default = "preview";
      description = "Shared system user that owns all preview instances.";
    };

    group = mkOption {
      type = types.str;
      default = "preview";
      description = "Group of the shared preview user.";
    };

    homeDir = mkOption {
      type = types.path;
      default = "/var/lib/pr-previews";
      description = ''
        Home directory of the shared preview user. If your CI authenticates
        as this user with an SSH key, sshd resolves `~/.ssh/authorized_keys`
        relative to THIS path — when adopting the module for a user that
        already exists, keep the original home or CI deploys break with
        "Permission denied (publickey)".
      '';
    };

    database.minFreeDisk = mkOption {
      type = types.ints.unsigned;
      default = 2048;
      description = "Minimum free disk space in MiB before creating a new preview cluster.";
    };

    storage = mkOption {
      type = types.submodule (import ./storage-options.nix);
      default = { };
      description = "S3 storage that the previews of the host share. Each preview gets its own bucket.";
    };

    projects = mkOption {
      type = types.attrsOf (types.submodule (import ./project-options.nix));
      default = { };
      description = "Preview projects — one entry per deployable app.";
    };
  };

  config = mkIf (cfg.enable && enabledProjects != { }) {
    assertions = database.assertions ++ storage.assertions ++
      (forEachProject (name: _: {
        assertion = builtins.match "[a-z][a-z0-9-]*" name != null;
        message = "services.pr-previews: project name '${name}' must be a lowercase DNS-safe label ([a-z][a-z0-9-]*).";
      }))
      ++ (forEachProject (name: p: {
        assertion = hasInfix "@id@" p.hostPattern;
        message = "services.pr-previews.projects.${name}.hostPattern must contain '@id@'.";
      }))
      ++ map (r: {
        assertion = r.last <= 65535;
        message = "services.pr-previews: port range of ${showRange r} exceeds 65535.";
      }) portRanges
      ++ map ({ a, b }: {
        assertion = a.last < b.first || b.last < a.first;
        message = "services.pr-previews: port ranges overlap: ${showRange a} and ${showRange b}. Each range covers basePort+1..basePort+${toString maxId} (every PR number create accepts), so basePorts must be at least ${toString maxId} apart. Moving a live project: docs/port-ranges.md.";
      }) rangePairs
      ++ (forEachProject (name: p: {
        assertion = p.extraConfig == null ||
          !((p.extraConfig { inherit config lib pkgs; cfg = projectCtxCfg p; }) ? services);
        message = "services.pr-previews.projects.${name}.extraConfig may not set `services.*` (supported namespaces: systemd, environment, security, users, networking, nix). Use the module's typed options for Caddy behavior.";
      }));

    users = mkMerge ([
      {
        users.${cfg.user} = {
          isSystemUser = true;
          group = cfg.group;
          home = cfg.homeDir;
          createHome = true;
          shell = pkgs.bash;
        };
        groups.${cfg.group} = { };
      }
      storage.users
    ] ++ extraOf "users");

    nix = mkMerge ([
      {
        settings = {
          experimental-features = [ "nix-command" "flakes" ];
          trusted-users = [ "root" cfg.user ];
          # unique: projects sharing one cache must not duplicate entries
          substituters = unique (concatLists (forEachProject (_: p:
            optionals p.cachix.enable [ "https://${p.cachix.name}.cachix.org" ])));
          trusted-public-keys = unique (concatLists (forEachProject (_: p:
            optionals p.cachix.enable [ p.cachix.publicKey ])));
          # Every deploy realises a new closure and orphans the previous
          # one, so a busy week can fill the disk before a scheduled GC
          # runs. Below min-free, Nix collects garbage during the build
          # until max-free is available.
          min-free = mkDefault (5 * 1024 * 1024 * 1024);
          max-free = mkDefault (15 * 1024 * 1024 * 1024);
          # GC removes local copies of paths that Cachix may also have
          # evicted and since re-uploaded under new NAR URLs. Nix trusts a
          # cached narinfo for 30 days, so the host would keep asking for
          # the deleted NAR ("does not exist in binary cache").
          narinfo-cache-positive-ttl = mkDefault 3600;
        };
        # GC is safe because every instance holds a GC root
        # (registered by the create script, released on destroy).
        gc = {
          automatic = mkDefault true;
          dates = mkDefault "daily";
          options = mkDefault "--delete-older-than 30d";
        };
      }
    ] ++ extraOf "nix");

    networking = mkMerge ([
      { firewall.allowedTCPPorts = [ 80 443 ]; }
    ] ++ extraOf "networking");

    # Direct static path — never a namespace-level merge over cfg.projects
    # here (self-reference, see header comment).
    services.caddy = {
      enable = true;
      extraConfig = ''
        import /etc/caddy/conf.d/*
      '';
      virtualHosts = mkMerge ([ storage.virtualHosts ] ++ forEachProject (name: p:
        optionalAttrs p.caddyBaseVirtualHost {
          "${baseDomainOf p.hostPattern}" = {
            extraConfig = ''
              respond "${name} PR Preview Host - Active previews managed dynamically" 200
            '';
          };
        }));
    };

    systemd = mkMerge ([
      {
        tmpfiles.rules =
          [ "d /etc/caddy/conf.d 0755 caddy caddy -" ]
          ++ forEachProject (_: p:
            "d ${p.previewsDir} 0755 ${cfg.user} ${cfg.group} -");

        services = (mapAttrs'
          (name: project:
            nameValuePair "${name}-preview@" (import ./service.nix {
              inherit lib name project;
              topCfg = cfg;
              startScript = getExe (scriptsFor name project).start;
            }))
          enabledProjects) // database.services;
      }
      storage.systemd
    ] ++ extraOf "systemd");

    environment = mkMerge ([
      {
        systemPackages =
          [ pkgs.git pkgs.cachix pkgs.curl pkgs.jq ]
          ++ optional cfg.storage.enable storage.cli
          ++ concatLists (forEachProject (name: project:
            let scripts = scriptsFor name project;
            in [ scripts.create scripts.destroy scripts.list scripts.logs ]
               ++ (project.extraPackages pkgs)));
      }
    ] ++ extraOf "environment");

    security =
      let
        sudoRules = forEachProject (name: project:
          let serviceName = "${name}-preview";
          in {
            users = [ cfg.user ];
            commands =
              [
                { command = "${pkgs.systemd}/bin/systemctl start ${serviceName}@*"; options = [ "NOPASSWD" ]; }
                { command = "${pkgs.systemd}/bin/systemctl stop ${serviceName}@*"; options = [ "NOPASSWD" ]; }
                { command = "${pkgs.systemd}/bin/systemctl enable ${serviceName}@*"; options = [ "NOPASSWD" ]; }
                { command = "${pkgs.systemd}/bin/systemctl disable ${serviceName}@*"; options = [ "NOPASSWD" ]; }
                { command = "${pkgs.systemd}/bin/systemctl status ${serviceName}@*"; options = [ "NOPASSWD" ]; }
                { command = "${pkgs.systemd}/bin/systemctl reload caddy"; options = [ "NOPASSWD" ]; }
                { command = "/run/current-system/sw/bin/${serviceName}-create"; options = [ "NOPASSWD" ]; }
                { command = "/run/current-system/sw/bin/${serviceName}-destroy"; options = [ "NOPASSWD" ]; }
              ]
              ++ (optionals (project.database.cluster != null) [
                { command = "${pkgs.systemd}/bin/systemctl start ${name}-preview-db@*"; options = [ "NOPASSWD" ]; }
                { command = "${pkgs.systemd}/bin/systemctl stop ${name}-preview-db@*"; options = [ "NOPASSWD" ]; }
                { command = "${pkgs.systemd}/bin/systemctl status ${name}-preview-db@*"; options = [ "NOPASSWD" ]; }
              ])
              ++ (optionals (project.extraSudoCommands != null)
                   (project.extraSudoCommands { inherit pkgs serviceName; }));
          });
      in
      mkMerge ([
        {
          sudo.extraRules = sudoRules;
          # NixOS is migrating to sudo-rs; mirror the rules so hosts that
          # flip security.sudo-rs.enable keep working.
          sudo-rs.extraRules = sudoRules;
        }
      ] ++ extraOf "security");
  };
}
