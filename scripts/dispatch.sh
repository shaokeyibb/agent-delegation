#!/usr/bin/env bash
# Dispatch a coding-agent CLI as a detached background worker on a git worktree.
#
# Usage:
#   dispatch.sh --agent <codex|cursor|codebuddy|claude|omp|opencode|deepseek-harness|grok> \
#               --name <run> --worktree <path> --brief <file> \
#               [--model M] [--effort E] [--read-only]
#
# The model is REQUIRED: pass --model, or set AGENT_MODEL (or AGENT_MODEL_<AGENT>).
# This skill deliberately hard-codes no model id -- ids change, and a stale default
# fails late in a way that looks like a task problem rather than a config one.
# For deepseek-harness the model is `<provider>/<model>` (dsh routes by provider).
#
# Writes a sentinel quartet so a run's state is answerable from disk:
#   <runs>/<name>.before  tree snapshot at dispatch (--ignored, so vendored writes show)
#   <runs>/<name>.log     streaming transcript
#   <runs>/<name>.out     the deliverable (final message)
#   <runs>/<name>.exit    written LAST -- its existence IS the completion signal
#
# Portability: bash 3.2 (macOS system bash) upwards; Linux, macOS, WSL, Git Bash.
set -uo pipefail

AGENT= NAME= WORKTREE= BRIEF= MODEL= EFFORT= READ_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --agent) AGENT="$2"; shift 2 ;;
    --name) NAME="$2"; shift 2 ;;
    --worktree) WORKTREE="$2"; shift 2 ;;
    --brief) BRIEF="$2"; shift 2 ;;
    --model) MODEL="$2"; shift 2 ;;
    --effort) EFFORT="$2"; shift 2 ;;
    --read-only) READ_ONLY=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$AGENT" ] && [ -n "$NAME" ] && [ -n "$WORKTREE" ] && [ -n "$BRIEF" ] || {
  echo "usage: dispatch.sh --agent <codex|cursor|codebuddy|claude|omp|opencode|deepseek-harness|grok|agy> --name <run> --worktree <path> --brief <file> [--model M] [--effort E] [--read-only]" >&2
  exit 2
}

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
# Agent name -> env-var suffix: uppercase, hyphens to underscores.
KEY=$(printf '%s' "$AGENT" | tr 'a-z-' 'A-Z_')

case "$AGENT" in
  codex)            EXE=codex ;;
  cursor)           EXE=cursor-agent ;;
  codebuddy)        EXE=codebuddy ;;
  claude)           EXE=claude ;;
  omp)              EXE=omp ;;
  opencode)         EXE=opencode ;;
  deepseek-harness) EXE=dsh ;;
  grok)             EXE=grok ;;
  agy)              EXE=agy ;;
  *) echo "unsupported agent: $AGENT" >&2; exit 2 ;;
esac
# AGENT_CLI_<AGENT> retargets the executable (a different name, or an absolute path).
eval "OVERRIDE=\${AGENT_CLI_${KEY}:-}"
[ -n "$OVERRIDE" ] && EXE="$OVERRIDE"
command -v "$EXE" >/dev/null 2>&1 || {
  echo "$AGENT CLI not on PATH: $EXE" >&2
  [ "$AGENT" = deepseek-harness ] && echo "  install it with: npm i -g @deepseek-ai/dsh   (or set AGENT_CLI_DEEPSEEK_HARNESS=<path>)" >&2
  # grok installs into its own home rather than a PATH directory, so a working install is
  # routinely invisible to `command -v` -- name the usual location instead of implying
  # it is missing.
  [ "$AGENT" = grok ] && echo "  grok installs to ~/.grok/bin/grok -- set AGENT_CLI_GROK=\$HOME/.grok/bin/grok, or put that directory on PATH" >&2
  exit 2
}

if [ -z "$MODEL" ]; then
  eval "MODEL=\${AGENT_MODEL_${KEY}:-\${AGENT_MODEL:-}}"
fi
[ -n "$MODEL" ] || { echo "no model: pass --model, or set AGENT_MODEL_$KEY / AGENT_MODEL" >&2; exit 2; }
# ACP lanes are driven by scripts/acp_client.py. Per-CLI differences live in its table.
case "$AGENT" in
  agy|cursor|omp|grok) command -v python3 >/dev/null 2>&1 || { echo "$AGENT lane needs python3 on PATH (it runs scripts/acp_client.py)" >&2; exit 2; } ;;
esac
if [ -z "$EFFORT" ]; then eval "EFFORT=\${AGENT_EFFORT_${KEY}:-\${AGENT_EFFORT:-}}"; fi

# --- preflight ---------------------------------------------------------------
# A half-removed worktree keeps its files but loses its .git pointer, so git walks UP
# and resolves it to the MAIN repository. An existence check passes; a dispatch there
# edits the trunk. Only git's own resolution can see this.
[ -d "$WORKTREE" ] || { echo "worktree does not exist: $WORKTREE" >&2; exit 2; }
WT=$(cd "$WORKTREE" && pwd -P)
TOP=$(git -C "$WT" rev-parse --show-toplevel 2>/dev/null || true)
[ "$TOP" = "$WT" ] || { echo "preflight FAILED: '$WT' resolves to '$TOP' -- refusing (likely a half-removed worktree)" >&2; exit 1; }
# The check above cannot catch the main repo being passed in: a repo resolves to itself.
COMMON=$(git -C "$WT" rev-parse --path-format=absolute --git-common-dir)
MAIN=$(dirname "$COMMON")
[ "$WT" != "$MAIN" ] || { echo "preflight FAILED: target is the MAIN repository -- refusing. Workers go in worktrees, read-only included." >&2; exit 1; }
[ -f "$BRIEF" ] || { echo "brief not found: $BRIEF" >&2; exit 2; }
BRIEF_ABS=$(cd "$(dirname "$BRIEF")" && pwd -P)/$(basename "$BRIEF")

RUNS="${AGENT_RUNS:-$MAIN/.agent-runs/$AGENT}"
mkdir -p "$RUNS"
LOG="$RUNS/$NAME.log"; OUT="$RUNS/$NAME.out"
BEFORE="$RUNS/$NAME.before"; EXITF="$RUNS/$NAME.exit"
for f in "$LOG" "$OUT" "$BEFORE" "$EXITF"; do [ -e "$f" ] && unlink "$f"; done
# --ignored is required: plain --porcelain hides ignored paths, so a run that wrote a
# large dependency tree shows a clean status and the snapshot proves nothing.
git -C "$WT" status --porcelain --ignored > "$BEFORE"

TMP="${TMPDIR:-/tmp}"
# How the brief reaches the agent differs, and getting it wrong fails SILENTLY:
#   codex  -- stdin, so multi-line quoting never has to survive a shell.
#   others -- measured: passing a large brief as an argv element makes the CLI return
#             immediately with a few-byte log and exit code 0, which a monitor reports
#             as DONE. So they get the PATH and read the file themselves.
POINTER="Read the file $BRIEF_ABS -- it is your complete brief for this run. Follow every requirement in it. When done, answer in the form its delivery section asks for; your final message IS the deliverable."

# --- deepseek-harness: per-run settings document ------------------------------
# dsh takes no --model and no permission flag: both live in the settings document,
# and the SAVED SELECTION THERE BEATS a --patch overlay (measured: patching
# agent-default-model changed nothing while ~/.dsh/settings.yaml pinned a provider).
# So the run gets its own settings file -- the user's, minus the two blocks we own,
# plus ours -- and a one-row patch pointing the settings plugin at it. Copying the
# rest matters: `llm-pi-ai.providers` is where custom provider routes are declared.
if [ "$AGENT" = deepseek-harness ]; then
  case "$MODEL" in
    */*) DSH_PROVIDER=${MODEL%%/*}; DSH_MODEL=${MODEL#*/} ;;
    *) echo "deepseek-harness needs --model <provider>/<model> (e.g. deepseek-official/deepseek-v4-flash); got '$MODEL'" >&2; exit 2 ;;
  esac
  if [ "$READ_ONLY" = 1 ]; then DSH_PRESET=read-only; else DSH_PRESET=danger-full-access; fi
  RUN_SETTINGS="$RUNS/$NAME.settings.yaml"
  RUN_PATCH="$RUNS/$NAME.patch.yml"
  : > "$RUN_SETTINGS"
  SRC_SETTINGS="${DSH_HOME:-$HOME/.dsh}/settings.yaml"
  if [ -f "$SRC_SETTINGS" ]; then
    awk '/^[^[:space:]#]/{skip=($0 ~ /^(agent-default-model|permission):/)?1:0} !skip{print}' \
      "$SRC_SETTINGS" >> "$RUN_SETTINGS"
  fi
  {
    echo "agent-default-model:"
    echo "  provider: $DSH_PROVIDER"
    echo "  model: $DSH_MODEL"
    echo "permission:"
    echo "  defaultPreset: $DSH_PRESET"
  } >> "$RUN_SETTINGS"
  printf -- "- id: settings\n  config:\n    path: %s\n    watch: false\n" "$RUN_SETTINGS" > "$RUN_PATCH"
fi

# --- opencode: per-run read-only agent ----------------------------------------
# opencode's own `plan` agent sets edits to ASK, and --auto approves anything not
# explicitly DENIED -- so `--agent plan --auto` is a writing agent. The read-only lane
# therefore ships its own agent definition with the mutating tools removed AND denied,
# through OPENCODE_CONFIG_CONTENT, which outranks a project opencode.json in the tree.
OC_RO_AGENT=agent-delegation-readonly
OC_RO_CONFIG='{"agent":{"'$OC_RO_AGENT'":{"description":"read-only reviewer dispatched by agent-delegation","mode":"primary","tools":{"write":false,"edit":false,"patch":false},"permission":{"write":"deny","edit":"deny","patch":"deny"}}}}'

RUNNER="$TMP/agent-runner-$AGENT-$NAME.sh"
{
  echo '#!/usr/bin/env bash'
  echo "cd '$WT' || exit 1"
  case "$AGENT" in
    codex)
      EFF=${EFFORT:-medium}
      echo "'$EXE' exec -m '$MODEL' -c model_reasoning_effort='\"$EFF\"' $([ "$READ_ONLY" = 1 ] || echo '--dangerously-bypass-approvals-and-sandbox') -o '$OUT' - < '$BRIEF_ABS' > '$LOG' 2>&1"
      ;;
    codebuddy)
      # -y alone is not enough: its own help says HIGH/CRITICAL still prompt, and under -p
      # there is nobody to answer, so those operations are silently denied and the run looks
      # read-only. bypassPermissions is the CLI's own full-pass mode.
      if [ "$READ_ONLY" = 1 ]; then PERM=""; else PERM="-y --permission-mode bypassPermissions"; fi
      echo "'$EXE' -p --output-format text --model '$MODEL' $PERM '$POINTER' > '$LOG' 2>&1 < /dev/null"
      ;;
    claude)
      if [ "$READ_ONLY" = 1 ]; then PERM=""; else PERM="--dangerously-skip-permissions"; fi
      echo "'$EXE' -p --model '$MODEL' $PERM '$POINTER' > '$LOG' 2>&1 < /dev/null"
      ;;
    opencode)
      VARIANT=""; [ -n "$EFFORT" ] && VARIANT="--variant '$EFFORT'"
      if [ "$READ_ONLY" = 1 ]; then
        echo "export OPENCODE_CONFIG_CONTENT='$OC_RO_CONFIG'"
        LANE="--agent $OC_RO_AGENT --auto"
      else
        LANE="--auto"
      fi
      # Two flags, two different reasons, and only one of them is about the hang:
      # --auto because a detached worker has nobody to approve anything, and </dev/null
      # because an OPEN stdin is what makes `opencode run` sit there forever -- measured:
      # no output, no .exit, a zero-byte log, indistinguishable from a dead run, while the
      # same command with stdin closed exits in under two seconds.
      echo "'$EXE' run --model '$MODEL' $LANE $VARIANT '$POINTER' > '$LOG' 2>&1 < /dev/null"
      ;;
    deepseek-harness)
      # stdout is exactly the final answer and stderr is reasoning + `dsh: CODE: message`,
      # so the streams are split: .out is the deliverable with no tail heuristic, and an
      # empty .out means the run produced nothing -- which is what the monitor reads.
      if [ "$READ_ONLY" = 1 ]; then PM=read-only; else PM=danger-full-access; fi
      echo "export DSH_PERMISSION_MODE='$PM'"
      echo "'$EXE' --patch '$RUN_PATCH' --profile headless '$POINTER' > '$OUT' 2> '$LOG' < /dev/null"
      ;;
    agy|cursor|omp|grok)
      # ACP, not print mode. acp_client.py owns the per-CLI command, the skip-permissions
      # flag, the model switch and the read-only policy (its LANES table). The session id
      # is written to <run>.session-id the moment the session exists, so the relay reads a
      # file. stdout is the JSONL transcript (log growth = alive); .out is the assistant
      # text after the last tool call. --effort is ignored for agy and cursor (it is carried
      # in the model id). omp writes it to config id thinking on the ACP write lane; its
      # read-only policy is the print fallback declared in LANES, not a branch here.
      # grok writes it to config id reasoning_effort, and the client sends the lane's
      # default when --effort is omitted.
      if [ "$READ_ONLY" = 1 ]; then RO="--read-only"; else RO=""; fi
      EFF_ARG=""; [ -n "$EFFORT" ] && EFF_ARG="--effort '$EFFORT'"
      echo "python3 '$SCRIPT_DIR/acp_client.py' --lane '$AGENT' --exe '$EXE' --cwd '$WT' --brief '$BRIEF_ABS' --model '$MODEL' $EFF_ARG $RO --out '$OUT' --session-id-file '$RUNS/$NAME.session-id' > '$LOG' 2>&1 < /dev/null"
      ;;
  esac
  echo "code=\$?"
  case "$AGENT" in
    codex) : ;;  # codex writes .out itself via -o
    deepseek-harness|grok|agy|cursor|omp)
      # A dsh run with no assistant message still prints one empty line, and a one-byte
      # .out is not "missing" to anything reading it. Normalise it back to empty so the
      # monitor's MISSING signal keeps meaning what it says. The ACP lanes share that
      # guard: a lone newline must not pass for a deliverable.
      echo "[ -s '$OUT' ] && [ -z \"\$(tr -d '[:space:]' < '$OUT')\" ] && : > '$OUT'" ;;
    *) echo "[ -f '$LOG' ] && tail -n 400 '$LOG' > '$OUT'" ;;
  esac
  # .exit is written LAST on purpose: its existence is the completion signal.
  echo "printf '%s' \"\$code\" > '$EXITF'"
} > "$RUNNER"
chmod +x "$RUNNER"
nohup "$RUNNER" >/dev/null 2>&1 </dev/null &
PID=$!

echo "preflight ok: $WT"
if [ "$READ_ONLY" = 1 ]; then MODE_LABEL=readonly; else MODE_LABEL=write; fi
echo "$NAME PID=$PID agent=$AGENT worktree=$(basename "$WT") model=$MODEL mode=$MODE_LABEL"
echo "sentinel: $RUNS/$NAME.{log,out,before,exit}"
