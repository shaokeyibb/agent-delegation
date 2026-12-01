---
name: agent-delegation
description: Run any coding-agent CLI (codex, cursor, codebuddy, claude, omp, opencode, deepseek-harness, grok, agy) as a detached background worker on a git worktree — dispatch it, watch the sentinel it writes, relay a finished reviewer into its own fix, and prove what it claims. Use when handing a long task to an agent CLI, when a dispatched run needs watching or has gone quiet, when a review's findings should become the next run, or when a run reports a lock it never proved.
---

# Agent Delegation

A subagent shares your context budget and your turn; a detached CLI worker does neither.
It gets its own window, runs for hours after your turn ends, and costs you only the brief
you write and the result you read. That makes it the right shape for work measured in
hours — and the wrong shape for anything you'd rather just do.

This skill covers the **running** of such a worker, across nine CLIs behind one entry
point. Scripts come in both `.sh` and `.ps1`; they behave identically, and both run on
Windows, macOS, and Linux.

## The nine lanes

| agent | CLI | write lane | read-only lane | resume |
|---|---|---|---|---|
| `codex` | `codex exec` | `--dangerously-bypass-approvals-and-sandbox` | omit it — its own sandbox is read-only | `codex exec resume <sid>` |
| `cursor` | `cursor-agent acp`, driven by `scripts/acp_client.py` | `mode=agent` — edits are not asked | `mode=ask` | `session/load`, id in `<run>.session-id` |
| `codebuddy` | `codebuddy` | `-y --permission-mode bypassPermissions` | omit them | `--resume <sid>` |
| `claude` | `claude` | `--dangerously-skip-permissions` | omit it | `-r <sid>` |
| `omp` | write lane `omp acp`, driven by `scripts/acp_client.py`; read-only is the print fallback `omp -p --approval-mode always-ask` | `mode=default` — edits are not asked; shell commands are, and the client approves them | print `always-ask` — write, bash, and eval refused | `session/load` for an ACP write session, id in `<run>.session-id`. A print read-only run has no session id |
| `opencode` | `opencode run` | `--auto` | `--auto` **plus** a deny-only agent | `--session <sid>` |
| `deepseek-harness` | `dsh --profile headless` | preset `danger-full-access` | preset `read-only` | none — one task per process |
| `grok` | Grok Build, `grok agent stdio`, driven by `scripts/acp_client.py` | `grok agent --always-approve stdio`, `session/set_mode` `default` | `session/set_mode` `ask` | `session/load`, id in `<run>.session-id` |
| `agy` | `agy acp`, driven by `scripts/acp_client.py` | `--dangerously-skip-permissions` | refused — the server edits without asking, so `--read-only` exits 2 | `session/load`, id in `<run>.session-id` |

**No model id is hard-coded anywhere in this skill.** Pass `--model`, or set
`AGENT_MODEL_<AGENT>` / `AGENT_MODEL`. Ids change; a stale default fails late and looks
like a task problem rather than a config one. Hyphens in an agent name become underscores
in its variables (`AGENT_MODEL_DEEPSEEK_HARNESS`), `AGENT_CLI_<AGENT>` retargets the
executable, and `deepseek-harness` takes `<provider>/<model>` because dsh routes by
provider. `grok` is Grok Build (2.0.6). It installs into `~/.grok/bin/` rather than a PATH directory, so a
working install is routinely invisible to `command -v` — point `AGENT_CLI_GROK` at it.

**ACP lanes (`cursor`, `agy`, `omp`, `grok`).** All four are driven by `scripts/acp_client.py`. Per-CLI
startup args, the skip flag, the model switch and the read-only policy live in that
file's `LANES` table. The session id is written to `<run>.session-id` when the session
is created, and the relay calls `session/load`. stdout is the JSONL transcript (log
growth means *alive*). On an ACP turn, `.out` is the assistant text after the **last** tool call.
`omp`'s read-only policy does not speak ACP: `.out` is the last 400 lines of the print
transcript, and no session id is written.
`--effort` is ignored on `cursor` and `agy`: `agy` ids carry it (`…-low`, `…-high`) or are
orchestrators that take none, and `cursor` carries it inside the id
(`name[reasoning_effort=…]`). Pass an id `session/new` offers — `cursor` ids include
the brackets — and the client fails at dispatch when the offered list does not contain it.
When `--effort` is passed, `omp` writes it to config id `thinking`. `grok` writes it to
config id `reasoning_effort`, and when it is omitted the client sends `high`.

`cursor`'s read-only lane sets config `mode=ask` before the prompt. Measured: a request
to create a file was refused in the assistant text and the file did not appear; a
request to read a file ran read and search tools and the reply was the file's first
word. That is not the old `--plan` lane, which executed nothing. `mode=plan` was tried
and is not what this lane uses: a write request produced a plan tool and an empty
assistant message, which the sentinel reports as `MISSING`. A relay sets `mode=agent`
again, so it leaves ask mode. Measured end to end: the relayed turn answered `LEMON`,
a code word that existed only in the first brief, and the session id did not change.

`agy` has no read-only lane that holds. Measured on 1.5.20: with and without
`--dangerously-skip-permissions`, with `--sandbox`, and with the client cancelling every
request, an edit completed without a single `session/request_permission`, and the file
appeared. `mode=plan` kept the file out of the worktree and wrote an implementation plan
under the CLI's own data directory instead. `--read-only` therefore exits 2 before
starting the agent. Use `cursor` ask mode when the reviewer must be unable to edit.

`omp` (18.16.0) writes and resumes over ACP. `session/new` succeeds without
`authenticate`; the advertised method is `agent` ("Use existing local credentials").
There is no `models.availableModels`, and `session/set_model` is not a method, so the
client sets config id `model`. An id the server does not know is refused and the run
exits 2 before the prompt. The same happens for an unknown `thinking` level; `low` was
accepted. The write lane leaves `mode=default` and approves whatever is still asked.
Measured: an edit (`kind` `edit`) created a file containing `OK` with no
`session/request_permission`. A shell redirect (`kind` `execute`) did ask, offering
allow-once, allow-always, reject-once and reject-always. Approving allow-once created
the file; rejecting it left that file absent, and an edit in the same turn still landed.
`omp acp` has no skip flag, so a kind filter cannot make a read-only lane, and
`mode=plan` does not either. A prompt that allowed the reply `BLOCKED` created nothing,
but a prompt that required the plan workflow wrote `local/<slug>-plan.md` under the CLI's
session directory and then, after it reported write access restored, created the requested
file in the worktree. The read-only policy is the print fallback
`omp -p --approval-mode always-ask`, declared in `LANES`. Re-measured through
`dispatch.sh`: exit 0, the reply named the write tool, bash, and eval as blocked
("no interactive UI available") and ended `BLOCKED`, both target files were absent, and
no `<run>.session-id` was written. The same print command was previously measured to
allow reads and search. `session/load` and `session/resume` both continued a write
session and answered a code word that appeared only in the first turn; the lane calls
`session/load`. A print read-only run has no session id, so it cannot be relayed.
Measured end to end with `dispatch.sh` and `relay.sh` on the write lane: the write run
exited 0, `.out` was `WROTE`, and `DISPATCH_OK.txt` contained `OK` (`--effort low` left
`thinking` at `low`). The relay exited 0, `.out` was `QUINCE`, and the session id did
not change.

`grok` (2.0.6) speaks ACP on `grok agent stdio`. `session/new` succeeds. The model is
`session/set_model`. `--effort` is config id `reasoning_effort` (`low`, `medium`, `high`,
`xhigh`); omitted, the client sends `high`, the value current at session start, and
`low` was accepted. Modes are `session/set_mode` — `default` (Agent), `plan`, `ask` —
and are not a config option. Without `--always-approve`, a write tool and a shell
command both failed before any `session/request_permission` ("denied by prompt policy
(tool not pre-approved)") and the file did not appear. The write lane is therefore
`grok agent --always-approve stdio` with `session/set_mode` `default`. Official
`dispatch.sh` (`--effort low`): exit 0, `.out` was `WROTE`, `DISPATCH_OK.txt` contained
`OK`, the mode update was `default`, and `reasoning_effort` was `low`. `plan` was not
used for read-only: an insistent write prompt produced a `CreatePlan` tool, no
permission request, and no worktree file. `ask` read the worktree README and refused
both a file write and a shell write; neither file appeared, and there was no
`session/request_permission`. The same refusal held with `--always-approve` on the
process, so the read-only lane omits that flag and sets mode `ask`. Official read-only
`dispatch.sh`: exit 0, `.out` was the README's first word then `BLOCKED`, and both
target files were absent. A read-only shell command was not re-measured on this mode.
`session/load` continues the session. Official `relay.sh`: exit 0, `.out` was `FENNEL`
(a code word that appeared only in the first brief), the session id did not change, and
the mode was set back to `default`.

Four differences fail **silently** if you get them wrong:

**How the brief reaches the agent.** `codex` takes it on stdin, so multi-line quoting
never has to survive a shell. `agy`, `cursor`, `omp`, and `grok` speak ACP (Agent
Client Protocol, stdio JSON-RPC), and the brief's path goes in as the prompt of one
`session/prompt` turn. `omp`'s read-only lane is the declared print fallback and is
handed that same path as its prompt.
The others take argv — and passing a large brief as an argv element makes the CLI return
immediately with a few-byte log and **exit code 0**, which a monitor reports as `DONE`. So
they are handed the brief's **path** and read the file themselves. The dispatch scripts
already do this.

**An open stdin.** Measured: `opencode run` with an inherited stdin sits there **forever**
— no output, no `.exit`, a zero-byte log, indistinguishable from a dead run. The same
command with stdin on `/dev/null` exits in under two seconds. (`--auto` happens to mask it
too, which is how it hides: the write lane looks fine and the read-only lane hangs.) Every
lane is launched with stdin closed for that reason; do not "simplify" it away.

**What the read-only lane actually blocks.** It is not the same guarantee twice:

| agent | read-only lane blocks | still possible |
|---|---|---|
| `codex` | writes, at the OS sandbox | reading, running commands |
| `cursor` | writes — `mode=ask` refuses them in the reply | reading and searching |
| `codebuddy`, `claude` | anything needing an approval nobody can give | pre-approved reads |
| `omp` | print `always-ask`: the write tool, bash, and eval — re-measured, all three named as blocked, both target files absent | reading and search, on the earlier measurement of this same print command |
| `opencode` | the mutating **tools**, removed and denied | **`bash`** — a shell redirect still writes |
| `deepseek-harness` | writes, at the sandbox; approvals fail closed with no answerer | reading, running commands |
| `grok` | `session/set_mode` `ask`: a file write and a shell write were both refused, neither file appeared, and no `session/request_permission` was sent. The same held with `--always-approve` on the process | reading — the reply included the README's first word. A read-only shell command was not re-measured |
| `agy` | nothing this client can enforce — the server edits without asking, so `--read-only` exits 2 | — |

Two of those are worth stating plainly, because the obvious guess is wrong in both:
`omp`'s ACP `mode=plan` writes a plan file and then the requested file, so the read-only
lane is the print fallback above, not plan mode; and opencode's own `plan` agent sets
edits to *ask*, which `--auto` then approves — `--agent plan --auto` is a writing agent.
The dispatch script ships its own deny-only agent definition through
`OPENCODE_CONFIG_CONTENT`, which outranks any `opencode.json` sitting in the tree.

Because opencode's read-only lane stops at the tool boundary rather than the OS, treat its
`.before` diff as the real check — see Harvest — not as a formality.

**Permissions and models that live in a settings file, not in a flag.**
`dsh --profile headless` has no `--model` and no permission flag: both come from its
settings document, and the **saved selection there beats a `--patch` overlay** — measured,
by patching `agent-default-model` and watching the run go to the provider the settings
named anyway. So each dsh run gets its own settings file: the user's, minus the two blocks
the run owns, plus its own, with a one-row patch pointing the settings plugin at it. The
rest is copied because that is where custom provider routes are declared; regenerating it
from scratch would drop them.

`dsh` also splits its streams — stdout is exactly the final answer, stderr is reasoning
plus `dsh: <CODE>: <message>` — so its `.out` is the deliverable with no tail heuristic.
A run that produced no answer still prints one blank line, so the dispatch normalises a
whitespace-only `.out` back to empty; otherwise `result=MISSING` would silently become
`result=1`.

## Lanes that stay on print mode

Native ACP was checked for every lane. A lane moved onto `acp_client.py` only when a
fixed-word reply and a file write both succeeded.

| lane | ACP entry | why it stays on print mode |
|---|---|---|
| `codex` | none — `codex acp` reprints the top-level help; the command list has no `acp` | `codex exec` |
| `claude` | none — `claude acp` reprints the top-level help | `claude -p` |
| `codebuddy` | `codebuddy --acp` (2.188.0). Stdio is the default transport; the help says that without `--acp`, ACP does not use stdio | `session/new` succeeds. `session/set_model` selects a model that list offered, and config `mode=plan` is accepted (`current_mode_update` `plan`). `session/prompt` then failed with JSON-RPC -32003, HTTP 429 (quota), before any tool call, on two different models that list offered. The write, the write-block, and `session/load` were not run, so the lane stays on `codebuddy -p` |
| `opencode` | `opencode acp` | `session/load` succeeds. `session/prompt` returns provider authentication required, and `opencode run` says to reconnect the console login |
| `deepseek-harness` | `dsh --profile acp` | `session/new` and `session/resume` succeed; `session/load` is method-not-found. The prompt fails because no API key is stored for the profile's default provider. The model is `session/set_config_option` id `model`, value a JSON array of provider and model. A permission request offers allow-once and reject-once and carries no tool kind |

## Preflight

**Never dispatch into a path you have not made git resolve.** A worktree removal that
fails partway leaves the files but drops the `.git` pointer, and from then on git walks
*up* and resolves that directory to the **main repository**. An existence check passes.
A dispatch into it edits the trunk.

The dispatch scripts make git resolve the path and refuse to launch when
`rev-parse --show-toplevel` disagrees with the directory they were handed.

**That check cannot catch the main repo being passed in** — a repo resolves to itself, so
it prints `preflight ok` and dispatches straight into the trunk. It is guarded separately,
by comparing against the parent of `--git-common-dir`. Keep both; they catch different
things.

## The sentinel quartet

Every run writes four files named for it, so its state is answerable from disk rather than
from the agent's own account:

| file | written | what it answers |
|---|---|---|
| `.before` | at dispatch | the tree's `git status --porcelain --ignored` |
| `.log` | streaming | what happened, in full |
| `.out` | at the end | the deliverable — the run's final message |
| `.exit` | **last** | it finished, and with what code |

`.exit` is written after everything else precisely so its existence *is* the completion
signal. `scripts/watch.sh` reads the quartet across **all** run directories.

**An empty `.out` is a failed run, whatever the exit code says.** The transcript is not the
deliverable; a run that ended without producing one produced nothing.

**Watch for the run that died on credentials.** An upstream 401 ends the run with a
*complete* sentinel — `.exit` is written, `.out` is empty — so the monitor reports `DONE`,
not `DEAD`, and only `result=MISSING` distinguishes it. Split the two cases at a glance:

```
.out empty  +  log has 401/INVALID_API_KEY   =>  credentials/upstream. Re-dispatch.
.out empty  +  log has no 401                =>  it really produced nothing. Read the brief.
```

The watcher names the cause when it can read one, in the CLIs' own wording — `cause=AUTH`
for an invalid key, `cause=LIMIT` for a 429 or an exhausted quota:

```
DONE deepseek-harness/probe exit=1 result=MISSING cause=AUTH
DONE opencode/probe        exit=1 result=167     cause=AUTH
```

**The second line is the one to be careful with.** On every lane whose `.out` is the tail
of the transcript, a run that failed upstream still leaves a non-empty `.out` — the error
text, sitting exactly where a deliverable goes. `result=167` is not a result. That is why
the watcher scans the log on **any** nonzero exit, not only on an empty `.out`, and why a
nonzero exit is never worth skimming past.

**Do not conclude "transient" from the other runs still going.** Sessions already
established do not re-authenticate — the token is in the session, and only *new*
connections refresh. So "the others are fine" is not evidence about credentials at all.
Judge from **newly dispatched** runs; two new ones failing means the config changed.

**Not every CLI streams.** Some print only at the end, so `.log` stays at zero bytes for
the whole run and log growth cannot tell you whether it is alive. Fall back to process CPU
time and the tree's own state (HEAD, dirty count, branch pointer).

**On `grok` the transcript is the JSONL log.** It is an ACP lane: stdout is
`session/update` lines, so log growth means the run is alive, and `.out` is the
assistant text after the last tool call. The older print lane split stdout and stderr
and left a healthy `.log` at 0 bytes; that shape is not this lane. The official write,
read-only, and relay runs each left a non-empty log and `stopReason` `end_turn`.
`cause=AUTH` / `cause=LIMIT` are still not measured wordings for this CLI: the
watcher's patterns are the other CLIs' phrasings. Treat a missing cause line as
"unknown", and read `.log` yourself.

**Measure logs with a stat call, not a directory listing.** Some shells' listing commands
report a cached directory entry — `0` bytes — for a file being actively written, which
reads exactly like a dead run.

**Requirements:** the chosen CLI on `PATH` (or `AGENT_CLI_<AGENT>` pointing at it), a git
repository, and bash 3.2+ or PowerShell 7. `AGENT_RUNS` relocates the sentinel directory
(default `<repo>/.agent-runs/<agent>/`); `AGENT_EFFORT` / `AGENT_EFFORT_<AGENT>` set the
reasoning level where the CLI has one — codex's `model_reasoning_effort`, omp's
config `thinking` when `--effort` is passed (and `--thinking` on the print read-only
fallback), opencode's `--variant`, grok's config `reasoning_effort` (`high` when
omitted). `dsh` has no such flag and ignores it.

**Platform.** Both script sets run everywhere: the bash scripts hold to bash 3.2, because
that is still the system bash on macOS — the earlier `declare -A` in the watcher loop was
a bash 4 feature that died on its first line there. The PowerShell scripts do no
`\`-shaped path arithmetic (git speaks forward slashes on every platform), take the temp
directory from the runtime rather than `%TEMP%`, and fall back to `powershell` where
`pwsh` is absent. The bash watcher loop calls `bash scripts/watch.sh` rather than executing
it directly, so a checkout that lost the execute bit still works — that one was live: the
scripts were committed mode 644, which made the direct call "permission denied", and the
loop reported nothing at all while looking perfectly healthy. The bit is set now; the
indirection stays, because the next checkout is not obliged to keep it.

## Wiring it into an agent host

**Arm one persistent watcher for all runs, before the first dispatch** — for example, in
Claude Code:

```
Monitor({command: "bash <skill>/scripts/watch-loop.sh", persistent: true,
         timeout_ms: 3600000, description: "agent runs finishing or dying"})
```

On Windows, or any host without bash: `pwsh -NoProfile -File <skill>/scripts/watch-loop.ps1`.

One watcher covers every run, including ones dispatched later. Per-run watchers multiply
notifications for nothing and risk a flood cut-off.

**Never block on a run.** Not a foreground wait, not a sleep loop. Runs last hours; the
watcher is what tells you, and your turn ends long before they do.

**The notification is a pointer, not the content.** `DONE codex/name exit=0 result=12268`
says a deliverable exists — it does not say what it concluded. Read `.out` before deciding.

**Refill the slot the moment one frees.** The costly failure is not running too many at
once — it is several finishing together, you harvesting them all, and nothing new going
out while you write up results. Dispatch the next brief *before* writing the summary.

Parallelism ceilings are per-account and differ per lane. Find each one: raise the count
until runs start failing on rate limits, then stay one below. Heavy-IO work (rebases,
repeated test collection, full static runs) belongs on the slowest-contended disk you have.

## The loop

Each completion runs the same cycle:

1. **Read `.out`.** Missing or empty → treat as failed, whatever the exit code says.
2. **Harvest** (below) — diff the tree against `.before`, verify the claims.
3. **Route** by what you find:
   - clean → dispatch a **fresh** run to review it (`templates/review.md`)
   - review found real defects → **relay** that reviewer into fixing them
   - review passed → merge, and dispatch the next piece of work
4. **Refill** the slot in the same turn.

The invariant that holds the loop together: **the run that changed the code is never the
run that approves it.** Everything else here is machinery serving that one rule.

## Harvest

**Diff `.before` against the tree's `git status --porcelain --ignored` now.** Plain
`--porcelain` hides ignored paths — a run that wrote a large dependency tree shows a clean
status, and the snapshot proves nothing. Read the two lists against a stated allowance:
tool caches are expected; installed dependencies, writes outside the tree, and any
tracked-file change the brief did not authorise are violations.

State that allowance **in the brief**, as two explicit lists. "Modify nothing" and "run the
test suite" contradict each other, and a run given both will either skip the tests or
declare its own work invalid over a cache directory.

**Check the staged set against what the change should touch.** If the run rebased or reset
onto a moving trunk, the index can quietly contain the *reverse* of someone else's commit —
and nothing goes red. Measured twice: a run's staged set silently reverted a commit that
had landed an hour earlier, restoring a deleted assertion and rolling back a hash table.
Reading `git diff --cached --name-status` line by line is the check, and it is the only
thing that caught it.

**A conflict inside a test file is the highest-risk resolution there is.** When both sides
appended tests, picking a side deletes a whole block of them and **produces no red light**.
Require a union, and verify by comparing the set of test function names on both sides.

**A green static gate does not mean nothing is red.** Measured: a full static tier reported
45/45 with zero failures, and on the very same tree a consumer test failed immediately —
the trunk had introduced a map that exhaustively enumerates an enum, and the branch's new
enum member was not registered. No step in a "rebase → edit → re-measure → verify staged
set → commit" checklist touches that. What finds it is asking **"who reads the shape this
module writes out?"** and running those tests — not grepping for imports of the module,
which measured about half the surface.

**Replaying a commit is not the same as making one.** `git rebase` does not fire
pre-commit hooks, so "the gate was green after the rebase" is an empty sentence. Read the
**commit** date, not the author date — rebase preserves the author date, so stale-looking
timestamps mean nothing. Adjacent commits landing seconds apart, when the gate takes
minutes, is the signal that no gate ran. The only reliable check is running it yourself.

## Relay

When a read-only reviewer finishes and its findings *are* the follow-up work, resume that
same session rather than briefing a fresh one — it already holds the whole branch in
context. `scripts/relay.sh` (or `.ps1`) finds the previous session and continues it.

Where that session lives differs, and only one of these shapes is a log scrape:

- **`codex`, `codebuddy`, `claude`** — the id is in the previous `.log`.
- **`agy`** — the ACP client writes the session id to `<run>.session-id` the moment
  `session/new` returns, and the relay calls `session/load` on it. Nothing is scraped.
  Measured end to end: the relayed turn named a file created only in the first run.
- **`grok`** — same file as `agy`. `session/load` continues the ACP session, and the
  write lane sets `session/set_mode` back to `default`. Measured end to end: the relayed
  turn answered `FENNEL`, a code word that existed only in the first brief, and the
  session id did not change.
- **`omp`** — same file as `agy`, for an ACP write session. `session/load` continues it.
  `session/resume` also answered a code word that existed only in the first turn; the lane
  uses `session/load`. Measured end to end: the relayed turn answered `QUINCE`, and the
  session id did not change. A print read-only run writes no session id, so it cannot be
  relayed.
- **`opencode`** — its own session index answers, listed **from the worktree** (opencode
  scopes that index by the invoking directory's project, so asking from anywhere else can
  miss the run entirely) and filtered to sessions created no earlier than the previous
  run's dispatch.

- **`cursor`** — same file as `agy`. `session/load` continues the ACP session. Measured
  end to end: the relayed turn answered a code word stated only in the first brief, and
  the session id was unchanged. A brief edited on disk after dispatch is **not** seen by
  a running agent, which read it once at start.

`deepseek-harness` has no resume lane and says so rather than degrading — dsh's headless
profile is one task per process by construction. Dispatch fresh and restate the context.

**The one invariant: whoever changed the code is never the one who signs off on it.**
Relaying a reviewer into a fix is sound — its review was written and harvested before it
gained write access, so the fix cannot have coloured a conclusion that already exists on
disk. Relaying *again* to bless that fix is not.

A relay that cannot find the session id must fail loudly. Starting a fresh session instead
looks identical from the outside while carrying none of the context that justified relaying.

## Prove it broke

**Green is the default state.** A test suite that passes proves nothing about a lock that
was just written — an assertion that checks nothing passes exactly as loudly as one that
guards the invariant.

So require, in the brief and again when reading the result: **break the thing the lock
guards, and show it going red.** Paste the failure text, not a claim that it failed.

**Ask the question at the level of the invariant, not the edit count.** "How many places
would I have to change to silence this lock?" is a proxy, and it was measured wrong in both
directions: every string assertion answers "two", and every equality lock is built from two
copies by construction. The durable form is:

> **What invariant does this lock claim to guard? Break that invariant — does anything go red?**

Two operational faces of the same question, and a lock should survive both:
- change **only production** — can that silence it? (if yes, it never covered the case)
- degrade the assertion to **trivially true** — does anything else still go red? (if yes,
  something other than that assertion is load-bearing)

Two sharper forms, for when a run reports N locks:

- **Independence.** Breaking guard *i* must turn guard *i* red **and leave the other N−1
  green**. `1 failed, N-1 passed` is the shape that proves the guards can tell the cases
  apart; N reds from one break means one guard wearing N names.
- **Reachability.** Ask for the assertion sites as `file:line` **before** asking about
  mutations. A run that mutated N times and went red N times will otherwise report "N
  locks" when it has two. Red count is not lock count; **site** count is.

**"It cannot be mutated" is a claim to distrust.** Measured: a run reported a negative
assertion as impossible to mutate. The real cause was a badly chosen mutation point — the
naive edit crashed in unrelated setup before the assertion ran, and a leaked subprocess
kept the test framework from printing the traceback. Two masking layers stacked. A
different mutation point flipped it cleanly. Conclusions that cancel work need the
strongest evidence, not the weakest.

**Require proof the mutation landed.** A replacement that missed its anchor produces a
green run indistinguishable from a lock that guards nothing — so demand `git diff` output
after each mutation, before the test run.

**And require a restore point.** `git checkout -- <file>` restores from the **index**, so
on a tree with uncommitted work it wipes the run's own fix along with the mutation. Stage
first.

## Writing the brief

Start from `templates/brief.md` (implementation) or `templates/review.md` (read-only
review). Both encode the demands above; fill in the task-specific parts.

Four things belong in every brief and are easy to leave out:

**Falsify first.** Open with a probe that reproduces the defect on the current trunk, and
an instruction to stop and report if it is already fixed. Work dispatched against a defect
that no longer exists comes back as a plausible change to something else.

**Name the tool by its exact invocation, not by its name.** Pointing at a checker by name
invites the wrong invocation, and the wrong invocation can *fabricate* failures rather than
miss them: one type checker invoked directly reported hundreds of errors on a clean tree —
all in unrelated files — while the project's own wrapper reported zero. Three separate runs
stalled on that phantom before anyone ran the real command. Paste the exact line the gate
config uses.

**Check the brief against itself before sending.** Measured four times in one day: a title
that presupposed the answer to a question the body asked the run to decide; an environment
block pinned to a different tree than the one the experiment names; a requirement and a
prohibition that cannot both be satisfied. Three mechanical passes catch all of them —
title vs. body, environment block vs. task, every requirement against every prohibition.
And keep the title free of conclusions: name the subject, not the verdict.

**Invite the rebuttal — then verify it.** End with "tell me where this brief is wrong —
argue it and show evidence." Briefs carry the author's causal guesses, and those fail far
more often than the numbers in them do. But that section is a **claim, not a finding**.
Split it on arrival: anything checkable by one command, **check yourself**; the rest is an
unverified assertion and should be labelled one. Measured repeatedly: a run's correction
("that field does not exist in the artifacts", "those values appear nowhere in history")
was itself wrong, was believed, and was written into the record. In each case the
*recommendation* was right, which is exactly why nobody re-examined the reason.
