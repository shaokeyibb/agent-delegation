#!/usr/bin/env bash
# Emit only STATE CHANGES, so one persistent monitor covers every run including ones
# dispatched later. Runs already finished at startup are baselined, not replayed.
#
# Two things here are deliberate, and both were bugs first:
#   * `bash "$HERE/watch.sh"`, not `"$HERE/watch.sh"` -- a checkout that lost the execute
#     bit (a zip, a copy onto a filesystem without one, a plain `git add` of a 644 file)
#     turns the direct call into "permission denied", and a monitor sees a watcher that
#     reports nothing at all -- which looks exactly like no runs finishing.
#   * The seen-set is a file, not an associative array: `declare -A` is bash 4, and the
#     system bash on macOS is 3.2, where this script would have died on its first line.
# Nothing here swallows stderr, for the same reason: a watcher that fails quietly is
# indistinguishable from a quiet watcher.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SEEN="${TMPDIR:-/tmp}/agent-watch-seen.$$"
: > "$SEEN"
trap 'rm -f "$SEEN"' EXIT INT TERM

bash "$HERE/watch.sh" | grep '^DONE ' >> "$SEEN"
while true; do
  bash "$HERE/watch.sh" | grep '^DONE ' | while IFS= read -r line; do
    grep -Fxq "$line" "$SEEN" || { echo "$line"; printf '%s\n' "$line" >> "$SEEN"; }
  done
  sleep "${AGENT_WATCH_INTERVAL:-20}"
done
