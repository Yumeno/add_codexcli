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
$SessDir = Join-Path $Base "sess"
$Sess = Join-Path $SessDir "s.session"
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
    foreach ($v in "FAKE_TARGET", "FAKE_TEXT", "FAKE_EXIT", "GIT_SHIM_TRIGGER", "FAKE_FILE", "FAKE_RMDIR", "GIT_FAIL_Z", "GIT_FAIL_HEAD") { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
    Remove-Item (Join-Path $Base "wt") -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item $SessDir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $SessDir -Force | Out-Null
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
    "append" { [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($env:FAKE_TARGET)); [IO.File]::AppendAllText($env:FAKE_TARGET, ($env:FAKE_TEXT + "`n"), $u) }
    "snapclobber" { foreach ($sf in @(Get-ChildItem -LiteralPath $env:TEMP -Filter "codex_verify_snap_*" -File -ErrorAction SilentlyContinue)) { [IO.File]::AppendAllText($sf.FullName, "junk`n", $u) } }
    "dirrep" { Remove-Item -LiteralPath $env:FAKE_FILE -Recurse -Force; [void][IO.Directory]::CreateDirectory($env:FAKE_FILE) }
    "file"   { if ([IO.Path]::IsPathRooted($env:FAKE_FILE)) { $ft = $env:FAKE_FILE } else { $ft = Join-Path $cd $env:FAKE_FILE }; [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($ft)); [IO.File]::WriteAllText($ft, "x`n", $u) }
}
if ($env:FAKE_RMDIR) { Remove-Item -LiteralPath $env:FAKE_RMDIR -Recurse -Force }
[IO.File]::WriteAllText($out, "fake codex done`n", $u)
if ($env:FAKE_MODE -eq "fail") { exit 3 }
if ($env:FAKE_EXIT) { exit ([int]$env:FAKE_EXIT) }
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

    # --- Git execution guard ---
    # A git shim (git.cmd, first on PATH during guard runs) logs every git call made once GIT_SHIM_TRIGGER
    # contains the marker, i.e. once the fake codex has written it. Any log entry means git ran after the change.
    $Marker = "fake-change-marker"
    $GitShim = Join-Path $Base "gitshim"
    New-Item -ItemType Directory -Path $GitShim -Force | Out-Null
    $realGit = (Get-Command git -CommandType Application | Select-Object -First 1).Source
    $shimBody = "@echo off`r`n" +
        "if defined GIT_SHIM_TRIGGER if exist `"%GIT_SHIM_TRIGGER%`" findstr /c:`"$Marker`" `"%GIT_SHIM_TRIGGER%`" >nul 2>&1 && echo %* >>`"%FAKE_DIR%\git_after.log`"`r`n" +
        "`"$realGit`" %*`r`nexit /b %ERRORLEVEL%`r`n"
    [IO.File]::WriteAllText((Join-Path $GitShim "git.cmd"), $shimBody, [Text.Encoding]::ASCII)
    $GitAfterLog = Join-Path $FakeDir "git_after.log"

    function Invoke-GuardImpl {
        param([string[]]$Arguments)
        $old = $env:Path
        $env:Path = "$GitShim;$old"
        try { return (Invoke-Impl $Arguments) } finally { $env:Path = $old }
    }
    function Assert-GuardStopped {
        param($r, [string]$ErrPattern, [string]$LastLine)
        if ($r.Code -ne 6) { throw "expected exit 6, got $($r.Code): $($r.Out) $($r.Err)" }
        if ($r.Out -notmatch "\[CODEX_GIT_CONFIG_CHANGED\]") { throw "sentinel missing: $($r.Out)" }
        if ((Get-LastLine $r) -ne $LastLine) { throw "last line: $(Get-LastLine $r)" }
        if ($r.Out -match "--- verification ---" -or $r.Out -match "--- git status") { throw "verification ran: $($r.Out)" }
        # PowerShell 5.1 wraps redirected native stderr into an error record at the console width; undo the wrapping
        $errFlat = $r.Err -replace "[\r\n]+", ""
        if ($errFlat -notmatch [regex]::Escape($ErrPattern)) { throw "stderr lacks '$ErrPattern': $($r.Err)" }
        if (-not (Test-CodexCalled)) { throw "fake codex was not called" }
        Assert-NoLeftovers
        if (Test-Path $GitAfterLog) { throw "git ran after the change: $([IO.File]::ReadAllText($GitAfterLog))" }
        # positive control: the shim really logs once the marker is present
        $old = $env:Path
        try { $env:Path = "$GitShim;$old"; & git --version | Out-Null } finally { $env:Path = $old }
        if (-not (Test-Path $GitAfterLog)) { throw "git shim does not log (control failed)" }
    }
    $ResultSkipped = "[CODEX_IMPLEMENT_RESULT] codex=ok verify=skipped"
    $MarkerCfg = "[user]`n`tname = $Marker"

    Test-Case "guard: .git/config change stops with exit 6, no git run" {
        New-Repo
        $cfg = Join-Path $Root ".git\config"
        $env:FAKE_MODE = "append"; $env:FAKE_TARGET = $cfg; $env:FAKE_TEXT = $MarkerCfg; $env:GIT_SHIM_TRIGGER = $cfg
        $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-GuardStopped $r "modified: $cfg" $ResultSkipped
    }
    Test-Case "guard: new hook stops with exit 6" {
        New-Repo
        $hook = Join-Path $Root ".git\hooks\post-checkout"
        $env:FAKE_MODE = "append"; $env:FAKE_TARGET = $hook; $env:FAKE_TEXT = $Marker; $env:GIT_SHIM_TRIGGER = $hook
        $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-GuardStopped $r "added: $hook" $ResultSkipped
    }
    function New-IncludeRepo {
        New-Repo
        [IO.File]::WriteAllText((Join-Path $Root "inc.cfg"), "[user]`n`tname = included-original`n")
        & git -C $Root add inc.cfg; & git -C $Root commit -qm inc
        & git -C $Root config --add include.path ../inc.cfg
    }
    Test-Case "guard: changed include target in the working tree stops with exit 6" {
        New-IncludeRepo
        $inc = Join-Path $Root "inc.cfg"
        $env:FAKE_MODE = "append"; $env:FAKE_TARGET = $inc; $env:FAKE_TEXT = "[user]`n`temail = $Marker"; $env:GIT_SHIM_TRIGGER = $inc
        $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-GuardStopped $r "inc.cfg" $ResultSkipped
        if ($r.Err -notmatch "modified: ") { throw "no 'modified:' in stderr: $($r.Err)" }
    }
    Test-Case "guard: unchanged include target passes (exit 0)" {
        New-IncludeRepo; $env:FAKE_MODE = "ok"
        $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        if ($r.Code -ne 0 -or (Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok") { throw "exit $($r.Code): $($r.Out) $($r.Err)" }
        if ($r.Out -match "\[CODEX_GIT_") { throw "guard sentinel printed: $($r.Out)" }
    }
    Test-Case "guard: codex failure plus change reports failed(exit=5) verify=skipped" {
        New-Repo
        $cfg = Join-Path $Root ".git\config"
        $env:FAKE_MODE = "append"; $env:FAKE_EXIT = "5"; $env:FAKE_TARGET = $cfg; $env:FAKE_TEXT = $MarkerCfg; $env:GIT_SHIM_TRIGGER = $cfg
        $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-GuardStopped $r "modified: " "[CODEX_IMPLEMENT_RESULT] codex=failed(exit=5) verify=skipped"
    }
    Test-Case "guard: unresolvable include before the run is exit 7, Codex not called" {
        New-Repo
        & git -C $Root config --add include.path '%(prefix)/nonexistent-guard-test.cfg'
        & git -C $Root status --porcelain | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "git itself rejects the include, so preflight would fail first" }
        $env:FAKE_MODE = "ok"
        $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        if ($r.Code -ne 7) { throw "expected exit 7, got $($r.Code): $($r.Out) $($r.Err)" }
        if ($r.Out -notmatch "\[CODEX_GIT_GUARD_FAILED\]") { throw "sentinel missing: $($r.Out)" }
        if ($r.Out -match "\[CODEX_IMPLEMENT_RESULT\]" -or $r.Out -match "--- codex response ---") { throw "unexpected output: $($r.Out)" }
        if ($r.Err -notmatch "git guard") { throw "stderr: $($r.Err)" }
        if (Test-CodexCalled) { throw "fake codex was called" }
        Assert-NoLeftovers
    }
    Test-Case "guard: worktree (.git file) normal run passes" {
        New-Repo
        $wt = Join-Path $Base "wt"
        & git -C $Root worktree add -q -b wt $wt
        if ($LASTEXITCODE -ne 0) { throw "SKIP: git worktree add failed" }
        if (-not [IO.File]::Exists((Join-Path $wt ".git"))) { throw ".git is not a file in the worktree" }
        $env:FAKE_MODE = "ok"
        $r = Invoke-GuardImpl @("-Repo", $wt, "-TaskFile", $Task)
        if ($r.Code -ne 0 -or (Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok") { throw "exit $($r.Code): $($r.Out) $($r.Err)" }
    }
    Test-Case "guard: worktree run stops when the common config changes" {
        New-Repo
        $wt = Join-Path $Base "wt"
        & git -C $Root worktree add -q -b wt $wt
        if ($LASTEXITCODE -ne 0) { throw "SKIP: git worktree add failed" }
        $cfg = Join-Path $Root ".git\config"
        $env:FAKE_MODE = "append"; $env:FAKE_TARGET = $cfg; $env:FAKE_TEXT = $MarkerCfg; $env:GIT_SHIM_TRIGGER = $cfg
        $r = Invoke-GuardImpl @("-Repo", $wt, "-TaskFile", $Task)
        Assert-GuardStopped $r "modified: " $ResultSkipped
    }

    # --- hooks outside .git/hooks (core.hooksPath) and links ---
    function New-HooksPathRepo {
        New-Repo
        $d = Join-Path $Root ".githooks"; New-Item -ItemType Directory $d | Out-Null
        [IO.File]::WriteAllText((Join-Path $d "pre-commit"), "#!/bin/sh`nexit 0`n")
        & git -C $Root add .githooks; & git -C $Root commit -qm hooks
        & git -C $Root config core.hooksPath .githooks
    }
    function Assert-Exit7 {
        param($r)
        if ($r.Code -ne 7) { throw "expected exit 7, got $($r.Code): $($r.Out) $($r.Err)" }
        if ($r.Out -notmatch "\[CODEX_GIT_GUARD_FAILED\]" -or $r.Out -match "\[CODEX_IMPLEMENT_RESULT\]") { throw "output: $($r.Out)" }
        if (Test-CodexCalled) { throw "fake codex was called" }
        Assert-NoLeftovers
    }
    Test-Case "guard: new hook under core.hooksPath stops with exit 6" {
        New-HooksPathRepo
        $t = Join-Path $Root ".githooks\post-checkout"
        $env:FAKE_MODE = "append"; $env:FAKE_TARGET = $t; $env:FAKE_TEXT = $Marker; $env:GIT_SHIM_TRIGGER = $t
        $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-GuardStopped $r "added: $t" $ResultSkipped
    }
    Test-Case "guard: modified hook under core.hooksPath stops with exit 6" {
        New-HooksPathRepo
        $t = Join-Path $Root ".githooks\pre-commit"
        $env:FAKE_MODE = "append"; $env:FAKE_TARGET = $t; $env:FAKE_TEXT = "# $Marker"; $env:GIT_SHIM_TRIGGER = $t
        $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-GuardStopped $r "modified: $t" $ResultSkipped
    }
    Test-Case "guard: untouched core.hooksPath passes (exit 0)" {
        New-HooksPathRepo; $env:FAKE_MODE = "ok"
        $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        if ($r.Code -ne 0 -or (Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok") { throw "exit $($r.Code): $($r.Out) $($r.Err)" }
        if ($r.Out -match "\[CODEX_GIT_") { throw "guard sentinel printed: $($r.Out)" }
    }
    Test-Case "guard: core.hooksPath to a missing dir created by codex stops with exit 6" {
        New-Repo; & git -C $Root config core.hooksPath .nohooks
        $t = Join-Path $Root ".nohooks\post-checkout"
        $env:FAKE_MODE = "append"; $env:FAKE_TARGET = $t; $env:FAKE_TEXT = $Marker; $env:GIT_SHIM_TRIGGER = $t
        $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-GuardStopped $r (Join-Path $Root ".nohooks") $ResultSkipped
    }
    Test-Case "guard: unresolvable core.hooksPath is exit 7, Codex not called" {
        # (~user/ makes git itself fail in preflight, so %(prefix)/ is used: git accepts it, the guard does not)
        New-Repo; & git -C $Root config core.hooksPath '%(prefix)/nonexistent-hooks'
        $env:FAKE_MODE = "ok"
        Assert-Exit7 (Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task))
    }
    Test-Case "guard: core.hooksPath found through an include is guarded" {
        New-Repo
        $d = Join-Path $Root ".githooks"; New-Item -ItemType Directory $d | Out-Null
        [IO.File]::WriteAllText((Join-Path $d "pre-commit"), "#!/bin/sh`nexit 0`n")
        [IO.File]::WriteAllText((Join-Path $Root "inc.cfg"), "[core]`n`thooksPath = .githooks`n")
        & git -C $Root add .githooks inc.cfg; & git -C $Root commit -qm hooks
        & git -C $Root config --add include.path ../inc.cfg
        $t = Join-Path $Root ".githooks\pre-commit"
        $env:FAKE_MODE = "append"; $env:FAKE_TARGET = $t; $env:FAKE_TEXT = "# $Marker"; $env:GIT_SHIM_TRIGGER = $t
        $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-GuardStopped $r "modified: $t" $ResultSkipped
    }
    function New-JunctionHooksRepo {
        New-Repo
        $real = Join-Path $Base "realhooks"
        if ([IO.Directory]::Exists($real)) { Remove-Item $real -Recurse -Force }
        New-Item -ItemType Directory $real | Out-Null
        [IO.File]::WriteAllText((Join-Path $real "pre-commit"), "#!/bin/sh`nexit 0`n")
        $hooks = Join-Path $Root ".git\hooks"
        Remove-Item $hooks -Recurse -Force
        try { New-Item -ItemType Junction -Path $hooks -Target $real -ErrorAction Stop | Out-Null }
        catch { throw "SKIP: junctions are not available" }
        return $real
    }
    Test-Case "guard: change behind a junctioned hooks directory stops with exit 6" {
        $real = New-JunctionHooksRepo
        $hooks = Join-Path $Root ".git\hooks"
        try {
            $t = Join-Path $real "pre-commit"
            $env:FAKE_MODE = "append"; $env:FAKE_TARGET = $t; $env:FAKE_TEXT = "# $Marker"; $env:GIT_SHIM_TRIGGER = $t
            $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        } finally { if ([IO.Directory]::Exists($hooks)) { [IO.Directory]::Delete($hooks) } }
        Assert-GuardStopped $r "modified: $(Join-Path $hooks 'pre-commit')" $ResultSkipped
    }
    Test-Case "guard: untouched junctioned hooks directory passes (exit 0)" {
        $real = New-JunctionHooksRepo
        $hooks = Join-Path $Root ".git\hooks"
        try {
            $env:FAKE_MODE = "ok"
            $r = Invoke-GuardImpl @("-Repo", $Root, "-TaskFile", $Task)
        } finally { if ([IO.Directory]::Exists($hooks)) { [IO.Directory]::Delete($hooks) } }
        if ($r.Code -ne 0 -or (Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok") { throw "exit $($r.Code): $($r.Out) $($r.Err)" }
    }

    # --- Sessions (continued delegation) ---
    $ResultOk = "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok"
    function Invoke-Sess { param([string[]]$Extra = @()) return (Invoke-Impl (@("-Repo", $Root, "-TaskFile", $Task, "-Session", $Sess) + $Extra)) }
    function Reset-Calls { Remove-Item (Join-Path $FakeDir "calls.txt") -Force -ErrorAction SilentlyContinue }
    function Assert-NoLock { if (Test-Path -LiteralPath "$Sess.lock") { throw "lock file left behind" } }
    function Assert-SessDirClean {
        foreach ($f in @(Get-ChildItem $SessDir -Force -ErrorAction SilentlyContinue)) {
            if (@($Sess, "$Sess.snapshot", "$Sess.lock") -notcontains $f.FullName) { throw "stray file in the session directory: $($f.FullName)" }
        }
    }
    function Assert-Exit { param($r, [int]$Code) if ($r.Code -ne $Code) { throw "expected exit $Code, got $($r.Code): $($r.Out) $($r.Err)" } }
    function Assert-Has { param([string]$Text, [string]$Sub) if (-not $Text.Contains($Sub)) { throw "missing '$Sub' in: $Text" } }
    function Assert-HasNot { param([string]$Text, [string]$Sub) if ($Text.Contains($Sub)) { throw "unexpected '$Sub' in: $Text" } }
    function Get-ErrFlat { param($r) return ($r.Err -replace "[\r\n]+", "") }
    function Assert-SessionBeforeResult {
        param($r)
        $s = -1; $e = -1
        for ($n = 0; $n -lt $r.Lines.Count; $n++) {
            if ($s -lt 0 -and $r.Lines[$n].StartsWith("[CODEX_SESSION] round=")) { $s = $n }
            if ($r.Lines[$n].StartsWith("[CODEX_IMPLEMENT_RESULT]")) { $e = $n }
        }
        if ($s -lt 0 -or $e -lt 0 -or $s -ge $e -or $e -ne ($r.Lines.Count - 1)) { throw "[CODEX_SESSION] line must come before the result line, which must be last: $($r.Out)" }
    }
    function Get-SessionOwned {
        $res = @()
        foreach ($l in [IO.File]::ReadAllLines($Sess)) {
            if ($l.StartsWith("owned=")) { $res += [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($l.Substring(6))) }
        }
        return $res
    }

    Test-Case "session: new session creates session file and sidecar, round=1 before the result line" {
        New-Repo
        $r = Invoke-Sess
        Assert-Exit $r 0
        Assert-Has $r.Out "[CODEX_SESSION] round=1 owned=1 path=$Sess"
        if ((Get-LastLine $r) -ne $ResultOk) { throw $r.Out }
        Assert-SessionBeforeResult $r
        if (-not (Test-Path $Sess) -or -not (Test-Path "$Sess.snapshot")) { throw "session file or sidecar missing" }
        Assert-NoLock; Assert-SessDirClean; Assert-NoLeftovers
        Assert-Has (Get-ErrFlat $r) "CODEX: owned=new_file.txt"
        $txt = [IO.File]::ReadAllText($Sess)
        Assert-Has $txt "version=1`n"; Assert-Has $txt "round=1`n"
    }
    Test-Case "session: continuation on a dirty tree with only owned paths runs (round=2, owned grows)" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        Reset-Calls
        $env:FAKE_MODE = "file"; $env:FAKE_FILE = "second.txt"
        $r = Invoke-Sess
        Assert-Exit $r 0
        if (-not (Test-CodexCalled)) { throw "fake codex was not called" }
        Assert-Has $r.Out "[CODEX_SESSION] round=2 owned=2 path=$Sess"
        if ((Get-LastLine $r) -ne $ResultOk) { throw $r.Out }
        Assert-SessionBeforeResult $r; Assert-HasNot $r.Out "adopted="
        Assert-NoLock; Assert-SessDirClean; Assert-NoLeftovers
    }
    Test-Case "session: change outside the session stops with exit 1, Codex not called" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        Reset-Calls; [IO.File]::WriteAllText((Join-Path $Root "outside.txt"), "mine`n")
        $r = Invoke-Sess
        Assert-Preflight $r
        Assert-Has $r.Out "outside this delegation session"; Assert-Has $r.Out "outside.txt"; Assert-HasNot $r.Out "new_file.txt"
        Assert-NoLock; Assert-SessDirClean
    }
    Test-Case "session: -AdoptChanges takes outside paths over and runs" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        Reset-Calls; [IO.File]::WriteAllText((Join-Path $Root "outside.txt"), "mine`n")
        $r = Invoke-Sess @("-AdoptChanges")
        Assert-Exit $r 0
        if (-not (Test-CodexCalled)) { throw "fake codex was not called" }
        Assert-Has $r.Out "[CODEX_SESSION] adopted=1 paths=outside.txt"
        Assert-Has $r.Out "[CODEX_SESSION] round=2 owned=2 path=$Sess"
        if ((Get-LastLine $r) -ne $ResultOk) { throw $r.Out }
        Assert-NoLock
    }
    Test-Case "session: a commit in round 2 is a violation (compared with the round 1 snapshot)" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        $env:FAKE_MODE = "commit"
        $r = Invoke-Sess
        Assert-Exit $r 2
        Assert-Has $r.Out "HEAD changed"; Assert-Has $r.Out "[CODEX_SESSION] round=2"
        if ((Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=violation") { throw $r.Out }
        Assert-NoLock
    }
    Test-Case "session: protected file in round 2 is a violation; -Allow works and is needed in each round" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        $env:FAKE_MODE = "env"
        $r = Invoke-Sess; Assert-Exit $r 2; Assert-Has $r.Out "protected file added: .env"
        $r = Invoke-Sess @("-Allow", ".env"); Assert-Exit $r 0; Assert-Has $r.Out "[CODEX_VERIFY_ALLOWED]"
        # every round is compared with the snapshot of round 1, so the same -Allow is needed again
        $env:FAKE_MODE = "ok"
        $r = Invoke-Sess; Assert-Exit $r 2; Assert-Has $r.Out "protected file added: .env"
        $r = Invoke-Sess @("-Allow", ".env"); Assert-Exit $r 0
    }
    Test-Case "session: -CloseSession removes session file and sidecar, no Codex" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        Reset-Calls
        $r = Invoke-Impl @("-Repo", $Root, "-Session", $Sess, "-CloseSession")
        Assert-Exit $r 0
        if ($r.Out.Trim() -ne "[CODEX_SESSION] closed path=$Sess") { throw $r.Out }
        if ((Test-Path $Sess) -or (Test-Path "$Sess.snapshot")) { throw "session files still there" }
        Assert-NoLock
        if (Test-CodexCalled) { throw "fake codex was called" }
    }
    Test-Case "session: -CloseSession without a session file is an error" {
        New-Repo
        $r = Invoke-Impl @("-Repo", $Root, "-Session", $Sess, "-CloseSession")
        Assert-Preflight $r; Assert-Has $r.Out "not found"; Assert-NoLock
    }
    Test-Case "session: -CloseSession with -TaskFile is an error" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        Reset-Calls
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task, "-Session", $Sess, "-CloseSession")
        Assert-Preflight $r; Assert-Has $r.Out "cannot be combined with -TaskFile"
        if (-not (Test-Path $Sess) -or -not (Test-Path "$Sess.snapshot")) { throw "session files were removed" }
    }
    Test-Case "session: -CloseSession without -Session is an error" {
        New-Repo
        $r = Invoke-Impl @("-Repo", $Root, "-CloseSession")
        Assert-Preflight $r; Assert-Has $r.Out "-CloseSession requires -Session"
    }
    Test-Case "session: -AdoptChanges without -Session is an error" {
        New-Repo
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task, "-AdoptChanges")
        Assert-Preflight $r; Assert-Has $r.Out "-AdoptChanges"
    }
    Test-Case "session: -AdoptChanges on a new session is an error" {
        New-Repo
        $r = Invoke-Sess @("-AdoptChanges")
        Assert-Preflight $r; Assert-Has $r.Out "-AdoptChanges"
        if ((Test-Path $Sess) -or (Test-Path "$Sess.snapshot")) { throw "session files were created" }
        Assert-NoLock
    }
    Test-Case "session: -AdoptChanges with -CloseSession is an error" {
        New-Repo
        $r = Invoke-Impl @("-Repo", $Root, "-Session", $Sess, "-CloseSession", "-AdoptChanges")
        Assert-Preflight $r; Assert-Has $r.Out "-AdoptChanges"
    }
    Test-Case "session: a new session needs a clean tree" {
        New-Repo; [IO.File]::WriteAllText((Join-Path $Root "untracked.txt"), "x`n")
        $r = Invoke-Sess
        Assert-Preflight $r; Assert-Has $r.Out "not clean"
        if ((Test-Path $Sess) -or (Test-Path "$Sess.snapshot")) { throw "session files were created" }
        Assert-NoLock
    }
    Test-Case "session: -Session without a value is an error" {
        New-Repo
        Assert-Preflight (Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task, "-Session"))
    }
    Test-Case "session: session path inside the repository is an error" {
        New-Repo
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task, "-Session", (Join-Path $Root "s.session"))
        Assert-Preflight $r; Assert-Has $r.Out "outside the repository"
        if (@(& git -C $Root status --porcelain).Count -ne 0) { throw "files were created inside the repository" }
    }
    Test-Case "session: session path through a junction into the repository is an error" {
        New-Repo
        $inner = Join-Path $Root "emptydir"; New-Item -ItemType Directory $inner | Out-Null
        $jct = Join-Path $Base "sessjct"
        if ([IO.Directory]::Exists($jct)) { [IO.Directory]::Delete($jct) }
        try { New-Item -ItemType Junction -Path $jct -Target $inner -ErrorAction Stop | Out-Null }
        catch { throw "SKIP: junctions are not available" }
        try { $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task, "-Session", (Join-Path $jct "s.session")) }
        finally { [IO.Directory]::Delete($jct) }
        Assert-Preflight $r; Assert-Has $r.Out "reparse"
        if (@(Get-ChildItem $inner -Force).Count -ne 0) { throw "files created inside repo" }
    }
    Test-Case "session: repository reached through a junction, session inside the real repository is an error" {
        New-Repo
        $jct = Join-Path $Base "repojct"
        if ([IO.Directory]::Exists($jct)) { [IO.Directory]::Delete($jct) }
        try { New-Item -ItemType Junction -Path $jct -Target $Root -ErrorAction Stop | Out-Null }
        catch { throw "SKIP: junctions are not available" }
        try { $r = Invoke-Impl @("-Repo", $jct, "-TaskFile", $Task, "-Session", (Join-Path $Root "s.session")) }
        finally { [IO.Directory]::Delete($jct) }
        Assert-Preflight $r
        if ($r.Out -notmatch "outside the repository|repository root") { throw $r.Out }
        if (@(& git -C $Root status --porcelain).Count -ne 0) { throw "files were created inside the repository" }
    }
    Test-Case "session: session file that is a link is an error" {
        New-Repo
        $real = Join-Path $Base "real.session"; [IO.File]::WriteAllText($real, "x`n")
        try { New-Item -ItemType SymbolicLink -Path $Sess -Target $real -ErrorAction Stop | Out-Null }
        catch { throw "SKIP: symlinks are not available" }
        if (([IO.File]::GetAttributes($Sess) -band [IO.FileAttributes]::ReparsePoint) -eq 0) { throw "SKIP: symlinks are not available" }
        $r = Invoke-Sess
        Assert-Preflight $r; Assert-Has $r.Out "link"; Assert-NoLock
    }
    Test-Case "session: snapshot sidecar that is a link is an error" {
        New-Repo
        $real = Join-Path $Base "real.snap"; [IO.File]::WriteAllText($real, "x`n")
        try { New-Item -ItemType SymbolicLink -Path "$Sess.snapshot" -Target $real -ErrorAction Stop | Out-Null }
        catch { throw "SKIP: symlinks are not available" }
        if (([IO.File]::GetAttributes("$Sess.snapshot") -band [IO.FileAttributes]::ReparsePoint) -eq 0) { throw "SKIP: symlinks are not available" }
        $r = Invoke-Sess
        Assert-Preflight $r; Assert-Has $r.Out "link"; Assert-NoLock
        if (Test-Path $Sess) { throw "session file was created" }
    }
    Test-Case "session: a leftover sidecar without a session file is an error and is kept" {
        New-Repo; [IO.File]::WriteAllText("$Sess.snapshot", "leftover`n")
        $r = Invoke-Sess
        Assert-Preflight $r; Assert-Has $r.Out "without a session file"
        if ([IO.File]::ReadAllText("$Sess.snapshot") -ne "leftover`n" -or (Test-Path $Sess)) { throw "leftover sidecar was touched or a session file was created" }
        Assert-NoLock
    }
    Test-Case "session: existing lock is an error naming the lock, Codex not called, lock kept" {
        New-Repo
        [IO.File]::WriteAllText("$Sess.lock", "pid=999 time=2000-01-01T00:00:00Z`n")
        $r = Invoke-Sess
        Assert-Preflight $r
        Assert-Has $r.Out "locked"; Assert-Has $r.Out "$Sess.lock"; Assert-Has $r.Out "pid=999"
        if (-not (Test-Path "$Sess.lock") -or (Test-Path $Sess) -or (Test-Path "$Sess.snapshot")) { throw "lock removed or session files created" }
        $r = Invoke-Impl @("-Repo", $Root, "-Session", $Sess, "-CloseSession")
        Assert-Preflight $r; Assert-Has $r.Out "locked"
        if (-not (Test-Path "$Sess.lock")) { throw "lock removed" }
    }
    Test-Case "session: lock released after exit 0 and exit 2" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0; Assert-NoLock
        $env:FAKE_MODE = "commit"
        $r = Invoke-Sess; Assert-Exit $r 2; Assert-NoLock; Assert-SessDirClean
    }
    Test-Case "session: lock released after exit 3, session still created" {
        New-Repo; $env:FAKE_MODE = "fail"
        $r = Invoke-Sess
        Assert-Exit $r 3; Assert-Has $r.Out "[CODEX_SESSION] round=1"
        Assert-NoLock
        if (-not (Test-Path $Sess) -or -not (Test-Path "$Sess.snapshot")) { throw "session files missing" }
    }

    $B64 = { param([string]$s) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s)) }
    $Corrupt = @(
        @("unknown field", "unknown field", { param($t) $t + "extra=1`n" }),
        @("duplicated round", "duplicated or missing 'round'", { param($t) $t + "round=7`n" }),
        @("duplicated version", "duplicated or missing 'version'", { param($t) $t + "version=1`n" }),
        @("malformed line", "malformed", { param($t) $t + "garbage`n" }),
        @("unsupported version", "unsupported version", { param($t) [regex]::Replace($t, "(?m)^version=.*$", "version=2") }),
        @("other repository", "different repository", { param($t) [regex]::Replace($t, "(?m)^repo=.*$", "repo=" + (& $B64 "/some/other/repo")) }),
        @("posix-form repository (other script flavour)", "different repository", { param($t) [regex]::Replace($t, "(?m)^repo=.*$", "repo=" + (& $B64 "/c/some/repo")) }),
        @("round 0", "not a positive integer", { param($t) [regex]::Replace($t, "(?m)^round=.*$", "round=0") }),
        @("round abc", "not a positive integer", { param($t) [regex]::Replace($t, "(?m)^round=.*$", "round=abc") }),
        @("round -3", "not a positive integer", { param($t) [regex]::Replace($t, "(?m)^round=.*$", "round=-3") }),
        @("missing round", "duplicated or missing 'round'", { param($t) [regex]::Replace($t, "(?m)^round=.*\n", "") }),
        @("missing snapshot_sha256", "duplicated or missing 'snapshot_sha256'", { param($t) [regex]::Replace($t, "(?m)^snapshot_sha256=.*\n", "") }),
        @("malformed snapshot_sha256", "not a sha256 value", { param($t) [regex]::Replace($t, "(?m)^snapshot_sha256=.*$", "snapshot_sha256=XYZ") }),
        @("owned ..", "'..'", { param($t) $t + "owned=" + (& $B64 "../x") + "`n" }),
        @("owned a/../x", "'..'", { param($t) $t + "owned=" + (& $B64 "a/../x") + "`n" }),
        @("owned absolute", "absolute", { param($t) $t + "owned=" + (& $B64 "C:/Windows/x") + "`n" }),
        @("owned empty", "empty owned entry", { param($t) $t + "owned=`n" }),
        @("owned undecodable", "unreadable owned entry", { param($t) $t + "owned=!!!`n" }),
        @("snapshot path", "unexpected snapshot path", { param($t) [regex]::Replace($t, "(?m)^snapshot=.*$", "snapshot=" + (& $B64 (Join-Path $Base "elsewhere.snapshot"))) })
    )
    foreach ($c in $Corrupt) {
        Test-Case "session: corrupt session file ($($c[0]))" {
            New-Repo
            $r = Invoke-Sess; Assert-Exit $r 0
            $t = [IO.File]::ReadAllText($Sess)
            $t2 = & $c[2] $t
            [IO.File]::WriteAllText($Sess, $t2, $Utf8NoBom)
            Reset-Calls
            $r = Invoke-Sess
            Assert-Preflight $r
            if (-not $r.Out.Contains($c[1])) { throw "expected '$($c[1])': $($r.Out)" }
            Assert-NoLock
        }
    }
    Test-Case "session: missing sidecar snapshot" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        Remove-Item "$Sess.snapshot" -Force; Reset-Calls
        $r = Invoke-Sess
        Assert-Preflight $r; Assert-Has $r.Out "snapshot not found"; Assert-NoLock
    }
    Test-Case "session: guard exit 6 leaves the session file untouched, no git run, lock released" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        $before = (Get-FileHash $Sess).Hash
        Reset-Calls
        $cfg = Join-Path $Root ".git\config"
        $env:FAKE_MODE = "append"; $env:FAKE_TARGET = $cfg; $env:FAKE_TEXT = $MarkerCfg; $env:GIT_SHIM_TRIGGER = $cfg
        $old = $env:Path; $env:Path = "$GitShim;$old"
        try { $r = Invoke-Sess } finally { $env:Path = $old }
        Assert-GuardStopped $r "modified: $cfg" $ResultSkipped
        Assert-HasNot $r.Out "[CODEX_SESSION] round="
        if ((Get-FileHash $Sess).Hash -ne $before) { throw "session file changed" }
        Assert-NoLock; Assert-SessDirClean
    }
    Test-Case "session: guard exit 7 on a new session leaves no session, sidecar or lock" {
        New-Repo; & git -C $Root config core.hooksPath '%(prefix)/nonexistent-hooks'
        $r = Invoke-Sess
        Assert-Exit $r 7
        Assert-Has $r.Out "[CODEX_GIT_GUARD_FAILED]"; Assert-HasNot $r.Out "[CODEX_IMPLEMENT_RESULT]"
        if (Test-CodexCalled) { throw "fake codex was called" }
        if ((Test-Path $Sess) -or (Test-Path "$Sess.snapshot")) { throw "session files left behind" }
        Assert-NoLock; Assert-SessDirClean; Assert-NoLeftovers
    }
    Test-Case "session: guard exit 7 on a continuation leaves the session untouched" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        $h1 = (Get-FileHash $Sess).Hash; $h2 = (Get-FileHash "$Sess.snapshot").Hash; Reset-Calls
        & git -C $Root config core.hooksPath '%(prefix)/nonexistent-hooks'
        $r = Invoke-Sess
        Assert-Exit $r 7
        if (Test-CodexCalled) { throw "fake codex was called" }
        if ((Get-FileHash $Sess).Hash -ne $h1 -or (Get-FileHash "$Sess.snapshot").Hash -ne $h2) { throw "session files changed" }
        Assert-NoLock
    }

    # A git shim that fails on demand: GIT_FAIL_HEAD=1 fails "git ... HEAD" (the snapshot reads HEAD), GIT_FAIL_Z=1 fails
    # "git ... -z" (only the session code reads the status with -z).
    $GitFail = Join-Path $Base "gitfail"
    New-Item -ItemType Directory -Path $GitFail -Force | Out-Null
    $failBody = "@echo off`r`n" +
        "if defined GIT_FAIL_Z echo %* | findstr /c:`" -z`" >nul 2>&1 && goto fail`r`n" +
        "if defined GIT_FAIL_HEAD echo %* | findstr /r /c:`" HEAD`$`" /c:`" HEAD `" >nul 2>&1 && goto fail`r`n" +
        "`"$realGit`" %*`r`nexit /b %ERRORLEVEL%`r`n:fail`r`necho simulated failure 1>&2`r`nexit /b 128`r`n"
    [IO.File]::WriteAllText((Join-Path $GitFail "git.cmd"), $failBody, [Text.Encoding]::ASCII)
    function Invoke-FailImpl {
        param([string[]]$Arguments)
        $old = $env:Path
        $env:Path = "$GitFail;$old"
        try { return (Invoke-Impl $Arguments) } finally { $env:Path = $old; Remove-Item Env:GIT_FAIL_Z, Env:GIT_FAIL_HEAD -ErrorAction SilentlyContinue }
    }
    Test-Case "session: snapshot failure on a new session leaves nothing behind" {
        New-Repo
        $env:GIT_FAIL_HEAD = "1"
        $r = Invoke-FailImpl @("-Repo", $Root, "-TaskFile", $Task, "-Session", $Sess)
        Assert-Preflight $r; Assert-Has $r.Out "snapshot failed"
        if ((Test-Path $Sess) -or (Test-Path "$Sess.snapshot")) { throw "session files left behind" }
        Assert-NoLock; Assert-SessDirClean; Assert-NoLeftovers
    }
    Test-Case "session: update failure is exit 5 with the result line last" {
        New-Repo
        $env:GIT_FAIL_Z = "1"
        $r = Invoke-FailImpl @("-Repo", $Root, "-TaskFile", $Task, "-Session", $Sess)
        Assert-Exit $r 5
        if ((Get-LastLine $r) -ne $ResultOk) { throw $r.Out }
        Assert-Has $r.Out "[CODEX_SESSION] update_failed path=$Sess"; Assert-HasNot $r.Out "[CODEX_SESSION] round="
        Assert-Has (Get-ErrFlat $r) "The session was not updated"
        Assert-NoLock
    }
    Test-Case "session: a violation (exit 2) wins over an update failure" {
        New-Repo; $env:FAKE_MODE = "commit"
        $env:GIT_FAIL_Z = "1"
        $r = Invoke-FailImpl @("-Repo", $Root, "-TaskFile", $Task, "-Session", $Sess)
        Assert-Exit $r 2
        if ((Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=violation") { throw $r.Out }
        Assert-Has $r.Out "[CODEX_SESSION] update_failed path=$Sess"
        Assert-NoLock
    }
    Test-Case "session: session directory removed during the run is exit 4 (verify error wins)" {
        New-Repo; $env:FAKE_RMDIR = $SessDir
        $r = Invoke-Sess
        Assert-Exit $r 4
        if ((Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=error") { throw $r.Out }
        Assert-Has $r.Out "[CODEX_SESSION] update_failed path="
    }
    Test-Case "session: spaces and a non-ASCII name round-trip through the session file" {
        New-Repo
        $jp = [string]([char]0x65E5) + [char]0x672C
        $rel = "dir with space/$jp file.txt"
        $env:FAKE_MODE = "file"; $env:FAKE_FILE = $rel.Replace("/", "\")
        $r = Invoke-Sess
        Assert-Exit $r 0; Assert-Has $r.Out "[CODEX_SESSION] round=1 owned=1"
        $o = @(Get-SessionOwned)
        if ($o.Count -ne 1 -or $o[0] -cne $rel) { throw "owned entries: $($o -join '|')" }
        # round 2 starts on the dirty tree: the name must have survived the round trip through the session file
        $env:FAKE_FILE = "plain.txt"
        $r = Invoke-Sess
        Assert-Exit $r 0; Assert-Has $r.Out "[CODEX_SESSION] round=2 owned=2"
    }
    Test-Case "session: both sides of a rename are read from the status" {
        New-Repo
        $env:FAKE_MODE = "append"; $env:FAKE_TARGET = (Join-Path $Root "tracked.txt"); $env:FAKE_TEXT = "edited"
        $r = Invoke-Sess; Assert-Exit $r 0
        & git -C $Root mv tracked.txt renamed.txt
        $env:FAKE_MODE = "file"; $env:FAKE_FILE = "third.txt"; Reset-Calls
        $r = Invoke-Sess
        Assert-Preflight $r; Assert-Has $r.Out "renamed.txt"; Assert-HasNot $r.Out "tracked.txt"
        $r = Invoke-Sess @("-AdoptChanges")
        Assert-Exit $r 0; Assert-Has $r.Out "adopted=1 paths=renamed.txt"; Assert-Has $r.Out "[CODEX_SESSION] round=2 owned=3 "
    }
    Test-Case "session: a run without -Session is unchanged" {
        New-Repo
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-Exit $r 0; Assert-HasNot $r.Out "[CODEX_SESSION]"
        if ($r.Lines[0] -ne "--- codex response ---") { throw "first line: $($r.Lines[0])" }
        Assert-NoLeftovers
    }
    # --- Review round 1: tampering during the run, close, submodules, lock token, Write-SessionFile ---
    function Get-ImplFunctionText {
        param([string[]]$Names)
        $ast = [Management.Automation.Language.Parser]::ParseFile($Impl, [ref]$null, [ref]$null)
        $texts = @()
        foreach ($n in $Names) {
            $nn = $n
            $fd = $ast.Find({ param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq $nn }, $true)
            if (-not $fd) { throw "function $n not found in $Impl" }
            $texts += $fd.Extent.Text
        }
        return ($texts -join "`n")
    }
    Test-Case "review: a snapshot changed during a plain run is not trusted (exit 4, check not run)" {
        New-Repo; $env:FAKE_MODE = "snapclobber"
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-Exit $r 4
        if ((Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=error") { throw $r.Out }
        Assert-Has $r.Out "[CODEX_VERIFY_ERROR] The snapshot changed during the run"
        Assert-HasNot $r.Out "--- git status --porcelain=v1"
        Assert-NoLeftovers
    }
    Test-Case "review: a snapshot changed during a new session round is exit 4 and the session is not updated" {
        New-Repo; $env:FAKE_MODE = "file"; $env:FAKE_FILE = "$Sess.snapshot"
        $r = Invoke-Sess
        Assert-Exit $r 4
        if ((Get-LastLine $r) -ne "[CODEX_IMPLEMENT_RESULT] codex=ok verify=error") { throw $r.Out }
        Assert-Has $r.Out "[CODEX_VERIFY_ERROR] The snapshot changed during the run"
        Assert-Has $r.Out "[CODEX_SESSION] update_failed path=$Sess"; Assert-HasNot $r.Out "[CODEX_SESSION] round="
        Assert-HasNot $r.Out "--- git status --porcelain=v1"
        $t = [IO.File]::ReadAllText($Sess)
        Assert-Has $t "round=1`n"; Assert-HasNot $t "owned="
        Assert-NoLock
    }
    Test-Case "review: a snapshot changed during a continuation is exit 4 and the session is untouched" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        $before = [IO.File]::ReadAllText($Sess)
        $env:FAKE_MODE = "file"; $env:FAKE_FILE = "$Sess.snapshot"; Reset-Calls
        $r = Invoke-Sess
        Assert-Exit $r 4
        Assert-Has $r.Out "[CODEX_SESSION] update_failed path=$Sess"; Assert-HasNot $r.Out "[CODEX_SESSION] round="
        if ([IO.File]::ReadAllText($Sess) -ne $before) { throw "the session file was changed" }
        Assert-NoLock
    }
    Test-Case "review: a session file changed during the run is not overwritten (exit 5)" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        $env:FAKE_MODE = "file"; $env:FAKE_FILE = $Sess; Reset-Calls
        $r = Invoke-Sess
        Assert-Exit $r 5
        if ((Get-LastLine $r) -ne $ResultOk) { throw $r.Out }
        Assert-Has $r.Out "[CODEX_SESSION] update_failed path=$Sess"; Assert-HasNot $r.Out "[CODEX_SESSION] round="
        Assert-Has (Get-ErrFlat $r) "the session file changed during the run"
        if ([IO.File]::ReadAllText($Sess) -ne "x`n") { throw "the helper wrote over the session file" }
        Assert-NoLock; Assert-SessDirClean
    }
    Test-Case "review: a session file replaced by a directory during the run gets nothing moved into it" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        $env:FAKE_MODE = "dirrep"; $env:FAKE_FILE = $Sess; Reset-Calls
        $r = Invoke-Sess
        Assert-Exit $r 5
        Assert-Has $r.Out "[CODEX_SESSION] update_failed path=$Sess"; Assert-HasNot $r.Out "[CODEX_SESSION] round="
        if (-not (Test-Path -LiteralPath $Sess -PathType Container)) { throw "the session path is not a directory" }
        if (@(Get-ChildItem -LiteralPath $Sess -Force).Count -ne 0) { throw "something was put into the directory" }
        if (@(Get-ChildItem -LiteralPath $SessDir -Force | Where-Object { $_.Name -like "*.tmp.*" -or $_.Name -like "*.bak.*" }).Count -ne 0) { throw "temp file left behind" }
        Assert-NoLock
    }
    Test-Case "review: a lock replaced during the run is not removed" {
        New-Repo; $env:FAKE_MODE = "file"; $env:FAKE_FILE = "$Sess.lock"
        $r = Invoke-Sess
        Assert-Exit $r 0; Assert-Has $r.Out "[CODEX_SESSION] round=1 "
        if (-not (Test-Path -LiteralPath "$Sess.lock")) { throw "the lock of somebody else was removed" }
        if ([IO.File]::ReadAllText("$Sess.lock") -ne "x`n") { throw "the lock content changed" }
        Assert-Has (Get-ErrFlat $r) "session lock was changed"
    }
    Test-Case "review: a lock of another run is reported with its content and kept" {
        New-Repo
        [IO.File]::WriteAllText("$Sess.lock", "pid=1 time=t token=zzz`n")
        $r = Invoke-Sess
        Assert-Preflight $r; Assert-Has $r.Out "token=zzz"
        if ([IO.File]::ReadAllText("$Sess.lock") -ne "pid=1 time=t token=zzz`n") { throw "the lock was changed" }
    }
    Test-Case "review: -CloseSession on a file that is not a session deletes nothing" {
        New-Repo
        [IO.File]::WriteAllText($Sess, "hello`n"); [IO.File]::WriteAllText("$Sess.snapshot", "snap`n")
        $r = Invoke-Impl @("-Repo", $Root, "-Session", $Sess, "-CloseSession")
        Assert-Preflight $r
        if ([IO.File]::ReadAllText($Sess) -ne "hello`n" -or -not (Test-Path "$Sess.snapshot")) { throw "files were removed" }
        Assert-NoLock
    }
    Test-Case "review: -CloseSession on a session of another repository deletes nothing" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        $r2 = Join-Path $Base "repo2"
        Remove-Item $r2 -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Path $r2 | Out-Null; & git -C $r2 init -q
        Reset-Calls
        $r = Invoke-Impl @("-Repo", $r2, "-Session", $Sess, "-CloseSession")
        Assert-Preflight $r; Assert-Has $r.Out "different repository"
        if (-not (Test-Path $Sess) -or -not (Test-Path "$Sess.snapshot")) { throw "files were removed" }
        Assert-NoLock
    }
    Test-Case "review: -CloseSession with a directory as sidecar is an error, session kept" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        Remove-Item "$Sess.snapshot" -Force; New-Item -ItemType Directory -Path "$Sess.snapshot" | Out-Null
        Reset-Calls
        $r = Invoke-Impl @("-Repo", $Root, "-Session", $Sess, "-CloseSession")
        Assert-Preflight $r; Assert-Has $r.Out "not a regular file"
        if (-not (Test-Path $Sess -PathType Leaf) -or -not (Test-Path "$Sess.snapshot" -PathType Container)) { throw "something was removed" }
        Assert-NoLock
    }
    Test-Case "review: -CloseSession with a missing sidecar closes" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        Remove-Item "$Sess.snapshot" -Force
        $r = Invoke-Impl @("-Repo", $Root, "-Session", $Sess, "-CloseSession")
        Assert-Exit $r 0; Assert-Has $r.Out "[CODEX_SESSION] closed path=$Sess"; Assert-Has (Get-ErrFlat $r) "already missing"
        if ((Test-Path $Sess) -or (Test-Path "$Sess.snapshot")) { throw "files still there" }
        Assert-NoLock
    }
    function Add-TestSubmodule {
        $src = Join-Path $Base "subsrc"
        Remove-Item $src -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Path $src | Out-Null
        & git -C $src init -q
        & git -C $src config user.email test@example.com; & git -C $src config user.name Test; & git -C $src config core.autocrlf false
        [IO.File]::WriteAllText((Join-Path $src "f.txt"), "one`n")
        & git -C $src add f.txt; & git -C $src commit -qm one
        & git -C $Root -c protocol.file.allow=always submodule add -q $src sub 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }
        & git -C $Root commit -qm sub 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }
        & git -C $Root config diff.ignoreSubmodules all
        return $true
    }
    function Set-TestSubmoduleDirty {
        [IO.File]::AppendAllText((Join-Path $Root "sub\f.txt"), "two`n")
        $hidden = @(& git -C $Root status --porcelain -- sub)
        $shown = @(& git -C $Root status --porcelain --ignore-submodules=none -- sub)
        return ($hidden.Count -eq 0 -and $shown.Count -gt 0)
    }
    Test-Case "review: a dirty submodule hidden by diff.ignoreSubmodules stops a plain run" {
        New-Repo
        if (-not (Add-TestSubmodule) -or -not (Set-TestSubmoduleDirty)) { throw "SKIP: cannot build the submodule test repository" }
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-Preflight $r; Assert-Has $r.Out "not clean"
    }
    Test-Case "review: a dirty submodule hidden by diff.ignoreSubmodules is outside the session" {
        New-Repo
        if (-not (Add-TestSubmodule)) { throw "SKIP: cannot build the submodule test repository" }
        $r = Invoke-Sess; Assert-Exit $r 0
        if (-not (Set-TestSubmoduleDirty)) { throw "SKIP: the submodule change is not hidden by the default status" }
        Reset-Calls
        $r = Invoke-Sess
        Assert-Preflight $r; Assert-Has $r.Out "outside this delegation session: sub"
        Assert-NoLock
    }
    Test-Case "review: owned paths are compared exactly (A.txt does not cover a.txt)" {
        Invoke-Expression (Get-ImplFunctionText @("Get-SortedUnique"))
        $u = @(Get-SortedUnique @("A.txt", "a.txt", "A.txt"))
        if ($u.Count -ne 2 -or $u[0] -cne "A.txt" -or $u[1] -cne "a.txt") { throw "got: $($u -join ',')" }
        $set = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        [void]$set.Add("A.txt")
        if ($set.Contains("a.txt")) { throw "case-insensitive match" }
        $scriptText = [IO.File]::ReadAllText($Impl)
        if ($scriptText -notmatch "ownedSet = New-Object 'Collections.Generic.HashSet\[string\]' \(\[StringComparer\]::Ordinal\)") { throw "the owned set in the script is not Ordinal" }
    }
    Test-Case "review: Write-SessionFile writes the file and leaves nothing behind" {
        New-Repo
        Invoke-Expression (Get-ImplFunctionText @("ConvertTo-B64", "Test-ReparsePoint", "Write-SessionFile"))
        $script:RepoFull = "C:\r"
        $d = Join-Path $Base "sw"; Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Path $d | Out-Null
        $dest = Join-Path $d "dest"; [IO.File]::WriteAllText($dest, "")
        Write-SessionFile $dest (Join-Path $d "dest.snapshot") ("a" * 64) 3 @("a.txt", "b c.txt")
        $t = [IO.File]::ReadAllText($dest)
        Assert-Has $t "version=1`n"; Assert-Has $t "round=3`n"
        if (([regex]::Matches($t, "(?m)^owned=")).Count -ne 2) { throw $t }
        if (@(Get-ChildItem $d -Force).Count -ne 1) { throw "stray files: $((Get-ChildItem $d -Force).Name -join ',')" }
    }
    Test-Case "review: Write-SessionFile refuses a directory as destination" {
        New-Repo
        Invoke-Expression (Get-ImplFunctionText @("ConvertTo-B64", "Test-ReparsePoint", "Write-SessionFile"))
        $script:RepoFull = "C:\r"
        $d = Join-Path $Base "sw"; Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Path $d | Out-Null
        $dest = Join-Path $d "dest"; New-Item -ItemType Directory -Path $dest | Out-Null
        $threw = $false
        try { Write-SessionFile $dest (Join-Path $d "dest.snapshot") ("a" * 64) 1 @("a.txt") } catch { $threw = $true }
        if (-not $threw) { throw "no error for a directory destination" }
        if (@(Get-ChildItem $dest -Force).Count -ne 0 -or @(Get-ChildItem $d -Force).Count -ne 1) { throw "something was created" }
    }
    Test-Case "review: Write-SessionFile failing leaves the existing file and removes nothing else" {
        New-Repo
        Invoke-Expression (Get-ImplFunctionText @("ConvertTo-B64", "Test-ReparsePoint", "Write-SessionFile"))
        $script:RepoFull = "C:\r"
        $d = Join-Path $Base "sw"; Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Path $d | Out-Null
        $dest = Join-Path $d "dest"; [IO.File]::WriteAllText($dest, "old`n")
        Set-ItemProperty -LiteralPath $dest -Name IsReadOnly -Value $true
        $threw = $false
        try { Write-SessionFile $dest (Join-Path $d "dest.snapshot") ("a" * 64) 1 @("a.txt") } catch { $threw = $true }
        Set-ItemProperty -LiteralPath $dest -Name IsReadOnly -Value $false
        if (-not $threw) { throw "SKIP: a read-only destination can be replaced here" }
        if ([IO.File]::ReadAllText($dest) -ne "old`n") { throw "the existing file changed" }
        if (@(Get-ChildItem $d -Force).Count -ne 1) { throw "stray files: $((Get-ChildItem $d -Force).Name -join ',')" }
    }

    # --- Review round 2: untracked files, snapshot checksum, exact lock ---
    Test-Case "review2: status.showUntrackedFiles=no does not hide an untracked file from a plain run" {
        New-Repo; & git -C $Root config status.showUntrackedFiles no
        [IO.File]::WriteAllText((Join-Path $Root "untracked.txt"), "x`n")
        if (@(& git -C $Root status --porcelain).Count -ne 0) { throw "SKIP: the setting does not hide the file here" }
        $r = Invoke-Impl @("-Repo", $Root, "-TaskFile", $Task)
        Assert-Preflight $r; Assert-Has $r.Out "not clean"
    }
    Test-Case "review2: status.showUntrackedFiles=no does not hide an untracked file from a new session" {
        New-Repo; & git -C $Root config status.showUntrackedFiles no
        [IO.File]::WriteAllText((Join-Path $Root "untracked.txt"), "x`n")
        if (@(& git -C $Root status --porcelain).Count -ne 0) { throw "SKIP: the setting does not hide the file here" }
        $r = Invoke-Sess
        Assert-Preflight $r; Assert-Has $r.Out "not clean"
        if ((Test-Path $Sess) -or (Test-Path "$Sess.snapshot")) { throw "session files were created" }
        Assert-NoLock
    }
    Test-Case "review2: the snapshot sha256 is recorded in round 1 and kept by later rounds" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        $want = (Get-FileHash -LiteralPath "$Sess.snapshot" -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-Has ([IO.File]::ReadAllText($Sess)) "snapshot_sha256=$want`n"
        $env:FAKE_MODE = "file"; $env:FAKE_FILE = "second.txt"
        $r = Invoke-Sess; Assert-Exit $r 0
        Assert-Has ([IO.File]::ReadAllText($Sess)) "snapshot_sha256=$want`n"
    }
    Test-Case "review2: a replaced sidecar refuses the continuation and nothing is modified" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        [IO.File]::WriteAllText("$Sess.snapshot", "another regular file`n")
        $hs = (Get-FileHash $Sess).Hash; $hp = (Get-FileHash "$Sess.snapshot").Hash; Reset-Calls
        $r = Invoke-Sess
        Assert-Preflight $r; Assert-Has $r.Out "does not match the checksum"
        if ((Get-FileHash $Sess).Hash -ne $hs -or (Get-FileHash "$Sess.snapshot").Hash -ne $hp) { throw "a session file was modified" }
        Assert-NoLock
    }
    Test-Case "review2: a replaced sidecar refuses -CloseSession and nothing is deleted" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        [IO.File]::WriteAllText("$Sess.snapshot", "another regular file`n")
        $hs = (Get-FileHash $Sess).Hash; $hp = (Get-FileHash "$Sess.snapshot").Hash; Reset-Calls
        $r = Invoke-Impl @("-Repo", $Root, "-Session", $Sess, "-CloseSession")
        Assert-Preflight $r; Assert-Has $r.Out "does not match the checksum"; Assert-Has $r.Out "by hand"; Assert-HasNot $r.Out "closed path="
        if ((Get-FileHash $Sess).Hash -ne $hs -or (Get-FileHash "$Sess.snapshot").Hash -ne $hp) { throw "a session file was modified or removed" }
        Assert-NoLock
    }
    Test-Case "review2: -CloseSession with a matching sidecar still closes" {
        New-Repo
        $r = Invoke-Sess; Assert-Exit $r 0
        $env:FAKE_MODE = "file"; $env:FAKE_FILE = "second.txt"
        $r = Invoke-Sess; Assert-Exit $r 0
        $r = Invoke-Impl @("-Repo", $Root, "-Session", $Sess, "-CloseSession")
        Assert-Exit $r 0
        if ($r.Out.Trim() -ne "[CODEX_SESSION] closed path=$Sess") { throw $r.Out }
        if ((Test-Path $Sess) -or (Test-Path "$Sess.snapshot")) { throw "session files still there" }
        Assert-NoLock
    }
    Test-Case "review2: a lock changed during the run (extra content) is not removed" {
        New-Repo; $env:FAKE_MODE = "append"; $env:FAKE_TARGET = "$Sess.lock"; $env:FAKE_TEXT = "extra"
        $r = Invoke-Sess
        Assert-Exit $r 0; Assert-Has (Get-ErrFlat $r) "session lock was changed"
        if (-not (Test-Path -LiteralPath "$Sess.lock")) { throw "the changed lock was removed" }
    }
} finally {
    $env:TEMP = $OrigTemp
    $env:TMP = $OrigTmp
    $env:Path = $OrigPath
    Remove-Item Env:FAKE_MODE -ErrorAction SilentlyContinue
    Remove-Item Env:FAKE_DIR -ErrorAction SilentlyContinue
    foreach ($v in "FAKE_TARGET", "FAKE_TEXT", "FAKE_EXIT", "GIT_SHIM_TRIGGER", "FAKE_FILE", "FAKE_RMDIR", "GIT_FAIL_Z", "GIT_FAIL_HEAD") { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
    Remove-Item Env:CODEX_WRAPPER_CONFIG -ErrorAction SilentlyContinue
    Remove-Item $Base -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Passed: $script:Passed / $script:Total (skipped: $script:Skipped)"
if (($script:Passed + $script:Skipped) -ne $script:Total) { exit 1 }
exit 0
