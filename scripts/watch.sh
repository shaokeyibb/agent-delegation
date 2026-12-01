#!/usr/bin/env bash
# Report one state per run across every agent sentinel directory.
#
# The case this exists to catch: a run that died without writing .exit. A rate limit,
# an auth failure, or a dropped stream ends the process with the sentinel incomplete,
# and anything waiting on .exit waits forever.
#
# Portability: bash 3.2 (macOS system bash) upwards; Linux, macOS, WSL, Git Bash.
set -uo pipefail
COMMON=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || echo "$PWD/.git")
MAIN="${AGENT_MAIN_REPO:-$(dirname "$COMMON")}"
BASE="${AGENT_RUNS_ROOT:-$MAIN/.agent-runs}"

# Both causes are matched in the CLIs' own wording, measured against real failures:
#   `Invalid API key.` / `dsh: AUTH: OpenAI API error (403)` / `dsh: RATE_LIMIT: 429: ...`
cause_of() {
  if grep -qiE 'invalid[_ ]api[_ ]key|401 unauthorized|unauthorized|: AUTH:|insufficient_user_quota|insufficient_quota' "$1" 2>/dev/null; then
    echo " cause=AUTH"
  elif grep -qiE ': RATE_LIMIT:|rate[_ ]?limit|429|quota' "$1" 2>/dev/null; then
    echo " cause=LIMIT"
  fi
}

for dir in "$BASE"/*; do
  [ -d "$dir" ] || continue
  agent=$(basename "$dir")
  for log in "$dir"/*.log; do
    [ -e "$log" ] || continue
    name=$(basename "$log" .log)
    exitf="$dir/$name.exit"; outf="$dir/$name.out"
    if [ -f "$exitf" ]; then
      code=$(tr -d '[:space:]' < "$exitf")
      # An upstream failure writes a COMPLETE sentinel, so a monitor says DONE, not DEAD.
      # It shows up as a missing deliverable -- or, on the CLIs whose .out is the tail of
      # the transcript, as a nonzero exit with the error text sitting in .out looking like
      # one. Both get the cause line; neither is a result.
      cause=""
      if [ ! -s "$outf" ] || [ "$code" != "0" ]; then cause=$(cause_of "$log"); fi
      if [ ! -s "$outf" ]; then
        echo "DONE $agent/$name exit=$code result=MISSING$cause"
      else
        echo "DONE $agent/$name exit=$code result=$(wc -c < "$outf" | tr -d ' ')$cause"
      fi
    else
      echo "RUNNING $agent/$name log=$(wc -c < "$log" | tr -d ' ')"
    fi
  done
done
