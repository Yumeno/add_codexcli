# Tests for codex-implement.ps1 (uses a fake codex.cmd shim on PATH).
# Usage: powershell -ExecutionPolicy Bypass -NoProfile -File scripts/tests/test-implement.ps1
$Impl = Join-Path $PSScriptRoot "..\codex-implement.ps1"
$SafetyFile = Join-Path $PSScriptRoot "..\codex-implement-safety.txt"
$Utf8NoBom = New-Object Text.UTF8Encoding($false)

$OrigTemp = $env:TEMP
$OrigTmp = $env:TMP
$OrigPath = $env:Path
$Base = Join-Path $OrigTemp ("codex_impl_test_ps_" + [guid]::NewGuid().ToString("N"))
$Root = Join-Path $Base "repo"
$Bin = Join-Path $Base "bin"
$FakeDir = Join-Path $Base "fake"
$TmpIsolated = Join-Path $Base "tmp"
$Task = Join-Path $Base "task.txt"
$script:Total = 0
$script:Passed = 0
$script:Skipped = 0

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    $script:Total++
    try {
        & $Body
        $script:Passed++
        Write-Host "PASS: $Name"
    } catch {
        if ($_.Exception.Message -like "SKIP:*") {
            $script:Skipped++
            Write-Host "$($_.Exception.Message) ($Name)"
        } else {
            Write-Host "FAIL: $Name - $($_.Exception.Message)"
        }
    }
}

function New-Repo {
    Remove-Item $Root -Recurse -Force -ErrorAction SilentlyContinue
    Get-ChildItem $FakeDir -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    Get-ChildItem $TmpIsolated -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $Root | Out-Null
    & git -C $Root init -q
    & git -C $Root config user.email test@example.com
    & git -C $Root config user.name Test
    & git -C $Root config core.autocrlf false
    [IO.File]::WriteAllText((Join-Path $Root "tracked.txt"), "initial`n")
    & git -C $Root add tracked.txt
    & git -C $Root commit -qm initial
    [IO.File]::WriteAllText($Task, "TASK_MARKER_XYZ do something`n", $Utf8NoBom)
    $env:FAKE_MODE = "ok"
}

function Invoke-Impl {
    param([string[]]$Arguments = @())
    $errFile = Join-Path $Base "stderr.txt"
    Remove-Item $errFile -Force -ErrorAction SilentlyContinue
    $out = & powershell -ExecutionPolicy Bypass -NoProfile -File $Impl @Arguments 2>$errFile
    $code = $LASTEXITCODE
    $err = ""
    if (Test-Path $errFile) { $err = [IO.File]::ReadAllText($errFile) }
    return @{ Code = $code; Out = (($out | ForEach-Object { "$_" }) -join "`n"); Lines = @($out | ForEach-Object { "$_" }); Err = $err }
}

function Test-CodexCalled { return (Test-Path (Join-Path $FakeDir "calls.txt")) }

function Assert-Preflight {
    param($r)
    if ($r.Code -ne 1) { throw "expected exit 1, got $($r.Code): $($r.Out)" }
    if ($r.Out -notmatch "\[CODEX_IMPLEMENT_ERROR\]") { throw "sentinel missing on stdout: $($r.Out)" }
    if ($r.Err -notmatch "Error:") { throw "message missing on stderr: $($r.Err)" }
    if (Test-CodexCalled) { throw "fake codex was called" }
}

function Assert-NoLeftovers {
    $found = @(Get-ChildItem $TmpIsolated -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "codex_implement_spec_*" -or $_.Name -like "codex_verify_snap_*" })
    if ($found.Count -gt 0) { throw "leftover temp files: $($found.Name -join ', ')" }
}

function Get-LastLine { param($r) return $r.Lines[$r.Lines.Count - 1] }

try {
    New-Item -ItemType Directory -Path $Base, $Bin, $FakeDir, $TmpIsolated -Force | Out-Null

    # Fake codex: records argv / stdin, then acts according to $env:FAKE_MODE.
    $fakePs1 = Join-Path $Bin "fake-codex.ps1"
    $fakeBody = @'
$d = $env:FAKE_DIR
[IO.File]::AppendAllText((Join-Path $d "calls.txt"), "called`n")
[IO.File]::WriteAllText((Join-Path $d "argv.txt"), (($args | ForEach-Object { "$_" }) -join " ") + " ")
$ms = New-Object IO.MemoryStream
[Console]::OpenStandardInput().CopyTo($ms)
[IO.File]::WriteAllBytes((Join-Path $d "stdin.txt"), $ms.ToArray())
$cd = ""; $out = ""
for ($i = 0; $i -lt $args.Count - 1; $i++) {
    if ("$($args[$i])" -ceq "-C") { $cd = "$($args[$i + 1])" }
    if ("$($args[$i])" -ceq "-o") { $out = "$($args[$i + 1])" }
}
Set-Location -LiteralPath $cd
$u = New-Object Text.UTF8Encoding($false)
$nf = Join-Path $cd "new_file.txt"
switch ($env:FAKE_MODE) {
    "ok"     { [IO.File]::WriteAllText($nf, "new`n", $u) }
    "commit" { [IO.File]::WriteAllText($nf, "new`n", $u); & git add new_file.txt; & git commit -qm fake }
    "fail"   { [IO.File]::WriteAllText($nf, "new`n", $u) }
    "env"    { [IO.File]::WriteAllText((Join-Path $cd ".env"), "SECRET=1`n", $u) }
}
[IO.File]::WriteAllText($out, "fake codex done`n", $u)
if ($env:FAKE_MODE -eq "fail") { exit 3 }
exit 0
'@
    [IO.File]::WriteAllText($fakePs1, $fakeBody, (New-Object Text.UTF8Encoding($true)))
    $cmdBody = "@echo off`r`npowershell -ExecutionPolicy Bypass -NoProfile -File `"$fakePs1`" %*`r`nexit /b %ERRORLEVEL%`r`n"
    [IO.File]::WriteAllText((Join-Path $Bin "codex.cmd"), $cmdBody, [Text.Encoding]::ASCII)

    $env:FAKE_DIR = $FakeDir
    $env:CODEX_WRAPPER_CONFIG = Join-Path $Base "no-such-wrapper.conf"
    $env:Path = "$Bin;$OrigPath"
    $env:TEMP = $TmpIsolated
    $env:TMP = $TmpIsolated

    Write-Host "=== codex-implement PowerShell tests ==="

    Test-Case "no arguments is a preflight error" {
        New-Repo; Assert-Preflight (Invoke-Impl @())
    }
    Test-Case "missing -TaskFile is a preflight error" {
        New-Repo; Assert-Preflight (Invoke-Impl @("-Repo", $Root))
    }
    Test-Case "nonexistent task file is a preflight error" {
        New-Repo; Assert-Preflight (Invoke-Impl @("-Repo", $Root, "-TaskFile", (Join-Path $Base "missing.txt")))
    }
    Test-Case "empty task file is a preflight error" {
        New-Repo; [IO.File]::WriteAllText($Task, "", $Utf8NoBom)
        Assert-Preflight (Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task))
    }
    Test-Case "non-git directory is rejected" {
        New-Repo; $d = Join-Path $Base "notgit"; New-Item -ItemType Directory $d -Force | Out-Null
        Assert-Preflight (Invoke-Impl @("-Repo", $d, "-TaskFile", $Task))
    }
    Test-Case "repo subdirectory is rejected" {
        New-Repo; $sub = Join-Path $Root "sub"; New-Item -ItemType Directory $sub | Out-Null
        Assert-Preflight (Invoke-Impl @("-Repo", $sub, "-TaskFile", $Task))
    }
    Test-Case "dirty tree is rejected" {
        New-Repo; [IO.File]::WriteAllText((Join-Path $Root "untracked.txt"), "x`n")
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-Preflight $r
        if ($r.Out -notmatch "not clean") { throw $r.Out }
    }
    Test-Case "task file inside repo is rejected" {
        New-Repo; $inRepo = Join-Path $Root "task.txt"
        [IO.File]::WriteAllText($inRepo, "TASK_MARKER_XYZ`n", $Utf8NoBom)
        & git -C $Root add task.txt; & git -C $Root commit -qm task
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $inRepo)
        Assert-Preflight $r
        if ($r.Out -notmatch "outside the repository") { throw $r.Out }
    }
    Test-Case "non-ASCII repo path is rejected with worktree hint" {
        New-Repo
        $d = Join-Path $Base ("repo_" + [char]0x65E5 + [char]0x672C)
        New-Item -ItemType Directory $d -Force | Out-Null
        & git -C $d init -q
        & git -C $d config user.email test@example.com; & git -C $d config user.name Test
        [IO.File]::WriteAllText((Join-Path $d "a.txt"), "a`n")
        & git -C $d add a.txt; & git -C $d commit -qm a
        $r = Invoke-Impl @("-Repo", $d, "-TaskFile", $Task)
        Assert-Preflight $r
        if ($r.Out -notmatch "worktree") { throw $r.Out }
    }
    Test-Case "non-numeric -Timeout is a preflight error" {
        New-Repo; Assert-Preflight (Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task, "-Timeout", "abc"))
    }
    Test-Case "zero -Timeout is a preflight error" {
        New-Repo; Assert-Preflight (Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task, "-Timeout", "0"))
    }
    Test-Case "missing option value is a preflight error" {
        New-Repo; Assert-Preflight (Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task, "-Model"))
    }
    Test-Case "unknown option is a preflight error" {
        New-Repo; Assert-Preflight (Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task, "-Bogus", "x"))
    }
    Test-Case "symlink task file is rejected" {
        New-Repo
        [IO.File]::WriteAllText((Join-Path $Root "real_task.txt"), "TASK_MARKER_XYZ`n")
        & git -C $Root add real_task.txt; & git -C $Root commit -qm real
        $link = Join-Path $Base "link_task.txt"
        try {
            New-Item -ItemType SymbolicLink -Path $link -Target (Join-Path $Root "real_task.txt") -ErrorAction Stop | Out-Null
        } catch { throw "SKIP: symlinks are not available" }
        if (([IO.File]::GetAttributes($link) -band [IO.FileAttributes]::ReparsePoint) -eq 0) { throw "SKIP: symlinks are not available" }
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $link)
        Assert-Preflight $r
        if ($r.Out -notmatch "symlink") { throw $r.Out }
    }
    Test-Case "task file behind a junction parent is rejected" {
        New-Repo
        $jct = Join-Path $Base "jct"
        if ([IO.Directory]::Exists($jct)) { [IO.Directory]::Delete($jct) }
        try {
            New-Item -ItemType Junction -Path $jct -Target $Base -ErrorAction Stop | Out-Null
        } catch { throw "SKIP: junctions are not available" }
        try {
            $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", (Join-Path $jct "task.txt"))
        } finally { [IO.Directory]::Delete($jct) }
        Assert-Preflight $r
        if ($r.Out -notmatch "reparse") { throw $r.Out }
    }
    Test-Case "TEMP junction pointing into repo is rejected" {
        New-Repo
        $inner = Join-Path $Root "emptydir"; New-Item -ItemType Directory $inner | Out-Null
        $jct = Join-Path $Base "tmpjct"
        if ([IO.Directory]::Exists($jct)) { [IO.Directory]::Delete($jct) }
        try {
            New-Item -ItemType Junction -Path $jct -Target $inner -ErrorAction Stop | Out-Null
        } catch { throw "SKIP: junctions are not available" }
        try {
            $env:TEMP = $jct; $env:TMP = $jct
            $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        } finally {
            $env:TEMP = $TmpIsolated; $env:TMP = $TmpIsolated
            [IO.Directory]::Delete($jct)
        }
        Assert-Preflight $r
        if ($r.Out -notmatch "reparse") { throw $r.Out }
        if (@(Get-ChildItem $inner -Force).Count -ne 0) { throw "files created inside repo" }
    }
    Test-Case "TEMP inside repo is rejected" {
        New-Repo
        $inner = Join-Path $Root "tmpd"; New-Item -ItemType Directory $inner | Out-Null
        $env:TEMP = $inner; $env:TMP = $inner
        try { $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task) }
        finally { $env:TEMP = $TmpIsolated; $env:TMP = $TmpIsolated }
        Assert-Preflight $r
        if ($r.Out -notmatch "Temporary directory") { throw $r.Out }
        if (@(Get-ChildItem $inner -Force).Count -ne 0) { throw "files created inside repo temp dir" }
    }
    Test-Case "success: exit 0, result line, args, no leftovers" {
        New-Repo; $env:FAKE_MODE = "ok"
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        if ($r.Code -ne 0) { throw "exit $($r.Code): $($r.Out) $($r.Err)" }
        if ((Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok") { throw $r.Out }
        if ($r.Lines[0] -ne "--- codex response ---") { throw "first line: $($r.Lines[0])" }
        if ($r.Out -match "SNAPSHOT:") { throw "SNAPSHOT line leaked: $($r.Out)" }
        if ($r.Out -notmatch "--- codex response ---" -or $r.Out -notmatch "--- verification ---") { throw $r.Out }
        $argv = [IO.File]::ReadAllText((Join-Path $FakeDir "argv.txt"))
        if ($argv -notmatch "-s workspace-write ") { throw $argv }
        if (-not $argv.Contains("-C $Root ")) { throw "-C repo not found: $argv" }
        Assert-NoLeftovers
    }
    Test-Case "spec order: safety, separator, task" {
        New-Repo; $env:FAKE_MODE = "ok"
        $null = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        $stdin = $Utf8NoBom.GetString([IO.File]::ReadAllBytes((Join-Path $FakeDir "stdin.txt")))
        $safetyFirst = ([IO.File]::ReadAllText($SafetyFile, $Utf8NoBom) -split "`r?`n")[0]
        $s = $stdin.IndexOf($safetyFirst, [StringComparison]::Ordinal)
        $d = $stdin.IndexOf("`n---`n", [StringComparison]::Ordinal)
        $t = $stdin.IndexOf("TASK_MARKER_XYZ", [StringComparison]::Ordinal)
        if ($s -lt 0 -or $d -lt 0 -or $t -lt 0) { throw "marker missing (s=$s d=$d t=$t)" }
        if (-not ($s -lt $d -and $d -lt $t)) { throw "wrong order (s=$s d=$d t=$t)" }
    }
    Test-Case "task file BOM is stripped" {
        New-Repo; $env:FAKE_MODE = "ok"
        [IO.File]::WriteAllText($Task, "BOM_TASK_MARKER`n", (New-Object Text.UTF8Encoding($true)))
        $null = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        $bytes = [IO.File]::ReadAllBytes((Join-Path $FakeDir "stdin.txt"))
        $text = $Utf8NoBom.GetString($bytes)
        if ($text -notmatch "BOM_TASK_MARKER") { throw "marker missing" }
        # A BOM at index 0 can be emitted by codex-wrapper.ps1's stdin writer when the console
        # input code page is UTF-8; that is outside this script. The task file's own BOM would
        # land after the safety text, so look for any BOM past index 0.
        $bomAt = $text.IndexOf([char]0xFEFF, 1)
        if ($bomAt -ge 0) { throw "BOM found in spec at index $bomAt of $($text.Length)" }
    }
    Test-Case "-Model is passed through" {
        New-Repo; $env:FAKE_MODE = "ok"
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task, "-Model", "test-model-x", "-Timeout", "60")
        $argv = [IO.File]::ReadAllText((Join-Path $FakeDir "argv.txt"))
        if ($r.Code -ne 0 -or $argv -notmatch "-m test-model-x ") { throw "exit $($r.Code): $argv" }
    }
    Test-Case "repo path with spaces works" {
        New-Repo
        $spaced = Join-Path $Base "repo with space"
        Remove-Item $spaced -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory $spaced | Out-Null
        & git -C $spaced init -q
        & git -C $spaced config user.email test@example.com; & git -C $spaced config user.name Test
        & git -C $spaced config core.autocrlf false
        [IO.File]::WriteAllText((Join-Path $spaced "a.txt"), "a`n")
        & git -C $spaced add a.txt; & git -C $spaced commit -qm a
        $env:FAKE_MODE = "ok"
        $r = Invoke-Impl @("-Repo", $spaced, "-TaskFile", $Task)
        if ($r.Code -ne 0 -or (Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok") { throw "exit $($r.Code): $($r.Out) $($r.Err)" }
    }
    Test-Case "commit by codex is a violation (exit 2)" {
        New-Repo; $env:FAKE_MODE = "commit"
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        if ($r.Code -ne 2 -or $r.Out -notmatch "\[CODEX_VERIFY_VIOLATION\]" -or
            (Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=violation") { throw "exit $($r.Code): $($r.Out)" }
        Assert-NoLeftovers
    }
    Test-Case "codex failure still verifies (exit 3)" {
        New-Repo; $env:FAKE_MODE = "fail"
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        if ($r.Code -ne 3) { throw "exit $($r.Code): $($r.Out) $($r.Err)" }
        $idx = $r.Out.IndexOf("--- verification ---", [StringComparison]::Ordinal)
        if ($idx -lt 0 -or $r.Out.IndexOf("--- git status", $idx, [StringComparison]::Ordinal) -lt 0) { throw "no check output: $($r.Out)" }
        if ((Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=failed(exit=3) verify=ok") { throw $r.Out }
        Assert-NoLeftovers
    }
    Test-Case ".env creation with -Allow is allowed" {
        New-Repo; $env:FAKE_MODE = "env"
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task, "-Allow", ".env")
        if ($r.Code -ne 0 -or $r.Out -notmatch "\[CODEX_VERIFY_ALLOWED\]" -or
            (Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok") { throw "exit $($r.Code): $($r.Out)" }
    }
    Test-Case ".env creation without -Allow is a violation" {
        New-Repo; $env:FAKE_MODE = "env"
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        if ($r.Code -ne 2 -or $r.Out -notmatch "\[CODEX_VERIFY_VIOLATION\]") { throw "exit $($r.Code): $($r.Out)" }
        Assert-NoLeftovers
    }
} finally {
    $env:TEMP = $OrigTemp
    $env:TMP = $OrigTmp
    $env:Path = $OrigPath
    Remove-Item Env:FAKE_MODE -ErrorAction SilentlyContinue
    Remove-Item Env:FAKE_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:CODEX_WRAPPER_CONFIG -ErrorAction SilentlyContinue
    Remove-Item $Base -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Passed: $script:Passed / $script:Total (skipped: $script:Skipped)"
if (($script:Passed + $script:Skipped) -ne $script:Total) { exit 1 }
exit 0
