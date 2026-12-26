# pr-previews

**Self-hosted per-PR preview environments for NixOS. One module, systemd +
Caddy + your flake. No Docker, no Kubernetes.**

Every pull request gets its own running instance of your app at
`https://pr-N.preview.your.domain`, on your own server:

1. CI builds your app with Nix and pushes the closure to a binary cache.
2. CI SSHes to your server: `sudo myapp-preview-create <PR> <STORE_PATH>`.
3. The server fetches the closure (GC-rooted), starts a systemd instance,
   and drops a Caddy vhost — the preview is live seconds later.
4. On PR close, CI runs `sudo myapp-preview-destroy <PR>` and everything is
   gone: unit, state dir, GC root, vhost.

Anything that can SSH can drive it — GitHub Actions, GitLab CI (Review Apps
`on_stop` maps 1:1 onto create/destroy), Forgejo Actions, or your laptop.

## Quickstart (host side)

```nix
# flake.nix (your server's flake)
{
  inputs.pr-previews.url = "github:schemalabz/pr-previews";

  outputs = { nixpkgs, pr-previews, ... }: {
    nixosConfigurations.myserver = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        pr-previews.nixosModules.default
        {
          services.pr-previews = {
            enable = true;
            projects.myapp = {
              hostPattern = "pr-@id@.preview.example.com";
              basePort = 4000;    # instance port = 4000 + PR number
              # Exec the entrypoint YOUR build produced — the app runs on the
              # toolchain that built it (see "Runtime ownership" below).
              startScript = _: ctx: ''
                exec "$APP_DIR/bin/start"
              '';
            };
          };
        }
        ./configuration.nix
      ];
    };
  };
}
```

That ~12-line project definition generates: a `myapp-preview@` systemd
template unit, `myapp-preview-{create,destroy,list,logs}` commands, per-PR
Caddy vhosts, scoped sudo rules for your CI user, per-instance Nix GC roots,
and a state dir under `/var/lib/myapp-previews/`.

## The `previews` export convention

Keep app-specific preview config in the app's own flake, exported as a
`previews` attrset of one or more projects:

```nix
# your-app/flake.nix outputs
previews.myapp = {
  hostPattern = "pr-@id@.preview.example.com";
  basePort = 4000;
  startScript = _: ctx: ''exec "$APP_DIR/bin/start"'';
};
```

The host then just merges: `projects = myapp.previews // other.previews;`.
Monorepos export several projects from one flake. `nix flake check` warns
about the unknown `previews` output name; that is expected and harmless
(same convention as home-manager's `homeConfigurations` or deploy-rs's
`deploy`).

### Paired services (`siblings`)

When one flake exports multiple projects that must find each other per PR
(e.g. a main app and a satellite service), every script function receives a
`siblings` context with the other projects' values computed for the same PR
number:

```nix
previews.satellite = {
  hostPattern = "satellite-pr-@id@.preview.example.com";
  basePort = 20000;
  startScript = _: ctx: ''
    export MAIN_APP_URL="${ctx.siblings.myapp.url}"
    exec "$APP_DIR/bin/start"
  '';
};
```

## Runtime ownership

**The application must run on the toolchain that built it.** Your app's Nix
build produces an entrypoint (`$out/bin/start` or similar) whose closure
carries the app's own runtime — Node, Python, ffmpeg, whatever it needs —
and the start script simply execs it. Never launch the app through the
`hostPkgs` argument: `''${hostPkgs.nodejs}/bin/node server.js` runs the
**host's** Node against output built by *your* Node, and the two nixpkgs
coincide only by accident. When they drift (you upgrade nixpkgs, the host
does not), previews break with runtime errors that look like the PR's
fault — the worst kind of false signal a preview system can produce.

Done right, this also means per-PR toolchain fidelity: a PR that bumps your
nixpkgs runs its preview on the new toolchain while every other preview
keeps its own — store paths coexist, and each closure carries its runtime.

The `hostPkgs` argument exists for host-side auxiliary tooling in *hooks*
(psql, curl, jq) — things that are not part of the application runtime.

## `ctx` reference

Script functions have signature `hostPkgs: ctx: string` and return a shell
fragment. `ctx` fields are shell expansions valid at that call site:

| Field | startScript | create/destroy hooks | Value |
|---|---|---|---|
| `id` / `prNum` | `$PR_NUM` | `$pr_num` | PR number |
| `port` | `$PORT` | `$port` | basePort + PR |
| `dir` / `prDir` | `$PR_DIR` | `$pr_dir` | instance state dir |
| `appDir` | `$APP_DIR` | — | GC-rooted app symlink |
| `storePath` | — | `$store_path` (create only) | the deployed closure |
| `host` / `url` | hostPattern with the PR number substituted | same | |
| `cfg` | project config (+ shared `user`/`group`); free-form values under `cfg.settings` | same | |
| `siblings.<name>` | `{ port, host, url, databases }` of other projects, same PR | same | |
| `databases.<name>.url` | this project's database URL | same | loopback PostgreSQL URL |
| `siblings.<project>.databases.<name>.url` | a sibling's database URL | same | loopback PostgreSQL URL |

Optional per-project options: `redirectFrom` (legacy hostname patterns
that 301 to the current one — see "Moving domains"), `envFile` (shared
per-project EnvironmentFile), and hooks: `createHook` (after fetch, before
start, after managed database initialization), `destroyHook` (after stop, before
cleanup), `createSummary`, `createExtraArgs` (add application flags to
the create script), `extraConfig` (arbitrary NixOS config — may target `systemd`/`environment`/`security`/
`users`/`networking`/`nix`, not `services.*`), `extraPackages`,
`extraSudoCommands`, `settings` (free-form values for your hooks).

The ultimate escape hatch is standard NixOS: override anything on
`systemd.services."<name>-preview@"` from your own config.

## Per-PR databases

A project can own a PostgreSQL cluster for each PR:

```nix
database = {
  cluster = {
    package = pkgs: pkgs.postgresql_16;
    basePort = 30000;
    settings.shared_buffers = "48MB";
  };
  databases.myapp = {
    extensions = [ ];
    init = pkgs: ctx: ''
      "$store_path/bin/initialize" "$DATABASE_URL"
    '';
    fingerprint = pkgs: ctx: ''
      ${pkgs.coreutils}/bin/sha256sum "$store_path/schema.sql" | ${pkgs.coreutils}/bin/cut -d ' ' -f 1
    '';
  };
};
startScript = _: ctx: ''
  export DATABASE_URL="${ctx.databases.myapp.url}"
  exec "$APP_DIR/bin/start"
'';
```

A sibling adds a database to that cluster with `database.databases.<name>.in = "myapp"`.
Create the owner before its dependents. Each owner must declare at least one database of its own.
The cluster role is the shared preview user. Database names must be PostgreSQL identifiers of at most 63 characters.

The cluster unit is `<owner>-preview-db@<PR>`. Its port is `cluster.basePort + PR`.
PR numbers range from 1 through 9999, so every project and cluster claims ports `basePort+1` through `basePort+9999`. Evaluation fails if any two of these ranges overlap: projects from different repositories have separate PR counters, and an overlap would otherwise surface only when one repository's PR numbers grow into another's ports. To move a project with live previews to a new basePort, see [docs/port-ranges.md](docs/port-ranges.md).
The module manages PostgreSQL's port, data directory, listener, and socket settings.

`init` and `fingerprint` run as the preview user. They receive `DATABASE_URL`, `DATA_VARIANT`, and the create context.
A fingerprint must print exactly one nonempty line. It runs before replacing the application or initializing databases, so it must not require a database connection. A fingerprint failure preserves the running application and its GC root. Avoid including the closure's store path when hashing file contents.
`<project>-preview-create N PATH --data-variant=NAME` selects a variant; the default is `default`.
The application decides what each variant means.

Create and destroy operations lock the project and all clusters they use.
The module initializes missing databases and rebuilds databases whose variant or fingerprint changed.
An unchanged deployment preserves data. A dependent also rebuilds when an owner database generation changes, on its next create.
Initialization failure drops the incomplete database and removes its successful state.
Generation counters survive destruction to avoid reusing old generation values.

State lives in `<owner previewsDir>/pr-N/.databases/<name>.json`.
For dependents, `ownerGeneration` records a map of the owner's database names to their generations.
Destroying a dependent drops its databases. Destroying the owner stops its cluster before removing its PR directory.
Destroy dependents before their owner.

The host option `services.pr-previews.database.minFreeDisk` defaults to 2048 MiB.
The module checks this threshold before initializing a new cluster.
Cluster units do not restart automatically during a NixOS configuration switch.
Projects must export their generated database URLs in `startScript`, after loading environment overrides.

## Shared file storage

The host can run one S3 server (SeaweedFS) for all previews. A project that turns it on gets a bucket and a key for each preview:

```nix
services.pr-previews = {
  storage = {
    enable = true;
    host = "storage.preview.example.com";
  };
  projects.myapp.storage = {
    enable = true;
    variables = {
      endpoint = "S3_ENDPOINT";
      bucket = "S3_BUCKET";
      accessKey = "S3_ACCESS_KEY_ID";
      secretKey = "S3_SECRET_ACCESS_KEY";
    };
    environment.S3_FORCE_PATH_STYLE = "true";
  };
};
```

- **Address.** A file is at `https://<host>/<bucket>/<key>`, so the S3 client of the application needs path-style addresses. All buckets share one host, because a certificate for each bucket can reach the weekly limit of Let's Encrypt.
- **Settings.** `create` writes the four variables, and those of `environment`, to `pr-<N>/storage.env`. The start script loads them over the shared `envFile`.
- **Access.** A file is private, unless its upload has the ACL `public-read`. The key of a preview reaches its own bucket only. A browser can upload from any origin with a signed URL.
- **Life of the files.** The bucket is `<project>-pr-<N>`. A new deploy keeps it. `destroy` removes it.
- **Linked previews.** `shareWith` prints the bucket of another preview, for example `worker-pr-7`. Both previews then use that bucket, and it stays until the last one goes away.
- **Builds that cannot use it.** `supported` is a test on the build. When it fails, the preview starts with empty key variables, so that it never writes to a storage that the shared `envFile` names.

**Limits.** All files are in an image file of `hardLimit` MiB (8192), which takes only the space that the files need. A sweep runs every minute and makes buckets read-only until there is space again:

- When the previews store more than `softLimit` MiB (5120). A preview that was created with `--large-files` may go on up to the hard limit. The next `create` without the flag ends the permission.
- When the host has less than `minFreeDisk` MiB free (3072). This stops the uploads of every preview. A fast upload can pass both limits before the next sweep.

The sweep also removes the bucket of a preview whose directory is gone, and each bucket that no preview uses. An upload in parts that nobody finished counts toward the limits, and no list of files shows it. The sweep removes it 24 hours after its start, also when it still runs. When the server stops during an upload, the data of the part in progress, or of a file that is sent in one request, stays too. It counts toward the limits, and the sweep cannot remove it: it goes away when the preview closes. Do not store other data on this server.

`pr-previews-storage list` shows the buckets, their sizes, and the free space. The state is in `/var/lib/pr-previews-storage`. The server listens on 127.0.0.1, on `basePort` (13500) to `basePort + 13`. It has its own system user.

For the operator of the host:

- A change of `hardLimit`, `reserve`, `volumeSize`, `memoryMax`, the ports or the package restarts the server. Uploads fail for about half a minute.
- `pr-previews-storage` needs root.
- A preview from before the storage was on keeps the storage of its `envFile` until its next deploy.
- For linked previews, the flag `--large-files` on one of the two is enough.
- A deleted or replaced file counts toward the limit until the server cleans up. This takes about 15 minutes, and longer for a file that is small next to `volumeSize`. A closed preview gives its space back at once; after the image was full, uploads work again within about a minute.

## DNS and TLS requirements

- A wildcard DNS record: `*.preview.example.com → your server`.
- Certificates, two options:
  - **Per-hostname (default, zero setup)**: Caddy issues an HTTP-01 cert per
    preview hostname on first request. Works out of the box and is what the
    reference deployment runs. Mind Let's Encrypt's ~50 new certs per
    registered domain per week — fine for typical PR volume, an issue for
    very high churn.
  - **Wildcard (for scale)**: one DNS-01 cert covers unlimited PRs, but
    Caddy needs a [caddy-dns plugin](https://github.com/caddy-dns) for your
    DNS provider.
- Keep `hostPattern` a **single DNS label** under one parent
  (`myapp-pr-@id@.preview.example.com`, never
  `pr-@id@.myapp.preview.example.com`) — it keeps all projects under one
  wildcard DNS record, one cookie parent for paired services, and one
  wildcard cert if you use one.
- Cookie scope: all instances under one parent share that parent's cookie
  scope. That is deliberate for paired services (suffix your cookies per PR);
  use host-only cookies otherwise.

## Moving domains

Set the new `hostPattern` and list the old pattern in `redirectFrom`:

```nix
hostPattern = "pr-@id@.new-domain.example";
redirectFrom = [ "pr-@id@.old-domain.example" ];
```

Every preview then also answers on the legacy hostname with a 301 to the
new one. Existing previews migrate on their next deploy; drop
`redirectFrom` once old links are out of circulation. (301s are reliable
for browsers; API clients that persisted old URLs may mishandle redirected
non-GET requests — they pick up the new URL on their next redeploy.)

## Migrating an existing preview setup

Adopting the module for previews that already exist on a host? Three
continuity rules, learned the hard way:

1. **Keep the user, group, and per-project `previewsDir`** your instances
   already use — existing state dirs and DB clusters must stay owned and
   found.
2. **Pin `homeDir` to the user's original home.** sshd resolves the CI
   deploy key's `~/.ssh/authorized_keys` relative to it; changing the home
   silently breaks CI SSH with "Permission denied (publickey)".
3. Script names, unit names, and Caddy config filenames derive from the
   project name — keep the name and running instances survive the switch
   untouched (units carry `restartIfChanged = false`).

## CI wiring

See `examples/github-actions/` for a complete deploy + cleanup pair
(build → cachix push → SSH create; on close → SSH destroy). The server-side
interface is just the two sudo-whitelisted commands, so any forge works.
Fork-PR safety is your CI's job — read
[docs/trust-model.md](docs/trust-model.md) before enabling previews on a
public repo.

## Docs

- [Trust model](docs/trust-model.md) — what previews may run, secrets policy,
  fork-PR gating.
- [Roadmap](docs/roadmap.md) — idle reaping, reconcile sweep, resource
  limits, per-PR Postgres, and friends.
- Option reference: `nix build .#options-doc`.

## License

MIT.
