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

  `grok` is the one lane where nothing is scraped: the dispatch MINTED its session UUID
  (-s) and wrote it to <run>.session-id, so the address is read from a file. That is also
  the only thing that can work there -- a grok run that succeeded leaves an empty .log, so
  there would be nothing to pattern-match.

  One CLI has no resume lane and says so rather than degrading: `dsh --profile headless`,
  which is one task per process by construction.

  `cursor-agent` resumes with `--resume <chatId>`; its chats live under
  ~/.cursor/chats/<md5 of the workspace path>/<chatId>/, so the relay reads the worktree's
  own chat directory and takes the newest chat created since the previous run's dispatch.
  The Windows form of the hashed path (separators, drive-letter case) is unverified.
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
# grok and cursor are exempt: grok records the session in <run>.session-id and a run that
# succeeded leaves an empty transcript; cursor's session is found from its own chat
# directory, and a run stopped early may have left no transcript at all.
if ($Agent -notin @('grok','cursor') -and -not (Test-Path $fromLog)) { throw "no transcript for the previous run: $fromLog" }

# ---- find what to resume ------------------------------------------------------
# Five shapes, none of them interchangeable, each failing loudly when it comes up empty.
$sid = $null
$sessionFile = $null
switch ($Agent) {
    { $_ -in @('grok','agy') } {
        # The dispatch minted the UUID and wrote it down, so this is a read, not a search:
        # no pattern can be mis-applied and no "newest session" heuristic can pick the
        # wrong thread. It is also the only thing that CAN work here -- a successful grok
        # run leaves an empty .log, with no session id to scrape out of it.
        $sidFile = Join-Path $runs "$From.session-id"
        if (Test-Path $sidFile) { $sid = (Get-Content -Raw $sidFile).Trim() }
        if (-not $sid) {
            throw "relay FAILED: no session id at $sidFile -- was '$From' dispatched by this skill's dispatch script? refusing to degrade into a fresh session (that discards the entire reason to relay)"
        }
    }
    'omp' {
        # The dispatch gave the run its own --session-dir, so the session is a PATH on disk
        # and `omp -r <path>` takes it directly. Nothing is scraped, so nothing can be misread.
        $sdir = Join-Path $runs "$From.session"
        $newest = Get-ChildItem -Path $sdir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $newest) {
            throw "relay FAILED: no session file under $sdir -- refusing to degrade into a fresh session (that discards the entire reason to relay)"
        }
        $sessionFile = $newest.FullName
    }
    'cursor' {
        # cursor-agent files every chat under <chats>/<md5(workspace path)>/<chatId>/. The
        # worktree path IS the key; within it take the newest chat since the dispatch.
        $beforeFile = Join-Path $runs "$From.before"
        $since = [DateTime]::MinValue
        if (Test-Path $beforeFile) { $since = (Get-Item $beforeFile).LastWriteTimeUtc.AddSeconds(-60) }
        $md5 = [System.Security.Cryptography.MD5]::Create()
        $hash = -join ($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($wt)) | ForEach-Object { $_.ToString('x2') })
        $chats = if ($env:CURSOR_CHATS_DIR) { $env:CURSOR_CHATS_DIR } else { Join-Path (Join-Path $HOME '.cursor') 'chats' }
        $cdir = Join-Path $chats $hash
        $newest = @(Get-ChildItem -Directory $cdir -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTimeUtc -ge $since } | Sort-Object LastWriteTimeUtc | Select-Object -Last 1)
        if ($newest.Count -eq 0) {
            throw "relay FAILED: no cursor chat under $cdir since run '$From' started -- refusing to degrade into a fresh session (that discards the entire reason to relay)"
        }
        $sid = $newest[0].Name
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
    'cursor' {
        # Same write lane as dispatch (--force); --resume continues the chat in place.
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('-p','--output-format','text','--model','$Model','--force','--resume','$sid')"
        $lines += "`$null | & '$exe' @a `$prompt *> '$log'"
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
    'omp' {
        # Same session directory as the run being relayed: the follow-up belongs to that thread.
        $sdir = Join-Path $runs "$From.session"
        $think = if ($Effort) { "`$a += @('--thinking','$Effort'); " } else { '' }
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('-p','--model','$Model','--approval-mode','yolo','--session-dir','$sdir','-r','$sessionFile')"
        $lines += "$think`$null | & '$exe' @a `$prompt *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'opencode' {
        $variant = if ($Effort) { "`$a += @('--variant','$Effort'); " } else { '' }
        $lines += "`$prompt = [IO.File]::ReadAllText('$pointerFile')"
        $lines += "`$a = @('run','--model','$Model','--auto','--session','$sid')"
        $lines += "$variant`$null | & '$exe' @a `$prompt *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'grok' {
        # -r resumes IN PLACE and keeps the original session id (only --fork-session would
        # mint a new one), so the follow-up stays in the same thread and the id carries
        # forward unchanged. --prompt-file again, for the same reason as in dispatch.
        # The relayed run gets write access: that is the point of relaying a reviewer into
        # its own findings, and it stays sound because the review was harvested first.
        $eff = if ($Effort) { $Effort } else { 'high' }
        $newSid = Join-Path $runs "$Name.session-id"
        $lines += "[IO.File]::WriteAllText('$newSid','$sid')"
        $lines += "`$a = @('-m','$Model','--reasoning-effort','$eff','--permission-mode','bypassPermissions','-r','$sid','--prompt-file','$briefPath','--output-format','plain')"
        $lines += "`$null | & '$exe' @a > '$out' 2> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
    'agy' {
        # session/load continues the same ACP session; write lane, as for grok above.
        $py = if (Get-Command python3 -ErrorAction SilentlyContinue) { 'python3' } else { 'python' }
        $newSid = Join-Path $runs "$Name.session-id"
        $lines += "`$a = @('$PSScriptRoot/acp_client.py','--agent-cmd','$exe acp --dangerously-skip-permissions','--cwd','$wt','--brief','$briefPath','--model','$Model','--resume','$sid','--out','$out','--session-id-file','$newSid')"
        $lines += "`$null | & '$py' @a *> '$log'"
        $lines += "`$code = `$LASTEXITCODE"
    }
}
# codex writes .out itself (-o); grok's stdout IS .out and must not be overwritten by a
# tail of its (empty) stderr -- that would turn every successful run into result=MISSING.
if ($Agent -notin @('codex','grok','agy')) {
    $lines += "if (Test-Path '$log') { Get-Content '$log' -Tail 400 | Set-Content '$out' -Encoding UTF8 }"
}
if ($Agent -in @('grok','agy')) {
    # On the split-stream lane .out is the agent's own stdout, and a lone newline would
    # read as a deliverable. The tail-of-transcript lanes are left exactly as they were.
    $lines += "if ((Test-Path '$out') -and -not ([IO.File]::ReadAllText('$out').Trim())) { [IO.File]::WriteAllText('$out','') }"
}
$lines += "`"`$code`" | Set-Content '$exitf' -Encoding UTF8"

$runner = Join-Path $tmp "agent-relay-$Agent-$Name.ps1"
Write-Utf8File $runner ($lines -join "`n")
$proc = Start-DetachedRunner $runner
$resumed = if ($sid) { $sid } else { $sessionFile }
Write-Output "preflight ok: $wt (relay $resumed from $From)"
Write-Output "$Name PID=$($proc.Id) agent=$Agent worktree=$(Split-Path $wt -Leaf) relayed=$resumed"
