{ nixpkgs, system, module }:
let
  lib = nixpkgs.lib;
  pkgs = nixpkgs.legacyPackages.${system};
  project = port: {
    hostPattern = "pr-@id@.preview.test";
    basePort = port;
    startScript = _: ctx: ''echo '${ctx.databases.main.url}' '';
  };
  owner = (project 3000) // {
    database.cluster = { package = p: p.postgresql_16; basePort = 30000; };
    database.databases.main = {
      init = _: _: "true";
      fingerprint = _: _: "echo one";
    };
  };
  dependent = (project 20000) // {
    database.databases.aux = {
      "in" = "owner";
      init = _: _: "true";
      fingerprint = _: _: "echo one";
    };
  };
  # The opencouncil.dev layout. opencouncil and opencouncil-tasks keep
  # separate PR counters, so with tasks at 4000, opencouncil PR 1001 takes
  # port 4001 from tasks PR 1.
  host = tasksBasePort: {
    opencouncil = owner;
    notis = lib.recursiveUpdate dependent { database.databases.aux."in" = "opencouncil"; };
    opencouncil-tasks = (project tasksBasePort) // { startScript = _: _: "true"; };
  };
  plain = port: (project port) // { startScript = _: _: "true"; };
  evaluate = storage: projects: (lib.nixosSystem {
    inherit system;
    modules = [ module {
      services.pr-previews = { enable = true; inherit projects storage; };
      fileSystems."/" = { device = "/dev/sda1"; fsType = "ext4"; };
      boot.loader.grub.device = "/dev/sda";
      system.stateVersion = "24.11";
    } ];
  }).config;
  errorsWith = storage: projects: map (a: a.message)
    (builtins.filter (a: !a.assertion) (evaluate storage projects).assertions);
  errors = errorsWith { };
  rejects = fragment: projects: lib.any (lib.hasInfix fragment) (errors projects);
  storage = { enable = true; host = "storage.preview.test"; };
  storing = port: (plain port) // { storage.enable = true; };
  rejectsWith = settings: fragment: projects: lib.any (lib.hasInfix fragment) (errorsWith settings projects);
in
assert errors { inherit owner dependent; } == [ ];
assert errors { demo = (project 3000) // { startScript = _: _: "true"; }; } == [ ];
assert rejects "unknown or disabled" { dependent = lib.recursiveUpdate dependent { database.databases.aux."in" = "missing"; }; };
assert rejects "unknown or disabled" { inherit dependent; owner = owner // { enable = false; }; };
assert rejects "has no cluster" { inherit dependent; owner = (project 3000) // { startScript = _: _: "true"; }; };
assert rejects "duplicate database" { inherit owner; dependent = lib.recursiveUpdate dependent { database.databases = { main = dependent.database.databases.aux; }; }; };
assert rejects "port ranges overlap" { owner = lib.recursiveUpdate owner { database.cluster.basePort = 5432; }; };
assert rejects "port ranges overlap" {
  inherit owner;
  other = lib.recursiveUpdate owner { basePort = 20000; database.cluster.basePort = 35000; };
};
assert rejects "identifier" { owner = owner // { database = owner.database // { databases."bad-name" = owner.database.databases.main; }; }; };
assert rejects "owner database" { owner = owner // { database = owner.database // { databases = { }; }; }; };
assert rejects "port ranges overlap: project opencouncil (3001-12999) and project opencouncil-tasks (4001-13999)" (host 4000);
assert errors (host 40000) == [ ];
assert rejects "port ranges overlap" { a = plain 3000; b = plain 12998; };
assert errors { a = plain 3000; b = plain 12999; } == [ ];
assert rejects "port ranges overlap" { a = plain 3000; b = plain 3000; };
assert rejects "project a (60001-69999) exceeds 65535" { a = plain 60000; };
assert errorsWith storage { a = storing 20000; } == [ ];
assert rejects "a uses the shared storage" { a = storing 20000; };
assert rejectsWith storage "port ranges overlap: project a (13001-22999) and storage (13500-13513)" { a = storing 13000; };
assert rejectsWith (storage // { softLimit = 9000; }) "softLimit must be below hardLimit" { a = storing 20000; };
pkgs.runCommand "pr-previews-assertions-eval" { } "touch $out"
