<#
.SYNOPSIS
  Shared helpers for the PowerShell side of agent-delegation.

.DESCRIPTION
  Everything here exists so the same scripts run on Windows, macOS, and Linux.
  The traps being avoided:
    * `\`-shaped path arithmetic -- git speaks forward slashes on every platform, and
      rewriting them by hand breaks the preflight comparison on Unix.
    * %TEMP% -- Windows-only; PowerShell 7 on Unix has no such variable.
    * `pwsh` assumed present -- Windows PowerShell 5.1 hosts only have `powershell`.
    * A detached worker inheriting an open stdin -- measured: `opencode run` then waits
      forever, writing nothing at all.
#>

$script:OnWindows = [System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform(
    [System.Runtime.InteropServices.OSPlatform]::Windows)

function Get-AgentKey([string]$agent) {
    # Agent name -> env-var suffix: uppercase, hyphens to underscores.
    return ($agent.ToUpperInvariant() -replace '-', '_')
}

function Get-NormalizedPath([string]$p) {
    # Returns '' rather than throwing: the preflight feeds this whatever git printed, and
    # git's failure output is not a path. An empty result fails the comparison, which is
    # the outcome that belongs on screen -- not a stack trace about an invalid character.
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    try {
        $full = [IO.Path]::GetFullPath($p.Trim())
    } catch {
        return ''
    }
    return $full.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
}

function Test-SamePath([string]$a, [string]$b) {
    $x = Get-NormalizedPath $a
    $y = Get-NormalizedPath $b
    # Two unresolvable paths are not "the same path" -- that would turn a git failure into
    # a passing preflight.
    if (-not $x -or -not $y) { return $false }
    if ($script:OnWindows) { return [string]::Equals($x, $y, [StringComparison]::OrdinalIgnoreCase) }
    return [string]::Equals($x, $y, [StringComparison]::Ordinal)
}

function Get-TempDir {
    if ($env:AGENT_TMP) { return $env:AGENT_TMP }
    return [IO.Path]::GetTempPath()
}

function Write-Utf8File([string]$path, [string]$content) {
    [IO.File]::WriteAllText($path, $content, (New-Object System.Text.UTF8Encoding($false)))
}

function Start-DetachedRunner([string]$runner) {
    $hostPath = $null
    foreach ($candidate in @('pwsh', 'powershell')) {
        $cmd = Get-Command $candidate -ErrorAction SilentlyContinue
        if ($cmd) { $hostPath = $cmd.Source; break }
    }
    if (-not $hostPath) { $hostPath = [Environment]::ProcessPath }
    $params = @{
        FilePath     = $hostPath
        ArgumentList = @('-NoProfile', '-NonInteractive', '-File', $runner)
        PassThru     = $true
    }
    if ($script:OnWindows) { $params['WindowStyle'] = 'Hidden' }
    # Closing stdin at the process level is the belt; each lane in the runner also pipes
    # `$null` into its CLI, which is the braces. One of the two holds on every platform.
    $devNull = if ($script:OnWindows) { 'NUL' } else { '/dev/null' }
    try { return Start-Process @params -RedirectStandardInput $devNull }
    catch { return Start-Process @params }
}
