<#
.SYNOPSIS
  Dispatch a coding-agent CLI as a detached background worker on a git worktree.

.DESCRIPTION
  One entry point for codex / cursor / codebuddy / claude / omp / opencode /
  deepseek-harness / grok. Each writes the same sentinel quartet, so a run's state is
  answerable from disk rather than from the agent's account:
    <runs>/<name>.before  tree snapshot at dispatch (--ignored, so vendored writes show)
    <runs>/<name>.log     streaming transcript
    <runs>/<name>.out     the deliverable (final message)
    <runs>/<name>.exit    written LAST -- its existence IS the completion signal

  The model is REQUIRED: pass -Model, or set AGENT_MODEL (or AGENT_MODEL_<AGENT>).
  This skill deliberately hard-codes no model id -- ids change, and a stale default
  fails late in a way that looks like a task problem rather than a config one.
  For deepseek-harness the model is `<provider>/<model>` (dsh routes by provider).
  grok additionally writes <runs>/<name>.session-id: its session UUID is MINTED at
  dispatch rather than scraped afterwards, which is also the only thing that can work
  there -- a grok run that succeeds leaves an empty .log.

  Runs on PowerShell 7 across Windows, macOS, and Linux: no `\`-shaped path
  arithmetic, no Windows-only process flags, and the temp directory comes from
  the runtime rather than from %TEMP%.

.EXAMPLE
  ./dispatch.ps1 -Agent codex -Name fixfoo -Worktree /wt/foo -Brief ./brief.md -Model <id>
  ./dispatch.ps1 -Agent opencode -Name probe -Worktree C:\wt\bar -Brief .\b.md -ReadOnly
#>
param(
    [Parameter(Mandatory=$true)][ValidateSet('codex','cursor','codebuddy','claude','omp','opencode','deepseek-harness','grok','agy')][string]$Agent,
    [Parameter(Mandatory=$true)][string]$Name,
    [Parameter(Mandatory=$true)][string]$Worktree,
    [Parameter(Mandatory=$true)][string]$Brief,
    [string]$Model,
    [string]$Effort,
    [switch]$ReadOnly
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/_common.ps1"

$key = Get-AgentKey $Agent
$exeFor = @{
    codex = 'codex'; cursor = 'cursor-agent'; codebuddy = 'codebuddy'; claude = 'claude'
    omp = 'omp'; opencode = 'opencode'; 'deepseek-harness' = 'dsh'; grok = 'grok'; agy = 'agy'
}
$exe = $exeFor[$Agent]
# AGENT_CLI_<AGENT> retargets the executable (a different name, or an absolute path).
$cliOverride = [Environment]::GetEnvironmentVariable("AGENT_CLI_$key")
if ($cliOverride) { $exe = $cliOverride }
if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) {
    # grok installs into its own home rather than a PATH directory, so a working install
    # is routinely invisible to Get-Command -- name the usual location instead of implying
    # it is missing.
    $hint = if ($Agent -eq 'deepseek-harness') { "  install it with: npm i -g @deepseek-ai/dsh   (or set AGENT_CLI_DEEPSEEK_HARNESS=<path>)" }
            elseif ($Agent -eq 'grok') { "  grok installs to ~/.grok/bin/grok -- set AGENT_CLI_GROK=<that path>, or put the directory on PATH" }
            else { '' }
    throw "$Agent CLI not on PATH: $exe`n$hint"
}

if (-not $Model) {
    $per = [Environment]::GetEnvironmentVariable("AGENT_MODEL_$key")
    if ($per) { $Model = $per } elseif ($env:AGENT_MODEL) { $Model = $env:AGENT_MODEL }
}
if (-not $Model) { throw "no model: pass -Model, or set AGENT_MODEL_$key / AGENT_MODEL" }
if (-not $Effort) {
    $perE = [Environment]::GetEnvironmentVariable("AGENT_EFFORT_$key")
    if ($perE) { $Effort = $perE } elseif ($env:AGENT_EFFORT) { $Effort = $env:AGENT_EFFORT }
}

# ---- preflight ---------------------------------------------------------------
# A half-removed worktree keeps its files but loses its .git pointer, so git walks UP and
# resolves it to the MAIN repository. Test-Path cannot see this; only git's resolution can.
if (-not (Test-Path $Worktree)) { throw "worktree does not exist: $Worktree" }
$wt  = Get-NormalizedPath (Resolve-Path $Worktree).Path
$top = Get-NormalizedPath ([string](& git -C $wt rev-parse --show-toplevel 2>&1)).Trim()
if (-not (Test-SamePath $top $wt)) {
    throw "preflight FAILED: '$wt' resolves to '$top' -- refusing (likely a half-removed worktree)"
}
# The check above cannot catch the main repo being passed in: a repo resolves to itself.
$common = Get-NormalizedPath ([string](& git -C $wt rev-parse --path-format=absolute --git-common-dir)).Trim()
$main = Split-Path $common -Parent
if (Test-SamePath $wt $main) {
    throw "preflight FAILED: target is the MAIN repository -- refusing. Workers go in worktrees, read-only included."
}
if (-not (Test-Path $Brief)) { throw "brief not found: $Brief" }
$briefPath = (Resolve-Path $Brief).Path

# ---- sentinel ----------------------------------------------------------------
$runs = if ($env:AGENT_RUNS) { $env:AGENT_RUNS } else { Join-Path (Join-Path $main '.agent-runs') $Agent }
New-Item -ItemType Directory -Force -Path $runs | Out-Null
$log = Join-Path $runs "$Name.log"
$out = Join-Path $runs "$Name.out"
$before = Join-Path $runs "$Name.before"
$exitf = Join-Path $runs "$Name.exit"
# grok only: the relay reads its session address from here instead of scraping a log.
$sidFile = Join-Path $runs "$Name.session-id"
foreach ($f in @($log, $out, $before, $exitf)) { if ([IO.File]::Exists($f)) { [IO.File]::Delete($f) } }
# --ignored is required: plain --porcelain hides ignored paths, so a run that wrote a
# large dependency tree shows a clean status and the snapshot proves nothing.
& git -C $wt status --porcelain --ignored | Set-Content $before -Encoding UTF8

$tmp = Get-TempDir

# How the brief reaches the agent differs, and getting it wrong fails SILENTLY:
#   codex  -- stdin, so multi-line quoting never has to survive a shell.
#   others -- measured: passing a large brief as an argv element makes the CLI return
#             immediately with a few-byte log and exit code 0, which a monitor reports
#             as DONE. So they get the PATH only and read the file themselves.
$pointer = "Read the file $briefPath -- it is your complete brief for this run. Follow every requirement in it. When done, answer in the form its delivery section asks for; your final message IS the deliverable."
$pointerFile = Join-Path $tmp "agent-prompt-$Name.txt"
Write-Utf8File $pointerFile $pointer

# ---- deepseek-harness: per-run settings document ------------------------------
# dsh takes no --model and no permission flag: both live in the settings document, and
# the SAVED SELECTION THERE BEATS a --patch overlay (measured). So the run gets its own
# settings file -- the user's, minus the two blocks we own, plus ours -- and a one-row
# patch pointing the settings plugin at it. Copying the rest matters: `llm-pi-ai.providers`
# is where custom provider routes are declared.
$runPatch = $null
if ($Agent -eq 'deepseek-harness') {
    if ($Model -notmatch '/') {
        throw "deepseek-harness needs -Model <provider>/<model> (e.g. deepseek-official/deepseek-v4-flash); got '$Model'"
    }
    $dshProvider = $Model.Substring(0, $Model.IndexOf('/'))
    $dshModel    = $Model.Substring($Model.IndexOf('/') + 1)
    $preset = if ($ReadOnly) { 'read-only' } else { 'danger-full-access' }
    $runSettings = Join-Path $runs "$Name.settings.yaml"
    $runPatch    = Join-Path $runs "$Name.patch.yml"
    $dshHome = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $HOME '.dsh' }
    $srcSettings = Join-Path $dshHome 'settings.yaml'
    $kept = New-Object System.Collections.Generic.List[string]
    if (Test-Path $srcSettings) {
        $skip = $false
        foreach ($line in [IO.File]::ReadAllLines($srcSettings)) {
            if ($line -match '^[^\s#]') { $skip = ($line -match '^(agent-default-model|permission):') }
            if (-not $skip) { $kept.Add($line) }
        }
    }
    $kept.Add("agent-default-model:")
    $kept.Add("  provider: $dshProvider")
    $kept.Add("  model: $dshModel")
    $kept.Add("permission:")
    $kept.Add("  defaultPreset: $preset")
    Write-Utf8File $runSettings (($kept -join "`n") + "`n")
    Write-Utf8File $runPatch "- id: settings`n  config:`n    path: $runSettings`n    watch: false`n"
}

# ---- grok: mint the session id at dispatch ------------------------------------
# Every other lane learns its session id afterwards by scraping the transcript. grok takes
# one up front (-s <UUID>, for a NEW conversation only), so it is minted here and written
# beside the sentinel: the relay then reads an exact address from a file and cannot
# mis-read a pattern or degrade into a fresh session. It is also the only workable option
# here -- a grok run that SUCCEEDS leaves an empty .log, so there is nothing to scrape.
$grokSid = $null
if ($Agent -eq 'grok') { $grokSid = [guid]::NewGuid().ToString() }

# ---- opencode: per-run read-only agent ----------------------------------------
# opencode's own `plan` agent sets edits to ASK, and --auto approves anything not
# explicitly DENIED -- so `--agent plan --auto` is a writing agent. The read-only lane
# ships its own agent definition with the mutating tools removed AND denied, through
# OPENCODE_CONFIG_CONTENT, which outranks a project opencode.json in the tree.
$ocReadonlyAgent = 'agent-delegation-readonly'
$ocReadonlyConfig = '{"agent":{"' + $ocReadonlyAgent + '":{"description":"read-only reviewer dispatched by agent-delegation","mode":"primary","tools":{"write":false,"edit":false,"patch":false},"permission":{"write":"deny","edit":"deny","patch":"deny"}}}}'

$lines = @("Set-Location '$wt'")
switch ($Agent) {
    'codex' {
        $eff = if ($Effort) { $Effort } else { 'medium' }
        $perm = if ($ReadOnly) { '' } else { "'--dangerously-bypass-approvals-and-sandbox'," }
        $lines += "`$p = Get-Content -Raw '$briefPath'"
        $lines += "`$a = @('exec','-m','$Model','-c','model_reasoning_effort=`"$eff`"',$perm'-o','$out','-')"
        $lines += "`$p | & '$exe' @a *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'cursor' {
        # Workspace Trust is required even for the read-only plan lane; --trust grants no exec.
        $mode = if ($ReadOnly) { "@('--plan','--trust')" } else { "@('--force')" }
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('-p','--output-format','text','--model','$Model') + $mode"
        $lines += "`$null | & '$exe' @a `$prompt *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'codebuddy' {
        # -y alone is not enough: its own help says HIGH/CRITICAL still prompt, and under -p
        # there is nobody to answer, so those operations are silently denied and the run looks
        # read-only. bypassPermissions is the CLI's own full-pass mode.
        $perm = if ($ReadOnly) { "" } else { "`$a += @('-y','--permission-mode','bypassPermissions'); " }
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('-p','--output-format','text','--model','$Model')"
        $lines += "$perm`$null | & '$exe' @a `$prompt *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'claude' {
        $perm = if ($ReadOnly) { "" } else { "`$a += '--dangerously-skip-permissions'; " }
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('-p','--model','$Model')"
        $lines += "$perm`$null | & '$exe' @a `$prompt *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'omp' {
        # Measured: `omp -p` WRITES FILES with no permission flag at all, so omitting one
        # does not make a read-only lane. always-ask is what does: with no interactive UI
        # every mutating tool comes back "requires approval but no interactive UI available"
        # while the read tools keep working, and the run still exits 0.
        $mode = if ($ReadOnly) { 'always-ask' } else { 'yolo' }
        $sessionDir = Join-Path $runs "$Name.session"
        $think = if ($Effort) { "`$a += @('--thinking','$Effort'); " } else { '' }
        $lines += "New-Item -ItemType Directory -Force -Path '$sessionDir' | Out-Null"
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('-p','--model','$Model','--approval-mode','$mode','--session-dir','$sessionDir')"
        $lines += "$think`$null | & '$exe' @a `$prompt *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'opencode' {
        # Two flags, two different reasons, and only one of them is about the hang:
        # --auto because a detached worker has nobody to approve anything, and the closed
        # stdin (the runner is started with one, and each lane pipes $null) because an OPEN
        # stdin is what makes `opencode run` sit there forever -- measured: no output, no
        # .exit, a zero-byte log, while the same command with stdin closed exits in under
        # two seconds.
        $variant = if ($Effort) { "`$a += @('--variant','$Effort'); " } else { '' }
        if ($ReadOnly) {
            $lines += "`$env:OPENCODE_CONFIG_CONTENT = '$ocReadonlyConfig'"
            $lane = "@('--agent','$ocReadonlyAgent','--auto')"
        } else {
            $lane = "@('--auto')"
        }
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('run','--model','$Model') + $lane"
        $lines += "$variant`$null | & '$exe' @a `$prompt *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'grok' {
        # --prompt-file reads the brief off disk, so the argv-size trap that ends a run
        # instantly with a few-byte log and exit 0 does not apply here.
        #
        # Read-only lane = --permission-mode plan, the strongest of the eight. Measured:
        # the write tool is refused, the model then TRIES THE SHELL to create the file
        # anyway, and that is refused too -- the file did not appear. Read-only commands
        # still run (`git log -1 --format=%s` returned the real subject), so a reviewer can
        # still inspect and query. Contrast opencode, whose read-only lane stops at the
        # tool boundary and leaves bash able to write through a redirect.
        #
        # Streams split like dsh's: stdout is exactly the final answer, stderr carries
        # errors only. So .out is the deliverable with no tail heuristic -- and a 0-byte
        # .log is the NORMAL shape of a healthy run, so log growth cannot judge liveness.
        $perm = if ($ReadOnly) { 'plan' } else { 'bypassPermissions' }
        # high, not medium: this lane is reserved for work that earns an expensive model.
        # Valid levels are xhigh, high, medium, low, and the CLI rejects anything else
        # (exit 1) instead of silently falling back, so a typo fails at dispatch.
        $eff = if ($Effort) { $Effort } else { 'high' }
        $lines += "[IO.File]::WriteAllText('$sidFile','$grokSid')"
        $lines += "`$a = @('-m','$Model','--reasoning-effort','$eff','--permission-mode','$perm','-s','$grokSid','--prompt-file','$briefPath','--output-format','plain')"
        $lines += "`$null | & '$exe' @a > '$out' 2> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'agy' {
        # ACP, not print mode -- see dispatch.sh for the full reasoning. acp_client.py drives
        # one turn of `agy acp`, writes the session id, the JSONL transcript (stdout) and .out.
        if (-not (Get-Command python3 -ErrorAction SilentlyContinue) -and -not (Get-Command python -ErrorAction SilentlyContinue)) { throw "agy lane needs python on PATH (it runs scripts/acp_client.py)" }
        $py = if (Get-Command python3 -ErrorAction SilentlyContinue) { 'python3' } else { 'python' }
        $agentCmd = if ($ReadOnly) { "$exe acp" } else { "$exe acp --dangerously-skip-permissions" }
        $ro = if ($ReadOnly) { ",'--read-only'" } else { '' }
        $lines += "`$a = @('$PSScriptRoot/acp_client.py','--agent-cmd','$agentCmd','--cwd','$wt','--brief','$briefPath','--model','$Model','--out','$out','--session-id-file','$sidFile'$ro)"
        $lines += "`$null | & '$py' @a *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'deepseek-harness' {
        # stdout is exactly the final answer and stderr is reasoning + `dsh: CODE: message`,
        # so the streams are split: .out is the deliverable with no tail heuristic, and an
        # empty .out means the run produced nothing -- which is what the monitor reads.
        $pm = if ($ReadOnly) { 'read-only' } else { 'danger-full-access' }
        $lines += "`$env:DSH_PERMISSION_MODE = '$pm'"
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('--patch','$runPatch','--profile','headless')"
        $lines += "`$null | & '$exe' @a `$prompt > '$out' 2> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
}
# codex writes .out itself via -o and dsh writes it as stdout; the others get it from the
# tail of the transcript.
if ($Agent -in @('deepseek-harness','grok','agy')) {
    # A dsh run with no assistant message still prints one empty line, and a one-byte .out
    # is not "missing" to anything reading it. Normalise it back to empty so the monitor's
    # MISSING signal keeps meaning what it says. grok shares the split-stream shape, so it
    # gets the same guard: a lone newline must not pass for a deliverable.
    $lines += "if ((Test-Path '$out') -and -not ([IO.File]::ReadAllText('$out').Trim())) { [IO.File]::WriteAllText('$out','') }"
} elseif ($Agent -ne 'codex') {
    $lines += "if (Test-Path '$log') { Get-Content '$log' -Tail 400 | Set-Content '$out' -Encoding UTF8 }"
}
# .exit is written LAST on purpose: its existence is the completion signal.
$lines += "`"`$code`" | Set-Content '$exitf' -Encoding UTF8"

$runner = Join-Path $tmp "agent-runner-$Agent-$Name.ps1"
Write-Utf8File $runner ($lines -join "`n")
$proc = Start-DetachedRunner $runner

Write-Output "preflight ok: $wt"
Write-Output "$Name PID=$($proc.Id) agent=$Agent worktree=$(Split-Path $wt -Leaf) model=$Model mode=$(if($ReadOnly){'readonly'}else{'write'})"
Write-Output "sentinel: $runs/$Name.{log,out,before,exit}"
# Printed so the relay address is visible without opening a file, and as the reminder that
# on this lane a 0-byte .log is the healthy shape -- not a dead run.
if ($Agent -eq 'grok') { Write-Output "grok: session=$grokSid (in $Name.session-id) | .out is the deliverable, a 0-byte .log is NORMAL on success" }
