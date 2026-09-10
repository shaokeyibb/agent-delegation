<#
.SYNOPSIS
  Emit only STATE CHANGES, so one persistent monitor covers every run including ones
  dispatched later. Runs already finished at startup are baselined, not replayed.

.DESCRIPTION
  Output is flushed line by line: a monitor that reads this stream must see a completion
  the moment it happens, not when a buffer fills.
#>
param()
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$watch = Join-Path $here 'watch.ps1'

$seen = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($line in @(& $watch)) { if ($line -like 'DONE *') { [void]$seen.Add($line) } }

$interval = if ($env:AGENT_WATCH_INTERVAL) { [int]$env:AGENT_WATCH_INTERVAL } else { 20 }
while ($true) {
    foreach ($line in @(& $watch)) {
        if ($line -like 'DONE *' -and $seen.Add($line)) {
            Write-Output $line
            [Console]::Out.Flush()
        }
    }
    Start-Sleep -Seconds $interval
}
