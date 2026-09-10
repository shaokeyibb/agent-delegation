<#
.SYNOPSIS
  Report one state per run across every agent sentinel directory.

.DESCRIPTION
  The case this exists to catch: a run that died without writing .exit. A rate limit,
  an auth failure, or a dropped stream ends the process with the sentinel incomplete,
  and anything waiting on .exit waits forever.

  Sizes come from a file-info call, never from a directory listing: some shells report
  a cached directory entry -- 0 bytes -- for a file being actively written, which reads
  exactly like a dead run.
#>
param()
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/_common.ps1"

$common = ([string](& git rev-parse --path-format=absolute --git-common-dir 2>$null)).Trim()
if (-not $common) { $common = Join-Path $PWD '.git' }
$main = if ($env:AGENT_MAIN_REPO) { $env:AGENT_MAIN_REPO } else { Split-Path (Get-NormalizedPath $common) -Parent }
$base = if ($env:AGENT_RUNS_ROOT) { $env:AGENT_RUNS_ROOT } else { Join-Path $main '.agent-runs' }
if (-not (Test-Path $base)) { return }

function Get-Size([string]$path) {
    try { return (New-Object IO.FileInfo $path).Length } catch { return 0 }
}

foreach ($dir in Get-ChildItem -Path $base -Directory -ErrorAction SilentlyContinue) {
    $agent = $dir.Name
    foreach ($log in Get-ChildItem -Path $dir.FullName -Filter '*.log' -File -ErrorAction SilentlyContinue) {
        $name  = [IO.Path]::GetFileNameWithoutExtension($log.Name)
        $exitf = Join-Path $dir.FullName "$name.exit"
        $outf  = Join-Path $dir.FullName "$name.out"
        if (Test-Path $exitf) {
            $code = ([string](Get-Content -Raw $exitf)).Trim()
            # An upstream failure writes a COMPLETE sentinel, so a monitor says DONE, not
            # DEAD. It shows up as a missing deliverable -- or, on the CLIs whose .out is
            # the tail of the transcript, as a nonzero exit with the error text sitting in
            # .out looking like one. Both get the cause line; neither is a result.
            $size = Get-Size $outf
            $cause = ''
            if ($size -eq 0 -or $code -ne '0') {
                $text = ''
                try { $text = Get-Content -Raw $log.FullName } catch { }
                # Measured wording: `Invalid API key.`, `dsh: AUTH: ... (403)`,
                # `dsh: RATE_LIMIT: 429: ...`.
                if ($text -imatch 'invalid[_ ]api[_ ]key|401 unauthorized|unauthorized|: AUTH:|insufficient_user_quota|insufficient_quota') {
                    $cause = ' cause=AUTH'
                } elseif ($text -imatch ': RATE_LIMIT:|rate[_ ]?limit|429|quota') {
                    $cause = ' cause=LIMIT'
                }
            }
            if ($size -eq 0) {
                Write-Output "DONE $agent/$name exit=$code result=MISSING$cause"
            } else {
                Write-Output "DONE $agent/$name exit=$code result=$size$cause"
            }
        } else {
            Write-Output "RUNNING $agent/$name log=$(Get-Size $log.FullName)"
        }
    }
}
