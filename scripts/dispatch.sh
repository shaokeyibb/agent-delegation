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
# The agy lane is driven over ACP by a Python client shipped with this skill.
[ "$AGENT" != agy ] || command -v python3 >/dev/null 2>&1 || { echo "agy lane needs python3 on PATH (it runs scripts/acp_client.py)" >&2; exit 2; }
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

# --- grok: mint the session id at dispatch ------------------------------------
# Every other lane learns its session id AFTERWARDS, by scraping the transcript. grok
# accepts one up front (`-s <UUID>`, for a NEW conversation only), so the id is minted
# here and written beside the sentinel. Two things follow:
#   - the relay reads an exact address from a file instead of pattern-matching a log, so
#     it cannot mis-read one and cannot degrade into a fresh session;
#   - scraping would not have worked here anyway -- a grok run that SUCCEEDS leaves an
#     empty .log (stderr carries errors only), so there is no transcript to scrape.
# grok requires a valid, not-yet-used UUID; four sources, in order of availability.
if [ "$AGENT" = grok ]; then
  mint_uuid() {
    if [ -r /proc/sys/kernel/random/uuid ]; then cat /proc/sys/kernel/random/uuid; return 0; fi
    if command -v uuidgen >/dev/null 2>&1; then uuidgen | tr 'A-Z' 'a-z'; return 0; fi
    if command -v python3 >/dev/null 2>&1; then python3 -c 'import uuid; print(uuid.uuid4())'; return 0; fi
    # Last resort: assemble a v4 by hand. od is on every POSIX box; the literal `4` and
    # `a` are the version and variant nibbles, which a random hex dump would not set.
    h=$(od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \n')
    [ ${#h} -eq 32 ] || return 1
    printf '%s-%s-4%s-a%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:13:3}" "${h:17:3}" "${h:20:12}"
  }
  GROK_SID=$(mint_uuid) || { echo "cannot mint a session UUID for grok (no /proc uuid, uuidgen, python3 or od)" >&2; exit 2; }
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
    cursor)
      # Workspace Trust is required even for the read-only plan lane; --trust grants no exec.
      if [ "$READ_ONLY" = 1 ]; then MODE="--plan --trust"; else MODE="--force"; fi
      echo "'$EXE' -p --output-format text --model '$MODEL' $MODE '$POINTER' > '$LOG' 2>&1 < /dev/null"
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
    omp)
      # Measured: `omp -p` WRITES FILES with no permission flag at all, so omitting one
      # does not make a read-only lane. always-ask is what does: with no interactive UI
      # every mutating tool comes back "requires approval but no interactive UI available"
      # while the read tools keep working, and the run still exits 0.
      if [ "$READ_ONLY" = 1 ]; then PERM="--approval-mode always-ask"; else PERM="--approval-mode yolo"; fi
      THINK=""; [ -n "$EFFORT" ] && THINK="--thinking '$EFFORT'"
      # Its own session directory, so the relay resumes by PATH instead of scraping a log.
      echo "mkdir -p '$RUNS/$NAME.session'"
      echo "'$EXE' -p --model '$MODEL' $PERM $THINK --session-dir '$RUNS/$NAME.session' '$POINTER' > '$LOG' 2>&1 < /dev/null"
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
    grok)
      # --prompt-file reads the brief off disk, so the argv-size trap that ends a run
      # instantly with a few-byte log and exit 0 does not apply -- no pointer indirection
      # is needed and the brief never has to survive a shell.
      #
      # Read-only lane = --permission-mode plan, and it is the strongest of the eight.
      # Measured: the write tool is refused, the model then TRIES THE SHELL to create the
      # file anyway, and that is refused too -- the file did not appear. Read-only commands
      # still run (`git log -1 --format=%s` returned the real subject), so a reviewer can
      # still inspect and query. Contrast opencode, whose read-only lane stops at the tool
      # boundary and leaves bash able to write through a redirect.
      #
      # Streams are split like dsh's: stdout is exactly the final answer (measured: 233
      # bytes of report, no transcript noise) and stderr carries errors only. So .out is
      # the deliverable with no tail heuristic, and an empty .out means nothing was
      # produced. The flip side is in the SKILL: on grok a zero-byte .log is the NORMAL
      # shape of a healthy run, so log growth cannot be used to judge liveness here.
      if [ "$READ_ONLY" = 1 ]; then PERM=plan; else PERM=bypassPermissions; fi
      # high, not medium: this lane is reserved for work that earns an expensive model.
      # Valid levels are xhigh, high, medium, low -- and the CLI rejects anything else
      # (exit 1) rather than silently falling back, so a typo fails at dispatch.
      EFF=${EFFORT:-high}
      echo "printf '%s' '$GROK_SID' > '$RUNS/$NAME.session-id'"
      echo "'$EXE' -m '$MODEL' --reasoning-effort '$EFF' --permission-mode '$PERM' -s '$GROK_SID' --prompt-file '$BRIEF_ABS' --output-format plain > '$OUT' 2> '$LOG' < /dev/null"
      ;;
    agy)
      # ACP, not print mode: `agy acp` is a stdio JSON-RPC server, and acp_client.py drives
      # one turn of it -- session id, model switch, every tool call and the final message
      # arrive as typed messages instead of being scraped. The session id is written to
      # <run>.session-id the moment the session exists, so the relay reads a file.
      # Model ids carry the effort level (or are orchestrators that take none), so --effort
      # is not passed. stdout is the JSONL transcript (log growth = alive); .out is written
      # by the client: the assistant text after the last tool call.
      # Read-only lane: the agent runs WITHOUT --dangerously-skip-permissions, so it asks
      # before edits and commands, and the client approves only read/search/think/fetch
      # tool kinds. Shell commands are refused too -- a reviewer here reads, it cannot grep
      # through a shell.
      if [ "$READ_ONLY" = 1 ]; then SKIP=""; RO="--read-only"; else SKIP="--dangerously-skip-permissions"; RO=""; fi
      echo "python3 '$SCRIPT_DIR/acp_client.py' --agent-cmd \"'$EXE' acp $SKIP\" --cwd '$WT' --brief '$BRIEF_ABS' --model '$MODEL' $RO --out '$OUT' --session-id-file '$RUNS/$NAME.session-id' > '$LOG' 2>&1 < /dev/null"
      ;;
  esac
  echo "code=\$?"
  case "$AGENT" in
    codex) : ;;  # codex writes .out itself via -o
    deepseek-harness|grok|agy)
      # A dsh run with no assistant message still prints one empty line, and a one-byte
      # .out is not "missing" to anything reading it. Normalise it back to empty so the
      # monitor's MISSING signal keeps meaning what it says. grok shares the split-stream
      # shape, so it gets the same guard: a lone newline must not pass for a deliverable.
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
# Printed so the relay address is visible without opening a file, and as the reminder
# that on this lane a 0-byte .log is the healthy shape -- not a dead run.
[ "$AGENT" = grok ] && echo "grok: session=$GROK_SID (in $NAME.session-id) | .out is the deliverable, a 0-byte .log is NORMAL on success"
