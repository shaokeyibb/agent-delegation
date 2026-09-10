#!/usr/bin/env bash
# Resume a finished run in its own session, with a new brief.
#
# When a read-only reviewer finishes and its findings ARE the follow-up work, resume that
# same session rather than briefing a fresh one: it already holds the whole branch in
# context. The invariant this preserves -- whoever changed the code is never the one who
# signs off on it -- still holds, because the review was written and harvested BEFORE the
# run gained write access. Relaying AGAIN to bless that fix is not sound; dispatch fresh.
#
# A relay that cannot find the session MUST fail loudly. Starting a fresh session instead
# looks identical from the outside while carrying none of the context that justified
# relaying at all.
#
# Two CLIs have no resume lane and say so rather than degrading: `cursor-agent`, and
# `dsh --profile headless`, which is one task per process by construction.
set -uo pipefail

AGENT= FROM= NAME= WORKTREE= BRIEF= MODEL= EFFORT=
while [ $# -gt 0 ]; do
  case "$1" in
    --agent) AGENT="$2"; shift 2 ;;
    --from) FROM="$2"; shift 2 ;;
    --name) NAME="$2"; shift 2 ;;
    --worktree) WORKTREE="$2"; shift 2 ;;
    --brief) BRIEF="$2"; shift 2 ;;
    --model) MODEL="$2"; shift 2 ;;
    --effort) EFFORT="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$AGENT" ] && [ -n "$FROM" ] && [ -n "$NAME" ] && [ -n "$WORKTREE" ] && [ -n "$BRIEF" ] || {
  echo "usage: relay.sh --agent <codex|codebuddy|claude|omp|opencode> --from <prev-run> --name <run> --worktree <path> --brief <file> [--model M]" >&2
  exit 2
}
case "$AGENT" in
  codex|codebuddy|claude|omp|opencode) ;;
  cursor) echo "cursor has no resume lane: dispatch a fresh run instead" >&2; exit 2 ;;
  deepseek-harness) echo "deepseek-harness headless is one task per process and cannot resume: dispatch a fresh run and restate the context" >&2; exit 2 ;;
  *) echo "unsupported agent: $AGENT" >&2; exit 2 ;;
esac

KEY=$(printf '%s' "$AGENT" | tr 'a-z-' 'A-Z_')
case "$AGENT" in
  codex) EXE=codex ;; codebuddy) EXE=codebuddy ;; claude) EXE=claude ;;
  omp) EXE=omp ;; opencode) EXE=opencode ;;
esac
eval "OVERRIDE=\${AGENT_CLI_${KEY}:-}"
[ -n "$OVERRIDE" ] && EXE="$OVERRIDE"
command -v "$EXE" >/dev/null 2>&1 || { echo "$AGENT CLI not on PATH: $EXE" >&2; exit 2; }

if [ -z "$MODEL" ]; then eval "MODEL=\${AGENT_MODEL_${KEY}:-\${AGENT_MODEL:-}}"; fi
[ -n "$MODEL" ] || { echo "no model: pass --model, or set AGENT_MODEL_$KEY / AGENT_MODEL" >&2; exit 2; }
if [ -z "$EFFORT" ]; then eval "EFFORT=\${AGENT_EFFORT_${KEY}:-\${AGENT_EFFORT:-}}"; fi

[ -d "$WORKTREE" ] || { echo "worktree does not exist: $WORKTREE" >&2; exit 2; }
WT=$(cd "$WORKTREE" && pwd -P)
TOP=$(git -C "$WT" rev-parse --show-toplevel 2>/dev/null || true)
[ "$TOP" = "$WT" ] || { echo "preflight FAILED: '$WT' resolves to '$TOP' -- refusing" >&2; exit 1; }
COMMON=$(git -C "$WT" rev-parse --path-format=absolute --git-common-dir)
MAIN=$(dirname "$COMMON")
[ "$WT" != "$MAIN" ] || { echo "preflight FAILED: target is the MAIN repository -- refusing" >&2; exit 1; }
[ -f "$BRIEF" ] || { echo "brief not found: $BRIEF" >&2; exit 2; }
BRIEF_ABS=$(cd "$(dirname "$BRIEF")" && pwd -P)/$(basename "$BRIEF")

RUNS="${AGENT_RUNS:-$MAIN/.agent-runs/$AGENT}"
FROM_LOG="$RUNS/$FROM.log"
[ -f "$FROM_LOG" ] || { echo "no transcript for the previous run: $FROM_LOG" >&2; exit 2; }

mtime() { stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null; }

# --- find what to resume ------------------------------------------------------
# Three shapes, none of them interchangeable, each failing loudly when it comes up empty.
SID= SESSION_FILE=
case "$AGENT" in
  omp)
    # The dispatch gave the run its own --session-dir, so the session is a PATH on disk
    # and `omp -r <path>` takes it directly. Nothing is scraped, so nothing can be misread.
    SDIR="$RUNS/$FROM.session"
    SESSION_FILE=$(ls -t "$SDIR"/*.jsonl 2>/dev/null | head -1 || true)
    [ -n "$SESSION_FILE" ] || { echo "relay FAILED: no session file under $SDIR -- refusing to degrade into a fresh session (that discards the entire reason to relay)" >&2; exit 1; }
    ;;
  opencode)
    # opencode keeps its own session index. Ask it, filtered to this worktree and to
    # sessions created no earlier than the previous run's dispatch (.before's mtime),
    # and take the newest -- rather than reading an id out of a transcript that only
    # carries one when --print-logs is on.
    SINCE=$(mtime "$RUNS/$FROM.before" 2>/dev/null || echo 0)
    SINCE_MS=$(( (SINCE - 60) * 1000 ))
    # Listed FROM THE WORKTREE: opencode scopes its session index by the invoking
    # directory's project, so asking from anywhere else can miss the run entirely.
    LIST=$(cd "$WT" && "$EXE" session list --format json -n 200 2>/dev/null || true)
    if command -v jq >/dev/null 2>&1; then
      SID=$(printf '%s' "$LIST" | jq -r --arg d "$WT" --argjson t "$SINCE_MS" \
        '[.[] | select(.directory == $d) | select(.created >= $t)] | sort_by(.created) | last | .id // empty' 2>/dev/null || true)
    else
      # No jq: the listing is pretty-printed one field per line, and `directory` closes
      # each object, so a line-oriented pass is enough.
      SID=$(printf '%s' "$LIST" | awk -v d="$WT" -v t="$SINCE_MS" '
        function val(s) { sub(/^[^:]*:[[:space:]]*/, "", s); gsub(/^"|",?$|,$/, "", s); return s }
        /"id"[[:space:]]*:/       { id = val($0) }
        /"created"[[:space:]]*:/  { cr = val($0) + 0 }
        /"directory"[[:space:]]*:/{ dir = val($0); if (dir == d && cr >= t && cr >= best) { best = cr; sid = id } }
        END { print sid }')
    fi
    [ -n "$SID" ] || { echo "relay FAILED: opencode lists no session for $WT since run '$FROM' started -- refusing to degrade into a fresh session (that discards the entire reason to relay)" >&2; exit 1; }
    ;;
  *)
    # Session id shapes differ per CLI; a miss must throw rather than silently start fresh.
    SID=$(grep -oiE 'session[_ -]?id["'"'"':[:space:]]+[0-9a-f-]{16,}' "$FROM_LOG" | head -1 | grep -oE '[0-9a-f-]{16,}' | head -1 || true)
    [ -n "$SID" ] || SID=$(grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' "$FROM_LOG" | head -1 || true)
    [ -n "$SID" ] || { echo "relay FAILED: no session id in $FROM.log -- refusing to degrade into a fresh session (that discards the entire reason to relay)" >&2; exit 1; }
    ;;
esac

mkdir -p "$RUNS"
LOG="$RUNS/$NAME.log"; OUT="$RUNS/$NAME.out"
BEFORE="$RUNS/$NAME.before"; EXITF="$RUNS/$NAME.exit"
for f in "$LOG" "$OUT" "$BEFORE" "$EXITF"; do [ -e "$f" ] && unlink "$f"; done
git -C "$WT" status --porcelain --ignored > "$BEFORE"

TMP="${TMPDIR:-/tmp}"
POINTER="Read the file $BRIEF_ABS -- it is your complete brief for this run. Follow every requirement in it."
RUNNER="$TMP/agent-relay-$AGENT-$NAME.sh"
{
  echo '#!/usr/bin/env bash'
  echo "cd '$WT' || exit 1"
  case "$AGENT" in
    codex)
      EFF=${EFFORT:-medium}
      echo "'$EXE' exec resume '$SID' -m '$MODEL' -c model_reasoning_effort='\"$EFF\"' --dangerously-bypass-approvals-and-sandbox -o '$OUT' - < '$BRIEF_ABS' > '$LOG' 2>&1" ;;
    codebuddy)
      echo "'$EXE' -p --output-format text --model '$MODEL' -y --permission-mode bypassPermissions --resume '$SID' '$POINTER' > '$LOG' 2>&1 < /dev/null" ;;
    claude)
      echo "'$EXE' -p --model '$MODEL' --dangerously-skip-permissions -r '$SID' '$POINTER' > '$LOG' 2>&1 < /dev/null" ;;
    omp)
      THINK=""; [ -n "$EFFORT" ] && THINK="--thinking '$EFFORT'"
      # Same session directory as the run being relayed: the follow-up belongs to that thread.
      echo "'$EXE' -p --model '$MODEL' --approval-mode yolo $THINK --session-dir '$RUNS/$FROM.session' -r '$SESSION_FILE' '$POINTER' > '$LOG' 2>&1 < /dev/null" ;;
    opencode)
      VARIANT=""; [ -n "$EFFORT" ] && VARIANT="--variant '$EFFORT'"
      echo "'$EXE' run --model '$MODEL' --auto --session '$SID' $VARIANT '$POINTER' > '$LOG' 2>&1 < /dev/null" ;;
  esac
  echo "code=\$?"
  [ "$AGENT" = codex ] || echo "[ -f '$LOG' ] && tail -n 400 '$LOG' > '$OUT'"
  echo "printf '%s' \"\$code\" > '$EXITF'"
} > "$RUNNER"
chmod +x "$RUNNER"
nohup "$RUNNER" >/dev/null 2>&1 </dev/null &
echo "preflight ok: $WT (relay ${SID:-$SESSION_FILE} from $FROM)"
echo "$NAME PID=$! agent=$AGENT worktree=$(basename "$WT") relayed=${SID:-$SESSION_FILE}"
