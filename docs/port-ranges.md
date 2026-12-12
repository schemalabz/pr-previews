# Port ranges

`create` and `destroy` accept PR numbers 1 through 9999, and an instance
listens on `basePort + PR`. Every project therefore claims
`basePort+1 .. basePort+9999`, and so does every database cluster. That holds
for the project's whole lifetime, not only for the PRs open today. Evaluation
fails if any two of these ranges overlap:

```
services.pr-previews: port ranges overlap: project opencouncil (3001-12999) and project opencouncil-tasks (4001-13999). ...
```

Projects from different repositories have separate PR counters. Without the
check, an overlap stays silent until one repository's PR numbers reach the
other's ports. Then a deploy fails to bind, or two hostnames reach the same
process. Space basePorts at least 9999 apart.

The check covers only ranges the module manages. Keep other host services
outside them yourself.

## Moving a project to a new basePort

Instances are systemd units keyed by port (`<project>-preview@<port>`) with
`restartIfChanged = false`. Switching the host to a new basePort therefore
leaves every old-port instance running and serving its Caddy vhost. Its unit
now runs the new start script, which derives the PR number from the new
basePort. Until the instances are moved, a VM rehearsal
(`dev/port-migration.nix`) shows three failures:

| Event before migration | Result |
| --- | --- |
| CI redeploys PR N | The new instance starts on the new port and Caddy follows it, but the old instance keeps running. |
| CI destroys PR N | `destroy` stops the new-port unit, which is not running. The old instance is orphaned with its directory deleted. |
| An old instance crashes | systemd restarts it with the new script: `app not found at …/pr--35989/app`, retried every 5 s. |

`docs/move-base-port.sh` handles all three. For each unit in the old range,
it stops the unit. If the PR directory still holds a build, it re-creates the
PR from that build on the new port. Each preview is down for its startup
time. Re-creating also rewrites the Caddy vhost. The script is idempotent, and
the VM rehearsal runs the same file.

Procedure:

1. Pick a new range that overlaps neither another project's range nor the
   project's own old range. The script identifies old instances by range.
2. Change `basePort` and switch the host.
3. Right after the switch, run as root:
   `bash move-base-port.sh <project> <old-base-port>`
   (`PREVIEWS_DIR=…` if the project overrides `previewsDir`).
4. Check that no unit is left in the old range:
   `systemctl list-units '<project>-preview@*' --plain --no-legend`.

If a re-create fails, that preview stays down until CI redeploys it. The old
unit cannot be restarted, because its start script now uses the new basePort.

CI should not compute ports. The create script prints the port and unit, and
the module is the only place that knows the layout.

## opencouncil.dev (November 2026)

| Range | Before | After |
| --- | --- | --- |
| opencouncil | 3001–12999 | unchanged |
| opencouncil-tasks | 4001–13999 | **40001–49999** |
| notis | 20001–29999 | unchanged |
| opencouncil cluster | 30001–39999 | unchanged |

opencouncil PR #1001 would have received port 4001, which belongs to tasks
PR #1. In November 2026, opencouncil PRs had reached #965. opencouncil-tasks
moves because it has fewer live previews. It also has no database or
sibling port references. Its paired opencouncil preview links to it by
hostname, not by port. opencouncil keeps 3000 because most live previews run
there, and its docs and `CLAUDE.md` describe `3000 + N`.

40001–49999 is unused on the host. It lies inside Linux's default ephemeral
port range (32768–60999), as the cluster range already does. A preview may
rarely fail to bind because an outgoing connection holds its port. Reserving
the ranges with `net.ipv4.ip_local_reserved_ports` removes that risk.

The gateway (8400) and the health endpoint (9101) sit inside opencouncil's
range, at PRs #5400 and #6101. That is far off, but the nix-openclaw comment
that calls them "outside the 3000-4999 range" is wrong about the ranges.

### Rollout

The host locks every input, so steps 1–3 change nothing live.

1. **pr-previews**: merge the range assertion.
2. **opencouncil-tasks**: one PR containing the following changes:
   - `flake.nix`: `previews.opencouncil-tasks.basePort = 40000;`
   - `.github/workflows/preview-deploy.yml`: delete `PORT=$((4000 + PR_NUM))`,
     drop `on port $PORT` from the echo, and delete the
     `echo "Port: $PORT" >> $GITHUB_STEP_SUMMARY` line.
   - `.github/workflows/preview-cleanup.yml`: delete `PORT=$((4000 + PR_NUM))`,
     drop ` (port $PORT)` from the echo, and change the comment line to
     `'- Preview service\n'`.
   - `docs/guides/preview-deployments.md`: replace `4000+N` with `40000+N`.
     The examples become `opencouncil-tasks-preview@40123` for PR #123, and
     the "tasks on 4000+N" and "base port 4000" lines change to match.
3. **opencouncil** (no layout change; stops CI hard-coding it): in
   `preview-deploy.yml` delete `PORT=$((3000 + PR_NUM))` (~:304), the
   `on port $PORT` text and the `Port:` summary line. In `preview-cleanup.yml`
   delete `PORT=$((3000 + PR_NUM))`, ` (port $PORT)` and the port in the
   comment (`(3000 + prNumber)`).
4. **nix-openclaw**: in one commit, bump the `opencouncil-tasks` and
   `pr-previews` inputs. Bumping `pr-previews` alone fails evaluation on the
   overlap, which is intended. Also correct the gateway comment in
   `module.nix`.
5. **Host**: run the preflight and verify steps as root on the host. Run the migration from your machine:

   ```bash
   # Preflight: create deletes legacy pr-N.conf / tasks-pr-N.conf for the PR
   # number it creates, whichever project they belong to. Expect no output.
   ls /etc/caddy/conf.d/pr-*.conf /etc/caddy/conf.d/tasks-pr-*.conf 2>/dev/null
   opencouncil-tasks-preview-list

   # Deploy (the usual nixos-rebuild switch for the preview host), then,
   # from a pr-previews checkout:
   ssh root@<preview-host> bash -s opencouncil-tasks 4000 < docs/move-base-port.sh

   # Verify: units and vhosts use 40001-49999 only, and previews answer.
   systemctl list-units 'opencouncil-tasks-preview@*' --plain --no-legend
   grep -h reverse_proxy /etc/caddy/conf.d/opencouncil-tasks-pr-*.conf
   for d in /var/lib/opencouncil-tasks-previews/pr-*; do
     n=${d##*pr-}; curl -s -o /dev/null -w "PR $n %{http_code}\n" "https://pr-$n.tasks.opencouncil.dev/health"
   done
   ```

Run the migration immediately after the switch. A tasks push or close in the
meantime is cleaned up by the script. Closing the window keeps crashed old
instances from looping.
