#!/usr/bin/env bash
# Move a project's live previews to its new basePort. Run as root right
# after switching the host to a configuration with the new basePort.
#
#   move-base-port.sh <project> <old-base-port>
#
# Instances are keyed by port and carry restartIfChanged=false, so the
# switch leaves every old-port instance running on a unit whose start script
# now derives PR numbers from the new basePort. For each instance in the
# old range this stops it, then re-creates the PR from the build its
# directory still points at. An old-port instance whose PR directory is gone
# (destroyed after the switch) is only stopped. See docs/port-ranges.md.
#
# PREVIEWS_DIR overrides the default /var/lib/<project>-previews.
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "Usage: $0 <project> <old-base-port>" >&2
  exit 1
fi
project="$1"
old_base="$2"
unit="$project-preview"
previews_dir="${PREVIEWS_DIR:-/var/lib/$project-previews}"
failed=0

for instance in $(systemctl list-units "$unit@*" --all --plain --no-legend | awk '{print $1}'); do
  port="${instance#"$unit"@}"
  port="${port%.service}"
  pr_num=$((port - old_base))
  if [ "$pr_num" -lt 1 ] || [ "$pr_num" -gt 9999 ]; then
    continue
  fi

  echo "PR #$pr_num: stopping $instance"
  systemctl stop "$instance" || true
  systemctl reset-failed "$instance" 2>/dev/null || true

  app="$previews_dir/pr-$pr_num/app"
  if [ ! -L "$app" ]; then
    echo "PR #$pr_num: no deployed build at $app; left stopped"
    continue
  fi
  if ! "$unit-create" "$pr_num" "$(readlink "$app")"; then
    echo "PR #$pr_num: re-create failed; redeploy it from CI" >&2
    failed=1
  fi
done

exit "$failed"
