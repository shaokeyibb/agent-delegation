# agent-delegation

*[English](README.md) · [简体中文](README.zh-CN.md)*

**A skill that teaches your coding agent to delegate long work to other agent CLIs — and to
prove, afterwards, what they actually did.**

Your agent already knows how to write code. What it does not know is how to hand three hours
of work to `codex`, `cursor-agent`, `omp`, `opencode` or `dsh`, walk away, and come back able
to tell the difference between *finished*, *finished but produced nothing*, *died on
credentials*, and *lying about a test it never ran*. This skill is that knowledge, packaged.

Install it and your agent gains a working method: isolate the work in a git worktree,
dispatch a detached CLI worker, watch a four-file sentinel, and refuse to believe any claim
it can check itself.

## Install

```bash
npx skills add shaokeyibb/agent-delegation
```

Useful flags: `-g` installs to your user directory instead of the current project,
`-a claude-code` (repeatable) targets specific agents, `-y` skips confirmation.

```bash
npx skills add shaokeyibb/agent-delegation -g -a claude-code -y
```

## Usage

There is nothing to run. Skills load themselves when they are relevant — just talk to your
agent about the work, and it will reach for this one:

> "This refactor will take hours. Farm it out to codex on a worktree and check on it later."

> "The opencode run says DONE but I don't see any output. What happened?"

> "The reviewer found three real bugs. Have it fix them instead of writing a new brief."

> "It claims it added four locks. Verify that before we merge."

Each of those lands in a different part of the skill: dispatching, diagnosing a run that
reported success while producing nothing, relaying a reviewer into its own fix, and forcing
a claimed test to be broken and shown going red.

### Configuration

Set the model before your agent dispatches anything — **the skill hard-codes none**, because
model ids change and a stale default fails late in a way that looks like a task problem
rather than a config one.

| variable | meaning |
|---|---|
| `AGENT_MODEL` | model id for every lane |
| `AGENT_MODEL_<AGENT>` | per-lane override, e.g. `AGENT_MODEL_CODEX`, `AGENT_MODEL_DEEPSEEK_HARNESS` |
| `AGENT_CLI_<AGENT>` | retarget the executable (a different name, or an absolute path) |
| `AGENT_EFFORT[_<AGENT>]` | reasoning level where the CLI has one (codex effort, omp config `thinking`, opencode `--variant`, grok config `reasoning_effort`) |
| `AGENT_RUNS` | where the sentinel lives (default `<repo>/.agent-runs/<agent>/`) |
| `AGENT_WATCH_INTERVAL` | poll seconds for the watcher (default 20) |

Hyphens in an agent name become underscores in its variables, and `deepseek-harness` takes
`<provider>/<model>` because `dsh` routes by provider. `grok` installs into `~/.grok/bin/`
rather than a PATH directory, so point `AGENT_CLI_GROK` at it.

The bundled scripts are plain bash and PowerShell — your agent runs them, but you can too,
with no agent host at all. They run on Windows, macOS, and Linux: the bash side holds to
bash 3.2 (still the system bash on macOS), and the PowerShell side needs no Windows-only
path or process handling.

## What your agent learns

**Nine CLIs, one interface.** `codex`, `cursor-agent`, `codebuddy`, `claude`, `omp`,
`opencode`, `dsh` (DeepSeek Harness), `grok` (Grok Build), and `agy` (Antigravity) differ in ways that fail *silently* if you
get them wrong — only `codex` takes the brief on stdin, `cursor`, `agy`, `omp`, and `grok` take its path over ACP (`omp`'s read-only lane is a print fallback), and the others return instantly with
exit code 0 if you pass a large brief as an argument, one hangs forever on an inherited
stdin, and one of them will happily let a "read-only" reviewer write to your tree. The skill normalises all
of it, and writes down which lane guarantees what.

| `--agent` | CLI | read-only lane | resume |
|---|---|---|---|
| `codex` | `codex` | its own sandbox — writes blocked at the OS | yes |
| `cursor` | `cursor-agent acp` | `mode=ask` — reads and searches, no writes | yes, `session/load` |
| `codebuddy` | `codebuddy` | approvals nobody can grant | yes |
| `claude` | `claude` | approvals nobody can grant | yes |
| `omp` | `omp acp` on the write lane; read-only is `omp -p --approval-mode always-ask` | print `always-ask` — write, bash, and eval refused | yes, `session/load`, for an ACP write session |
| `opencode` | `opencode` | mutating tools removed and denied (`bash` still runs) | yes |
| `deepseek-harness` | `dsh` | sandbox `read-only`, approvals fail closed | no |
| `grok` | Grok Build, `grok agent stdio` | `session/set_mode` `ask` — file write and shell write both refused | yes, `session/load` |
| `agy` | `agy acp` (ACP client) | no read-only lane — the server edits without asking, so `--read-only` exits 2 | yes, `session/load` |

**A sentinel it can read instead of trusting.** Every run writes `.before` (tree snapshot),
`.log`, `.out` (the deliverable), and `.exit` — written *last*, so its existence is the
completion signal. An empty `.out` is a failed run no matter what the exit code says.

**One rule everything else serves:**

> **The run that changed the code is never the run that approves it.**

Relaying a reviewer into fixing what it found is sound — its review was written and harvested
*before* it gained write access. Relaying again to bless its own fix is not.

**How to disbelieve a green test suite.** A lock that guards nothing passes exactly as loudly
as one that guards everything, so the skill makes the agent break the invariant and show it
going red — with `git diff` proof the mutation actually landed.

## Why it exists

Launching a background worker is easy. Everything after it is where the failures live, and
every guard in this skill is there because the thing it guards against actually happened:

- A worktree whose `.git` pointer went missing resolves **upward to the main repository** —
  an existence check passes, and the dispatch edits your trunk.
- An upstream auth failure writes a *complete* sentinel, so it reports `DONE`, not `DEAD`.
  The missing deliverable is the only signal.
- `git rebase` does not fire pre-commit hooks, so "the gate was green after the rebase" is an
  empty sentence — and because rebase preserves the author date, the timestamps look fine.
- A `reset --soft` onto a moving trunk can stage the *reverse* of someone else's commit, and
  nothing goes red.
- A green static gate and a red test suite coexist happily, if the consumer surface was taken
  by grepping imports.
- `omp` completes an edit without `session/request_permission`, and `mode=plan` writes a plan
  file and then the requested file, so the read-only lane is the print fallback
  `omp -p --approval-mode always-ask` (write, bash, and eval refused) — and opencode's own
  `plan` agent asks rather than denies, so `--auto` approves the edits it was supposed to stop.
- `opencode run` with an inherited stdin never returns, never writes `.exit`, and leaves a
  zero-byte log: a live process that a monitor cannot distinguish from a dead one.
- `dsh` reads its model and its permission preset from a settings file that **outranks** the
  command-line patch meant to override them, so a per-run model has to be written, not passed.

## What's inside

```
SKILL.md                the operational guide your agent reads
scripts/
  dispatch.sh/.ps1      launch a run (preflight + sentinel)
  relay.sh/.ps1         resume a finished run in its own session
  watch.sh/.ps1         one state line per run, across all agents
  watch-loop.sh/.ps1    emit only state changes, for a persistent monitor
  _common.ps1           cross-platform helpers for the PowerShell side
templates/
  brief.md              implementation brief
  review.md             read-only review brief
```

Both shells are first-class: every script ships as `.sh` and `.ps1` with identical behaviour.

## License

MIT © HikariLan <i@hikarilan.life> — see [LICENSE](LICENSE).
