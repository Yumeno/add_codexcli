# codex-implement.ps1 - One-command wrapper for the /codex-implement workflow.
# Usage: powershell -ExecutionPolicy Bypass -NoProfile -File codex-implement.ps1
#            -Repo <abs path> -TaskFile <path> [-Model NAME] [-Timeout SEC] [-Allow p1,p2]
#
# Flow: preflight checks -> codex-verify snapshot -> build spec (safety text +
# task) -> codex-wrapper (workspace-write) -> codex-verify check -> cleanup.
#
# Exit codes:
#   0  everything succeeded
#   1  usage / preflight / snapshot failure (Codex was not called)
#   2  verification found a violation
#   3  codex-wrapper failed (verification itself found no violation)
#   4  verification itself failed
#
# The last stdout line (when Codex was called) is:
#   [CODEX_IMPLEMENT_RESULT] codex=<ok|failed(exit=N)> verify=<ok|violation|error>

# Arguments are parsed by hand from $args (no typed param block) so that every
# argument error is reported in the same [CODEX_IMPLEMENT_ERROR] format as in
# codex-implement.sh. Option names are case-insensitive.

[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = [Console]::OutputEncoding

$ErrorSentinel = "[CODEX_IMPLEMENT_ERROR]"
$ResultSentinel = "[CODEX_IMPLEMENT_RESULT]"
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$script:SpecFile = ""
$script:SnapshotPath = ""

function Remove-TempArtifacts {
    foreach ($p in @($script:SpecFile, $script:SnapshotPath)) {
        if ($p -and [IO.File]::Exists($p)) {
            try { Remove-Item -LiteralPath $p -Force -ErrorAction Stop }
            catch { [Console]::Error.WriteLine("Warning: failed to remove temporary file: $p") }
        }
    }
    $script:SpecFile = ""
    $script:SnapshotPath = ""
}

# Preflight failures are raised as exceptions with this prefix and reported by
# the single catch block below (sentinel on stdout, same text on stderr, exit 1).
function Stop-Preflight {
    param([string]$Message)
    throw ("PREFLIGHT:" + $Message)
}

function Test-PathWithin {
    param([string]$Path, [string]$Dir)
    $d = $Dir.TrimEnd("\", "/")
    return ($Path.Equals($d, [StringComparison]::OrdinalIgnoreCase) -or
        $Path.StartsWith($d + "\", [StringComparison]::OrdinalIgnoreCase) -or
        $Path.StartsWith($d + "/", [StringComparison]::OrdinalIgnoreCase))
}

function Test-ReparsePoint {
    param([string]$Path)
    try {
        return (([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) -ne 0)
    } catch { return $false }
}

# Returns the first path (the path itself, then each parent, excluding the drive
# root) that has the ReparsePoint attribute, or $null if none does.
function Find-ReparsePoint {
    param([string]$Path)
    $rp = $Path
    while ($rp) {
        $up = [IO.Path]::GetDirectoryName($rp)
        if (-not $up) { break }
        if (Test-ReparsePoint $rp) { return $rp }
        $rp = $up
    }
    return $null
}

$exitCode = 1
$Repo = ""
$TaskFile = ""
$Model = ""
$Timeout = 600
$Allow = @()
try {
    # --- Parse arguments ---
    $i = 0
    while ($i -lt $args.Count) {
        $name = "$($args[$i])".ToLowerInvariant()
        if (@("-repo", "-taskfile", "-model", "-timeout", "-allow") -notcontains $name) {
            Stop-Preflight "Unknown option: $($args[$i]) (usage: -Repo <abs path> -TaskFile <path> [-Model NAME] [-Timeout SEC] [-Allow p1,p2])"
        }
        if ($i + 1 -ge $args.Count) { Stop-Preflight "$($args[$i]) requires a value." }
        $val = $args[$i + 1]
        $i += 2
        switch ($name) {
            "-repo"     { $Repo = "$val" }
            "-taskfile" { $TaskFile = "$val" }
            "-model"    { $Model = "$val" }
            "-timeout"  {
                $n = 0
                if ("$val" -notmatch '^[0-9]+$' -or -not [int]::TryParse("$val", [ref]$n) -or $n -le 0) {
                    Stop-Preflight "-Timeout must be a positive integer (got: '$val')."
                }
                $Timeout = $n
            }
            "-allow"    {
                foreach ($item in @($val)) {
                    foreach ($pat in ("$item" -split ",")) { if ($pat) { $Allow += $pat } }
                }
            }
        }
    }

    $wrapper = Join-Path $PSScriptRoot "codex-wrapper.ps1"
    $verify = Join-Path $PSScriptRoot "codex-verify.ps1"
    $safety = Join-Path $PSScriptRoot "codex-implement-safety.txt"

    # --- Preflight ---
    if ([string]::IsNullOrWhiteSpace($Repo)) { Stop-Preflight "-Repo is required." }
    if ([string]::IsNullOrWhiteSpace($TaskFile)) { Stop-Preflight "-TaskFile is required." }
    if ($Timeout -le 0) { Stop-Preflight "-Timeout must be a positive integer (got: $Timeout)." }
    if ($Model -and $Model -notmatch '^[A-Za-z0-9._:/-]+$') {
        Stop-Preflight "-Model contains unsafe characters: '$Model' (allowed: A-Z a-z 0-9 . _ : / -)"
    }
    if (-not [IO.File]::Exists($wrapper)) { Stop-Preflight "codex-wrapper.ps1 not found next to this script: $wrapper" }
    if (-not [IO.File]::Exists($verify)) { Stop-Preflight "codex-verify.ps1 not found next to this script: $verify" }
    if (-not [IO.File]::Exists($safety)) { Stop-Preflight "codex-implement-safety.txt not found next to this script: $safety" }

    if (-not (Test-Path -LiteralPath $TaskFile -PathType Leaf)) { Stop-Preflight "Task file not found: $TaskFile" }
    $taskFull = (Resolve-Path -LiteralPath $TaskFile).ProviderPath
    # Reject the task file or any parent directory (except the drive root) that is a reparse point.
    $taskRp = Find-ReparsePoint $taskFull
    if ($taskRp) { Stop-Preflight "Task file path must not be or pass through a symlink or reparse point: $taskRp" }
    $taskText = [IO.File]::ReadAllText($taskFull, $Utf8NoBom).TrimStart([char]0xFEFF)
    if ([string]::IsNullOrWhiteSpace($taskText)) { Stop-Preflight "Task file is empty: $taskFull" }

    if (-not (Test-Path -LiteralPath $Repo -PathType Container)) { Stop-Preflight "Repository directory not found: $Repo" }
    $repoFull = (Resolve-Path -LiteralPath $Repo).ProviderPath.TrimEnd("\", "/")
    $topRaw = (& git -C $repoFull rev-parse --show-toplevel 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $topRaw) { Stop-Preflight "Not a git repository: $repoFull" }
    $topFull = (Resolve-Path -LiteralPath (($topRaw | Select-Object -First 1))).ProviderPath.TrimEnd("\", "/")
    if (-not $repoFull.Equals($topFull, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-Preflight "-Repo must be the repository root ($topFull), not a subdirectory: $repoFull"
    }

    if ($repoFull -match '[^\x20-\x7E]') {
        Stop-Preflight ("Repository path must be ASCII-only (Codex CLI WebSocket limitation): $repoFull . " +
            "Create a git worktree at an ASCII path (e.g. git worktree add -b codex-work-NAME C:/tmp/work-NAME) and run again from there.")
    }

    $statusOut = @(& git -C $repoFull status --porcelain)
    if ($LASTEXITCODE -ne 0) { Stop-Preflight "Unable to read git status." }
    if ($statusOut.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace(($statusOut -join ""))) {
        Stop-Preflight "Working tree is not clean. Commit or stash your changes first."
    }

    if (Test-PathWithin $taskFull $repoFull) { Stop-Preflight "Task file must be outside the repository: $taskFull" }

    # --- Build the specification (outside the repository) ---
    $tmpBase = $env:TEMP
    if ([string]::IsNullOrWhiteSpace($tmpBase)) { $tmpBase = [IO.Path]::GetTempPath() }
    if (-not (Test-Path -LiteralPath $tmpBase -PathType Container)) { Stop-Preflight "Temporary directory not found: $tmpBase" }
    $tmpFull = (Resolve-Path -LiteralPath $tmpBase).ProviderPath
    if (Test-PathWithin $tmpFull $repoFull) {
        Stop-Preflight "Temporary directory must be outside the repository (TEMP=$tmpFull). Point TEMP to a directory outside the repository."
    }
    $tmpRp = Find-ReparsePoint $tmpFull
    if ($tmpRp) {
        Stop-Preflight "Temporary directory passes through a symlink or reparse point ($tmpRp), so it cannot be verified to be outside the repository. Point TEMP to a directory outside the repository that does not go through a reparse point."
    }
    $script:SpecFile = Join-Path $tmpBase ("codex_implement_spec_" + [guid]::NewGuid().ToString("N") + ".txt")
    $safetyText = [IO.File]::ReadAllText($safety, $Utf8NoBom).TrimStart([char]0xFEFF).TrimEnd("`r", "`n")
    try {
        [IO.File]::WriteAllText($script:SpecFile, ($safetyText + "`n`n---`n`n" + $taskText), $Utf8NoBom)
    } catch {
        Stop-Preflight "Unable to write specification file: $($script:SpecFile)"
    }

    # --- Snapshot ---
    $snapOut = @(& powershell -ExecutionPolicy Bypass -NoProfile -File $verify -Snapshot -Repo $repoFull)
    $snapCode = $LASTEXITCODE
    if ($snapCode -ne 0) {
        foreach ($line in $snapOut) { Write-Output $line }
        Stop-Preflight "codex-verify snapshot failed (exit=$snapCode)." }
    $snapLine = @($snapOut | Where-Object { "$_".StartsWith("SNAPSHOT: ") }) | Select-Object -Last 1
    if (-not $snapLine) { Stop-Preflight "codex-verify snapshot did not report a SNAPSHOT: path." }
    $script:SnapshotPath = ("$snapLine").Substring(10).Trim()

    # --- Codex ---
    $prompt = "Implement the task described in the specification provided on stdin. Follow the safety constraints at the top of the specification."
    $wrapperArgs = @("-Prompt", $prompt, "-ContextFile", $script:SpecFile, "-Cd", $repoFull,
        "-SandboxMode", "workspace-write", "-Timeout", "$Timeout")
    if ($Model) { $wrapperArgs += @("-Model", $Model) }

    $called = $true
    Write-Output "--- codex response ---"
    & powershell -ExecutionPolicy Bypass -NoProfile -File $wrapper @wrapperArgs
    $codexExit = $LASTEXITCODE

    # --- Verification (always, even if Codex failed) ---
    $checkArgs = @("-Check", "-Repo", $repoFull, "-SnapshotFile", $script:SnapshotPath)
    $allowJoined = (@($Allow | Where-Object { $_ }) -join ",")
    if ($allowJoined) { $checkArgs += @("-Allow", $allowJoined) }

    Write-Output "--- verification ---"
    & powershell -ExecutionPolicy Bypass -NoProfile -File $verify @checkArgs
    $verifyExit = $LASTEXITCODE

    Remove-TempArtifacts

    if ($codexExit -eq 0) { $codexLabel = "ok" } else { $codexLabel = "failed(exit=$codexExit)" }
    if ($verifyExit -eq 0) { $verifyLabel = "ok" }
    elseif ($verifyExit -eq 2) { $verifyLabel = "violation" }
    else { $verifyLabel = "error" }
    Write-Output "$ResultSentinel codex=$codexLabel verify=$verifyLabel"

    if ($verifyExit -eq 2) { $exitCode = 2 }
    elseif ($verifyExit -ne 0) { $exitCode = 4 }
    elseif ($codexExit -ne 0) { $exitCode = 3 }
    else { $exitCode = 0 }
} catch {
    $msg = "$($_.Exception.Message)"
    if ($msg.StartsWith("PREFLIGHT:")) { $msg = $msg.Substring(10) }
    Write-Output "$ErrorSentinel $msg"
    [Console]::Error.WriteLine("Error: $msg")
    $exitCode = 1
} finally {
    Remove-TempArtifacts
}
exit $exitCode
