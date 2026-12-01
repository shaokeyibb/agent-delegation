<#
.SYNOPSIS
  Resume a finished run in its own session, with a new brief.

.DESCRIPTION
  When a read-only reviewer finishes and its findings ARE the follow-up work, resume that
  same session rather than briefing a fresh one: it already holds the whole branch in
  context. The invariant this preserves -- whoever changed the code is never the one who
  signs off on it -- still holds, because the review was written and harvested BEFORE the
  run gained write access. Relaying AGAIN to bless that fix is not sound; dispatch fresh.

  A relay that cannot find the session MUST fail loudly. Starting a fresh session instead
  looks identical from the outside while carrying none of the context that justified
  relaying at all.

  One CLI has no resume lane and says so rather than degrading: `dsh --profile headless`,
  which is one task per process by construction.

  `cursor`, `agy`, `omp`, and `grok` resume over ACP. Dispatch wrote the session id to
  <run>.session-id and the client calls session/load; the relay does not search a chat directory.
#>
param(
    [Parameter(Mandatory=$true)][ValidateSet('codex','codebuddy','claude','omp','opencode','cursor','deepseek-harness','grok','agy')][string]$Agent,
    [Parameter(Mandatory=$true)][string]$From,
    [Parameter(Mandatory=$true)][string]$Name,
    [Parameter(Mandatory=$true)][string]$Worktree,
    [Parameter(Mandatory=$true)][string]$Brief,
    [string]$Model,
    [string]$Effort
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/_common.ps1"

if ($Agent -eq 'deepseek-harness') { throw "deepseek-harness headless is one task per process and cannot resume: dispatch a fresh run and restate the context" }

$key = Get-AgentKey $Agent
$exeFor = @{ codex = 'codex'; cursor = 'cursor-agent'; codebuddy = 'codebuddy'; claude = 'claude'; omp = 'omp'; opencode = 'opencode'; grok = 'grok'; agy = 'agy' }
$exe = $exeFor[$Agent]
$cliOverride = [Environment]::GetEnvironmentVariable("AGENT_CLI_$key")
if ($cliOverride) { $exe = $cliOverride }
if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) { throw "$Agent CLI not on PATH: $exe" }

if (-not $Model) {
    $per = [Environment]::GetEnvironmentVariable("AGENT_MODEL_$key")
    if ($per) { $Model = $per } elseif ($env:AGENT_MODEL) { $Model = $env:AGENT_MODEL }
}
if (-not $Model) { throw "no model: pass -Model, or set AGENT_MODEL_$key / AGENT_MODEL" }
if (-not $Effort) {
    $perE = [Environment]::GetEnvironmentVariable("AGENT_EFFORT_$key")
    if ($perE) { $Effort = $perE } elseif ($env:AGENT_EFFORT) { $Effort = $env:AGENT_EFFORT }
}

if (-not (Test-Path $Worktree)) { throw "worktree does not exist: $Worktree" }
$wt  = Get-NormalizedPath (Resolve-Path $Worktree).Path
$top = Get-NormalizedPath ([string](& git -C $wt rev-parse --show-toplevel 2>&1)).Trim()
if (-not (Test-SamePath $top $wt)) { throw "preflight FAILED: '$wt' resolves to '$top' -- refusing" }
$common = Get-NormalizedPath ([string](& git -C $wt rev-parse --path-format=absolute --git-common-dir)).Trim()
$main = Split-Path $common -Parent
if (Test-SamePath $wt $main) { throw "preflight FAILED: target is the MAIN repository -- refusing" }
if (-not (Test-Path $Brief)) { throw "brief not found: $Brief" }
$briefPath = (Resolve-Path $Brief).Path

$runs = if ($env:AGENT_RUNS) { $env:AGENT_RUNS } else { Join-Path (Join-Path $main '.agent-runs') $Agent }
$fromLog = Join-Path $runs "$From.log"
if (-not (Test-Path $fromLog)) { throw "no transcript for the previous run: $fromLog" }

# ---- find what to resume ------------------------------------------------------
# Five shapes, none of them interchangeable, each failing loudly when it comes up empty.
$sid = $null
$sessionFile = $null
switch ($Agent) {
    { $_ -in @('grok','agy','cursor','omp') } {
        # The id is already on disk: the ACP client wrote it when the session was created.
        # A read, not a search -- no pattern to mis-apply.
        $sidFile = Join-Path $runs "$From.session-id"
        if (Test-Path $sidFile) { $sid = (Get-Content -Raw $sidFile).Trim() }
        if (-not $sid) {
            throw "relay FAILED: no session id at $sidFile -- was '$From' dispatched by this skill's dispatch script? refusing to degrade into a fresh session (that discards the entire reason to relay)"
        }
    }
    'opencode' {
        # opencode keeps its own session index. Ask it, filtered to this worktree and to
        # sessions created no earlier than the previous run's dispatch (.before's mtime),
        # and take the newest -- rather than reading an id out of a transcript that only
        # carries one when --print-logs is on.
        $beforeFile = Join-Path $runs "$From.before"
        $sinceMs = 0
        if (Test-Path $beforeFile) {
            $sinceMs = [long]([DateTimeOffset](Get-Item $beforeFile).LastWriteTimeUtc).ToUnixTimeMilliseconds() - 60000
        }
        # Listed FROM THE WORKTREE: opencode scopes its session index by the invoking
        # directory's project, so asking from anywhere else can miss the run entirely.
        $prev = (Get-Location).Path
        try { Set-Location $wt; $raw = & $exe session list --format json -n 200 2>$null }
        finally { Set-Location $prev }
        $sessions = @()
        try { $sessions = ($raw | Out-String) | ConvertFrom-Json } catch { }
        $match = @($sessions | Where-Object {
            $_.directory -and (Test-SamePath $_.directory $wt) -and [long]$_.created -ge $sinceMs
        } | Sort-Object created | Select-Object -Last 1)
        if ($match.Count -eq 0) {
            throw "relay FAILED: opencode lists no session for $wt since run '$From' started -- refusing to degrade into a fresh session (that discards the entire reason to relay)"
        }
        $sid = $match[0].id
    }
    default {
        # Session id shapes differ per CLI; a miss must throw rather than silently start fresh.
        $text = Get-Content -Raw $fromLog
        foreach ($pat in @('session[_ -]?id[":\s]+([0-9a-fA-F-]{16,})',
                           '\b([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\b')) {
            $m = [regex]::Match($text, $pat)
            if ($m.Success) { $sid = $m.Groups[1].Value; break }
        }
        if (-not $sid) {
            throw "relay FAILED: no session id in $From.log -- refusing to degrade into a fresh session (that discards the entire reason to relay)"
        }
    }
}

New-Item -ItemType Directory -Force -Path $runs | Out-Null
$log = Join-Path $runs "$Name.log"; $out = Join-Path $runs "$Name.out"
$before = Join-Path $runs "$Name.before"; $exitf = Join-Path $runs "$Name.exit"
foreach ($f in @($log, $out, $before, $exitf)) { if ([IO.File]::Exists($f)) { [IO.File]::Delete($f) } }
& git -C $wt status --porcelain --ignored | Set-Content $before -Encoding UTF8

$tmp = Get-TempDir
$pointer = "Read the file $briefPath -- it is your complete brief for this run. Follow every requirement in it."
$pointerFile = Join-Path $tmp "agent-prompt-$Name.txt"
Write-Utf8File $pointerFile $pointer

$lines = @("Set-Location '$wt'")
switch ($Agent) {
    'codex' {
        $eff = if ($Effort) { $Effort } else { 'medium' }
        $lines += "`$p = Get-Content -Raw '$briefPath'"
        $lines += "`$a = @('exec','resume','$sid','-m','$Model','-c','model_reasoning_effort=`"$eff`"','--dangerously-bypass-approvals-and-sandbox','-o','$out','-')"
        $lines += "`$p | & '$exe' @a *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'codebuddy' {
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('-p','--output-format','text','--model','$Model','-y','--permission-mode','bypassPermissions','--resume','$sid')"
        $lines += "`$null | & '$exe' @a `$prompt *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'claude' {
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('-p','--model','$Model','--dangerously-skip-permissions','-r','$sid')"
        $lines += "`$null | & '$exe' @a `$prompt *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'opencode' {
        $variant = if ($Effort) { "`$a += @('--variant','$Effort'); " } else { '' }
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('run','--model','$Model','--auto','--session','$sid')"
        $lines += "$variant`$null | & '$exe' @a `$prompt *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    { $_ -in @('agy','cursor','omp','grok') } {
        # session/load continues the same ACP session; write lane, so cursor leaves ask mode.
        # omp has no read-only mode to leave. --effort is forwarded; only omp applies it.
        if (-not (Get-Command python3 -ErrorAction SilentlyContinue) -and -not (Get-Command python -ErrorAction SilentlyContinue)) { throw "$Agent lane needs python on PATH (it runs scripts/acp_client.py)" }
        $py = if (Get-Command python3 -ErrorAction SilentlyContinue) { 'python3' } else { 'python' }
        $newSid = Join-Path $runs "$Name.session-id"
        $eff = if ($Effort) { ",'--effort','$Effort'" } else { '' }
        $lines += "`$a = @('$PSScriptRoot/acp_client.py','--lane','$Agent','--exe','$exe','--cwd','$wt','--brief','$briefPath','--model','$Model','--resume','$sid','--out','$out','--session-id-file','$newSid'$eff)"
        $lines += "`$null | & '$py' @a *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
}
# codex writes .out itself (-o); the ACP client writes it too. A tail of the JSONL
# transcript would replace the deliverable.
if ($Agent -notin @('codex','grok','agy','cursor','omp')) {
    $lines += "if (Test-Path '$log') { Get-Content '$log' -Tail 400 | Set-Content '$out' -Encoding UTF8 }"
}
if ($Agent -in @('grok','agy','cursor','omp')) {
    # ACP .out is the assistant text. A lone newline must not pass for a deliverable.
    $lines += "if ((Test-Path '$out') -and -not ([IO.File]::ReadAllText('$out').Trim())) { [IO.File]::WriteAllText('$out','') }"
}
$lines += "`"`$code`" | Set-Content '$exitf' -Encoding UTF8"

$runner = Join-Path $tmp "agent-relay-$Agent-$Name.ps1"
Write-Utf8File $runner ($lines -join "`n")
$proc = Start-DetachedRunner $runner
$resumed = if ($sid) { $sid } else { $sessionFile }
Write-Output "preflight ok: $wt (relay $resumed from $From)"
Write-Output "$Name PID=$($proc.Id) agent=$Agent worktree=$(Split-Path $wt -Leaf) relayed=$resumed"
