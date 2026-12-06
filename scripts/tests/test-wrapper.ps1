# test-wrapper.ps1 - Tests for codex-wrapper.ps1
# Usage: powershell -ExecutionPolicy Bypass -File scripts/tests/test-wrapper.ps1

$ScriptDir = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$Wrapper = Join-Path (Join-Path $ScriptDir "scripts") "codex-wrapper.ps1"

$CodexWrapperConfigTestDir = Join-Path $env:TEMP ("codex_wrapper_test_conf_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $CodexWrapperConfigTestDir -Force | Out-Null
$env:CODEX_WRAPPER_CONFIG = Join-Path $CodexWrapperConfigTestDir "codex-wrapper.conf"

$passed = 0
$failed = 0
$skipped = 0
$total = 0

function Test-Case {
    param([string]$Name, [scriptblock]$Block)
    $script:total++
    Write-Host -NoNewline "  TEST: $Name ... "
    try {
        & $Block
        Write-Host "PASS" -ForegroundColor Green
        $script:passed++
    } catch {
        if ("$_" -like "SKIP:*") {
            Write-Host "$_" -ForegroundColor DarkYellow
            $script:skipped++
        } else {
            Write-Host "FAIL: $_" -ForegroundColor Red
            $script:failed++
        }
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message = "")
    if ($Expected -ne $Actual) {
        throw "Expected '$Expected' but got '$Actual'. $Message"
    }
}

# Helper: run wrapper with explicit string[] args (no Invoke-Expression).
# Pass arguments as an array so quoting survives the child process boundary.
function Invoke-Wrapper {
    param([string[]]$Arguments = @())
    $output = & powershell -ExecutionPolicy Bypass -NoProfile -File $Wrapper @Arguments 2>&1
    $code = $LASTEXITCODE
    return @{
        ExitCode = $code
        Output = ($output | Out-String).Trim()
    }
}

# Helper: same as Invoke-Wrapper but separates stdout/stderr.
function Invoke-WrapperSplit {
    param([string[]]$Arguments = @())
    $stderrFile = Join-Path $env:TEMP "test_wrapper_stderr_$(Get-Random).txt"
    try {
        $stdout = & powershell -ExecutionPolicy Bypass -NoProfile -File $Wrapper @Arguments 2> $stderrFile
        $code = $LASTEXITCODE
        $stderr = if (Test-Path $stderrFile) { Get-Content $stderrFile -Raw -ErrorAction SilentlyContinue } else { "" }
        return @{
            ExitCode = $code
            StdOut = ($stdout | Out-String)
            StdErr = ($stderr | Out-String)
        }
    } finally {
        Remove-Item $stderrFile -Force -ErrorAction SilentlyContinue
    }
}

# Pick a real model name for the cases that call the real codex with -Model.
# Priority: $env:CODEX_TEST_MODEL, else the first ^gpt-[0-9] name reported by this
# repo's list-codex-models.ps1. Returns $null (caller should SKIP) if none is found.
function Get-TestModel {
    if ($env:CODEX_TEST_MODEL) { return $env:CODEX_TEST_MODEL }
    try {
        $lister = Join-Path (Join-Path $ScriptDir "scripts") "list-codex-models.ps1"
        $list = & powershell -ExecutionPolicy Bypass -NoProfile -File $lister 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        $m = @($list | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^gpt-[0-9]' }) | Select-Object -First 1
        if ($m) { return $m }
    } catch { }
    return $null
}

function With-FakeCodex {
    param(
        [string]$ExitCodeToReturn,
        [string]$OutputContent = "fake codex output",
        [bool]$EmitStderrWarning = $false,
        [bool]$EchoStdout = $false,
        [int]$SleepSeconds = 0,
        [scriptblock]$Body
    )
    $shimDir = Join-Path $env:TEMP "codex_fake_$(Get-Random)"
    New-Item -ItemType Directory -Path $shimDir -Force | Out-Null
    try {
        # Build a .cmd that mimics codex enough for the wrapper:
        #   - parses -o <file> and writes $OutputContent to it
        #   - optionally writes a deprecation-style warning to stderr
        #   - exits with $ExitCodeToReturn
        $cmdLines = @(
            '@echo off',
            'setlocal enabledelayedexpansion',
            'set OUTFILE=',
            ':loop',
            'if "%~1"=="" goto done',
            'if "%~1"=="-o" (set OUTFILE=%~2 & shift & shift & goto loop)',
            'shift',
            'goto loop',
            ':done',
            ('if not "%OUTFILE%"=="" echo ' + $OutputContent + ' > "%OUTFILE%"')
        )
        if ($EchoStdout) {
            # Real codex also prints its final message on stdout (issue #51).
            $cmdLines += ('echo ' + $OutputContent)
        }
        if ($SleepSeconds -gt 0) {
            # Simulate a hung codex: keep running after the partial stdout above.
            $cmdLines += ('ping -n ' + ($SleepSeconds + 1) + ' 127.0.0.1 >nul')
        }
        if ($EmitStderrWarning) {
            $cmdLines += 'echo deprecated: fake warning 1>&2'
        }
        $cmdLines += ('exit /b ' + $ExitCodeToReturn)
        Set-Content -Path (Join-Path $shimDir "codex.cmd") -Value $cmdLines -Encoding ASCII

        $origPath = $env:Path
        try {
            $env:Path = "$shimDir;$origPath"
            & $Body
        } finally {
            $env:Path = $origPath
        }
    } finally {
        Remove-Item $shimDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ""
Write-Host "=== codex-wrapper.ps1 Tests ===" -ForegroundColor Cyan
Write-Host ""

# --------------------------------------------------
Write-Host "[Group 1: Input Validation]" -ForegroundColor Yellow

Test-Case "Exits with error when no prompt given" {
    $r = Invoke-Wrapper @()
    Assert-Equal 1 $r.ExitCode "Should exit with code 1"
}

Test-Case "Exits with error when empty prompt given" {
    $r = Invoke-Wrapper @("-Prompt", "")
    Assert-Equal 1 $r.ExitCode "Should exit with code 1 for empty prompt"
}

# --------------------------------------------------
Write-Host ""
Write-Host "[Group 2: Codex CLI Invocation]" -ForegroundColor Yellow

Test-Case "Returns output from codex exec" {
    $r = Invoke-Wrapper @("-Prompt", "What is 1+1? Answer with just the number.")
    Assert-Equal 0 $r.ExitCode "Should exit with code 0, got output: $($r.Output)"
    if ($r.Output.Length -eq 0) {
        throw "Output should not be empty"
    }
}

Test-Case "Supports custom model flag" {
    $testModel = Get-TestModel
    if (-not $testModel) { throw "SKIP: no model available (set CODEX_TEST_MODEL or make list-codex-models return a gpt-N name)" }
    Write-Host -NoNewline "(model: $testModel) "
    $r = Invoke-Wrapper @("-Prompt", "Say OK", "-Model", $testModel)
    Assert-Equal 0 $r.ExitCode "Should exit with code 0 with explicit model, output: $($r.Output)"
}

# --------------------------------------------------
Write-Host ""
Write-Host "[Group 3: Output Handling]" -ForegroundColor Yellow

Test-Case "Output file is cleaned up after use" {
    $r = Invoke-Wrapper @("-Prompt", "Say hello")
    $tempFiles = Get-ChildItem $env:TEMP -Filter "codex_out_*" -ErrorAction SilentlyContinue
    if ($tempFiles) {
        throw "Temp files should be cleaned up, found: $($tempFiles.Name -join ', ')"
    }
}

Test-Case "Stderr noise is suppressed from output" {
    $r = Invoke-Wrapper @("-Prompt", "Say OK")
    if ($r.Output -match "deprecated:|ERROR:.*websocket|OpenAI Codex v") {
        throw "Codex stderr noise should not appear in output"
    }
}

Test-Case "Error files are cleaned up after use" {
    $r = Invoke-Wrapper @("-Prompt", "Say hello")
    $errFiles = Get-ChildItem $env:TEMP -Filter "codex_err_*" -ErrorAction SilentlyContinue
    if ($errFiles) {
        throw "Error temp files should be cleaned up, found: $($errFiles.Name -join ', ')"
    }
}

# --------------------------------------------------
Write-Host ""
Write-Host "[Group 4: Injection Prevention]" -ForegroundColor Yellow

Test-Case "Prompt starting with dash does not break codex" {
    $r = Invoke-Wrapper @("-Prompt", "-v --help")
    if ($r.Output -match "unexpected argument|unrecognized option") {
        throw "Prompt treated as option: $($r.Output)"
    }
}

# --------------------------------------------------
Write-Host ""
Write-Host "[Group 4a: Model resolution & config file]" -ForegroundColor Yellow

$ConfPath = $env:CODEX_WRAPPER_CONFIG

Test-Case "-SetModel writes config and exits 0" {
    if (Test-Path $script:ConfPath) { Remove-Item $script:ConfPath -Force }
    $r = Invoke-Wrapper @("-SetModel", "test-model-x")
    if ($r.ExitCode -ne 0) { throw "Expected exit 0, got $($r.ExitCode). Output: $($r.Output)" }
    if (-not (Test-Path $script:ConfPath)) { throw "Config file was not written" }
    $content = Get-Content $script:ConfPath -Raw
    if ($content -notmatch '(?m)^model=test-model-x\s*$') {
        throw "Config does not contain expected model= line. Content: $content"
    }
}

Test-Case "-SetModel rejects unsafe characters" {
    $r = Invoke-Wrapper @("-SetModel", "foo; rm -rf /")
    if ($r.ExitCode -ne 1) { throw "Expected exit 1, got $($r.ExitCode)" }
}

Test-Case "-Model rejects unsafe characters too" {
    $r = Invoke-Wrapper @("-Prompt", "Say OK", "-Model", "foo`nMODEL: spoof")
    if ($r.ExitCode -ne 1) { throw "Expected exit 1 for unsafe -Model, got $($r.ExitCode). Output: $($r.Output)" }
}

Test-Case "Config with unsafe model is rejected on read" {
    # The parser only ever reads the first model= line, so a newline-injected
    # value would still parse cleanly. Use a same-line unsafe value (semicolon
    # + space) to actually exercise validation of the conf-sourced model.
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($script:ConfPath, "model=foo bar; rm -rf /`n", $utf8NoBom)
    $r = Invoke-Wrapper @("-Prompt", "Say OK")
    if ($r.ExitCode -ne 1) {
        throw "Expected exit 1 for tampered conf, got $($r.ExitCode). Output: $($r.Output)"
    }
    if (Test-Path $script:ConfPath) { Remove-Item $script:ConfPath -Force }
}

Test-Case "Comment-only conf does not crash --show-model" {
    # Regression for codex's review: an awk/grep no-match used to kill the
    # whole script under set -euo pipefail. PS doesn't have that exact bug,
    # but symmetry across platforms is worth pinning down.
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($script:ConfPath, "# nothing useful here`n", $utf8NoBom)
    $r = Invoke-Wrapper @("-ShowModel")
    if ($r.ExitCode -ne 0) {
        throw "Expected exit 0 with comment-only conf, got $($r.ExitCode). Output: $($r.Output)"
    }
    if ($r.Output -notmatch 'model=\(unset') {
        throw "Expected unset state for comment-only conf, got: $($r.Output)"
    }
    if (Test-Path $script:ConfPath) { Remove-Item $script:ConfPath -Force }
}

Test-Case "Prompt starting with -- is accepted (not treated as missing value)" {
    # Regression: require_value used to reject any value starting with "--",
    # breaking prompts like "--help" which are perfectly legal to send to codex.
    $r = Invoke-Wrapper @("-Prompt", "--help")
    # We don't care what codex itself says; we only care that the wrapper
    # didn't bail out with a "requires a value" error before invoking codex.
    if ($r.Output -match "requires a value") {
        throw "Wrapper rejected -- prefixed prompt as missing value: $($r.Output)"
    }
}

Test-Case "-ShowModel reports config source after set" {
    $null = Invoke-Wrapper @("-SetModel", "test-model-x")
    $r = Invoke-Wrapper @("-ShowModel")
    if ($r.ExitCode -ne 0) { throw "Expected exit 0, got $($r.ExitCode)" }
    if ($r.Output -notmatch 'model=test-model-x.*source: config') {
        throw "Expected config source, got: $($r.Output)"
    }
}

Test-Case "-ShowModel reports cli source when -Model also passed" {
    $r = Invoke-Wrapper @("-Model", "gpt-X", "-ShowModel")
    if ($r.Output -notmatch 'model=gpt-X.*source: cli') {
        throw "Expected cli source, got: $($r.Output)"
    }
}

Test-Case "-ShowModel reports env source when env set and no -Model" {
    if (Test-Path $script:ConfPath) { Remove-Item $script:ConfPath -Force }
    $env:CODEX_WRAPPER_MODEL = "gpt-env"
    try {
        $r = Invoke-Wrapper @("-ShowModel")
        if ($r.Output -notmatch 'model=gpt-env.*source: env') {
            throw "Expected env source, got: $($r.Output)"
        }
    } finally {
        Remove-Item Env:CODEX_WRAPPER_MODEL -ErrorAction SilentlyContinue
    }
}

Test-Case "-ShowModel reports unset when no config and no env" {
    if (Test-Path $script:ConfPath) { Remove-Item $script:ConfPath -Force }
    Remove-Item Env:CODEX_WRAPPER_MODEL -ErrorAction SilentlyContinue
    $r = Invoke-Wrapper @("-ShowModel")
    if ($r.Output -notmatch 'model=\(unset') {
        throw "Expected unset state, got: $($r.Output)"
    }
}

# Clean up config so next group runs from a known state.
if (Test-Path $script:ConfPath) { Remove-Item $script:ConfPath -Force }

# --------------------------------------------------
Write-Host ""
Write-Host "[Group 4b: Model announcement on stderr]" -ForegroundColor Yellow

Test-Case "Emits MODEL: line on stderr when -Model is given" {
    With-FakeCodex -ExitCodeToReturn 0 -Body {
        $r = Invoke-WrapperSplit @("-Prompt", "Say OK", "-Model", "test-model-x")
        # PowerShell's 2> redirection prefixes the line with "powershell.exe :" wrapping,
        # so match the MODEL token anywhere in stderr rather than requiring a clean line start.
        if ($r.StdErr -notmatch 'MODEL:\s*test-model-x') {
            throw "Expected 'MODEL: test-model-x' on stderr, got: $($r.StdErr)"
        }
    }
}

Test-Case "Does NOT emit MODEL: line on stderr when nothing resolves" {
    if (Test-Path $script:ConfPath) { Remove-Item $script:ConfPath -Force }
    Remove-Item Env:CODEX_WRAPPER_MODEL -ErrorAction SilentlyContinue
    $r = Invoke-WrapperSplit @("-Prompt", "Say OK")
    # Match the token anywhere; the wrapper must stay completely silent on
    # model when there is nothing to announce.
    if ($r.StdErr -match 'MODEL:\s*\S') {
        throw "Should not announce a model when nothing resolves, but got: $($r.StdErr)"
    }
}

# --------------------------------------------------
Write-Host ""
Write-Host "[Group 4c: Exit code propagation via fake codex shim]" -ForegroundColor Yellow

# These tests stub `codex` with a script we control so we can prove the wrapper
# propagates the child's exit code regardless of what the real codex would do.
# A throwaway directory is prepended to PATH; the shim there shadows the real
# codex binary for the duration of the test.


Test-Case "Wrapper exit code matches fake codex exit 0" {
    With-FakeCodex -ExitCodeToReturn 0 -Body {
        $r = Invoke-Wrapper @("-Prompt", "anything")
        if ($r.ExitCode -ne 0) {
            throw "Expected exit 0, got $($r.ExitCode). Output: $($r.Output)"
        }
    }
}

Test-Case "Wrapper exit code matches fake codex exit 42" {
    With-FakeCodex -ExitCodeToReturn 42 -Body {
        $r = Invoke-Wrapper @("-Prompt", "anything")
        if ($r.ExitCode -ne 42) {
            throw "Expected exit 42, got $($r.ExitCode). Output: $($r.Output)"
        }
    }
}

Test-Case "Answer appears once on stdout when codex also prints it on stdout (issue #51)" {
    With-FakeCodex -ExitCodeToReturn 0 -OutputContent "DUP_ANSWER" -EchoStdout $true -Body {
        $r = Invoke-WrapperSplit @("-Prompt", "anything")
        if ($r.ExitCode -ne 0) { throw "Expected exit 0, got $($r.ExitCode)" }
        $lines = @(($r.StdOut -split "`r?`n") | Where-Object { $_.Trim() })
        if ($lines.Count -ne 1 -or $lines[0].Trim() -ne "DUP_ANSWER") {
            throw "Expected exactly one DUP_ANSWER line, got: $($lines -join ' | ')"
        }
    }
}

Test-Case "Codex stdout is replayed on stderr when codex fails (issue #51)" {
    With-FakeCodex -ExitCodeToReturn 5 -OutputContent "DUP_ANSWER" -EchoStdout $true -Body {
        $r = Invoke-WrapperSplit @("-Prompt", "anything")
        if ($r.ExitCode -ne 5) { throw "Expected exit 5, got $($r.ExitCode)" }
        if ($r.StdErr -notmatch "Codex stdout:" -or $r.StdErr -notmatch "DUP_ANSWER") {
            throw "stderr missing replay: $($r.StdErr)"
        }
    }
}

Test-Case "Timeout: partial codex stdout is replayed on stderr (issue #51)" {
    With-FakeCodex -ExitCodeToReturn 0 -OutputContent "PARTIAL_OUT" -EchoStdout $true -SleepSeconds 30 -Body {
        $r = Invoke-WrapperSplit @("-Prompt", "anything", "-Timeout", "2")
        if ($r.ExitCode -ne 2) { throw "Expected exit 2, got $($r.ExitCode). stdout: $($r.StdOut) stderr: $($r.StdErr)" }
        if ($r.StdOut -notmatch '\[CODEX_WRAPPER_ERROR\]') { throw "sentinel missing on stdout: $($r.StdOut)" }
        if ($r.StdErr -notmatch "Codex stdout:" -or $r.StdErr -notmatch "PARTIAL_OUT") {
            throw "stderr missing partial stdout: $($r.StdErr)"
        }
    }
}

Test-Case "Wrapper still exits 0 when codex prints stderr noise + exits 0" {
    With-FakeCodex -ExitCodeToReturn 0 -EmitStderrWarning $true -Body {
        $r = Invoke-Wrapper @("-Prompt", "anything")
        if ($r.ExitCode -ne 0) {
            throw "Expected exit 0 (stderr noise should not corrupt exit), got $($r.ExitCode). Output: $($r.Output)"
        }
    }
}

# --------------------------------------------------
Write-Host ""
Write-Host "[Group 4d: ASCII workdir enforcement]" -ForegroundColor Yellow

Test-Case "-WorkDir with non-ASCII path is rejected" {
    $r = Invoke-Wrapper @("-Prompt", "Say OK", "-WorkDir", "C:\tmp\日本語")
    if ($r.ExitCode -ne 1) {
        throw "Expected exit 1 for non-ASCII -WorkDir, got $($r.ExitCode). Output: $($r.Output)"
    }
    if ($r.Output -notmatch "ASCII") {
        throw "Expected ASCII error message, got: $($r.Output)"
    }
}

Test-Case "-WorkDir with non-existent ASCII path is rejected" {
    $r = Invoke-Wrapper @("-Prompt", "Say OK", "-WorkDir", "C:\tmp\definitely-does-not-exist-xyz")
    if ($r.ExitCode -ne 1) {
        throw "Expected exit 1 for non-existent -WorkDir, got $($r.ExitCode). Output: $($r.Output)"
    }
}

# --------------------------------------------------
Write-Host ""
Write-Host "[Group 4e: UTF-8 console encoding (regression for #12)]" -ForegroundColor Yellow

Test-Case "Wrapper pins console output encoding to UTF-8" {
    # Probe the wrapper's encoding by asking PowerShell to print encoding state
    # right after dot-sourcing the wrapper. We can't dot-source directly (it
    # would try to run codex), so we extract the two encoding lines and verify
    # they exist verbatim in the file.
    $body = Get-Content $Wrapper -Encoding UTF8 -Raw
    if ($body -notmatch '\[Console\]::OutputEncoding\s*=\s*\[System\.Text\.Encoding\]::UTF8') {
        throw "Wrapper does not force [Console]::OutputEncoding to UTF-8 — issue #12 fix missing"
    }
    if ($body -notmatch '\$OutputEncoding\s*=\s*\[System\.Text\.Encoding\]::UTF8') {
        throw "Wrapper does not force `$OutputEncoding to UTF-8 — issue #12 fix missing"
    }
}

# --------------------------------------------------
Write-Host ""
Write-Host "[Group 4f: Recording shim — sandbox/cd/argv quoting (issues #11, #18)]" -ForegroundColor Yellow

# Build a fake codex.cmd whose only job is to dump argv + stdin to inspection
# files and write a non-empty marker into the -o file (so the wrapper does not
# treat the run as empty-output failure). We point Codex resolution at this
# shim by prepending its directory to PATH for the child PowerShell.
function New-RecordingShim {
    $dir = Join-Path $env:TEMP "codex_rec_ps_$(Get-Random)"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $argvPath = Join-Path $dir "argv.txt"
    $stdinPath = Join-Path $dir "stdin.bin"
    $ps1Path = Join-Path $dir "codex-shim.ps1"
    $cmdPath = Join-Path $dir "codex.cmd"
    # Use a PS shim for the actual recording (real arg parsing, real stdin
    # read) and a thin .cmd that forwards to it. The wrapper resolves
    # `Get-Command codex` → its .cmd preferentially, so the .cmd is what it
    # spawns; the .cmd then invokes the PS shim with `%*` for argv-pass
    # through and pipes stdin through.
    $shimBody = @"
# NOTE: deliberately no param() block. PS would otherwise see -o / -s on the
# command line and complain about ambiguous bindings to -OutVariable / etc.
# `\`$args` is the raw verbatim argv as PS received it.
`$argvPath  = '$argvPath'
`$stdinPath = '$stdinPath'
`$args | Out-File -FilePath `$argvPath -Encoding UTF8
`$inStream = [Console]::OpenStandardInput()
`$ms = New-Object System.IO.MemoryStream
`$buf = New-Object byte[] 4096
while (`$true) {
    `$n = `$inStream.Read(`$buf, 0, `$buf.Length)
    if (`$n -le 0) { break }
    `$ms.Write(`$buf, 0, `$n)
}
[System.IO.File]::WriteAllBytes(`$stdinPath, `$ms.ToArray())
if (`$env:CODEX_TEST_REMOVE_SOURCE) {
    Remove-Item -LiteralPath `$env:CODEX_TEST_REMOVE_SOURCE -Force -ErrorAction SilentlyContinue
}
if (`$env:CODEX_TEST_SLEEP_SECONDS) {
    Start-Sleep -Seconds ([int]`$env:CODEX_TEST_SLEEP_SECONDS)
}
# Extract -o <file> from argv and write a marker so the wrapper doesn't treat
# the run as empty-output failure.
`$outFile = `$null
for (`$i = 0; `$i -lt `$args.Count; `$i++) {
    if (`$args[`$i] -eq '-o' -and `$i + 1 -lt `$args.Count) { `$outFile = `$args[`$i + 1] }
    if (`$args[`$i] -eq '-i' -and `$i + 1 -lt `$args.Count) {
        `$parent = Split-Path `$args[`$i + 1] -Parent
        if (Test-Path (Join-Path `$parent "manifest.json")) {
            Copy-Item (Join-Path `$parent "manifest.json") (Join-Path '$dir' "manifest.json") -ErrorAction SilentlyContinue
        }
    }
}
if (`$outFile) { Set-Content -Path `$outFile -Value 'rec codex output' -Encoding UTF8 }
exit 0
"@
    Set-Content -Path $ps1Path -Value $shimBody -Encoding UTF8
    # The .cmd shim invokes the PS recorder by passing `& 'shim.ps1' $args`
    # via -Command, then using `-- %*` to deliver cmd's raw argv. This keeps
    # PS's parameter-binding off our argv (so -o / -s do not bind to
    # -OutVariable / etc) while preserving the original argument boundaries.
    $batch = "@echo off`r`npowershell -ExecutionPolicy Bypass -NoProfile -Command `"& '$ps1Path' `$args`" -- %*`r`n"
    [System.IO.File]::WriteAllText($cmdPath, $batch)
    return @{ Dir = $dir; ArgvPath = $argvPath; StdinPath = $stdinPath }
}

function Remove-RecordingShim {
    param($Shim)
    if ($Shim -and (Test-Path $Shim.Dir)) {
        Remove-Item $Shim.Dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-WrapperWithShim {
    param([hashtable]$Shim, [string[]]$Arguments = @())
    # Stack the shim dir at the front of PATH for the child PS process only.
    $oldPath = $env:Path
    try {
        $env:Path = "$($Shim.Dir);$env:Path"
        $output = & powershell -ExecutionPolicy Bypass -NoProfile -File $Wrapper @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $env:Path = $oldPath
    }
    return @{ ExitCode = $code; Output = ($output | Out-String).Trim() }
}

Test-Case "Context arrives on stdin, not in argv" {
    $shim = New-RecordingShim
    try {
        $payload = "UNIQUE_PS_CTX_$(Get-Random)"
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "hi", "-Context", $payload)
        if ($r.ExitCode -ne 0) { throw "wrapper exited $($r.ExitCode): $($r.Output)" }
        $argv = Get-Content $shim.ArgvPath -Raw -Encoding UTF8
        $stdin = Get-Content $shim.StdinPath -Raw -Encoding UTF8
        if ($argv -match [regex]::Escape($payload)) {
            throw "Context leaked into argv: $argv"
        }
        if ($stdin -notmatch [regex]::Escape($payload)) {
            throw "Context did not arrive on stdin. argv='$argv' stdin='$stdin'"
        }
    } finally { Remove-RecordingShim $shim }
}

Test-Case "No context => stdin is empty" {
    $shim = New-RecordingShim
    try {
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "hi")
        if ($r.ExitCode -ne 0) { throw "wrapper exited $($r.ExitCode): $($r.Output)" }
        $stdinBytes = (Get-Item $shim.StdinPath).Length
        if ($stdinBytes -ne 0) {
            throw "Expected empty stdin, got $stdinBytes bytes"
        }
    } finally { Remove-RecordingShim $shim }
}

Test-Case "Context on stdin has no leading BOM" {
    $shim = New-RecordingShim
    try {
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "hi", "-Context", "BOM_PROBE_CONTEXT")
        if ($r.ExitCode -ne 0) { throw "wrapper exited $($r.ExitCode): $($r.Output)" }
        $bytes = [IO.File]::ReadAllBytes($shim.StdinPath)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            throw "stdin starts with a UTF-8 BOM"
        }
        if ([Text.Encoding]::UTF8.GetString($bytes) -ne "BOM_PROBE_CONTEXT") {
            throw "unexpected stdin: $([Text.Encoding]::UTF8.GetString($bytes))"
        }
    } finally { Remove-RecordingShim $shim }
}

Test-Case "-SandboxMode read-only is the default on argv" {
    $shim = New-RecordingShim
    try {
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "hi")
        if ($r.ExitCode -ne 0) { throw "wrapper exited $($r.ExitCode): $($r.Output)" }
        $argv = Get-Content $shim.ArgvPath -Raw -Encoding UTF8
        if ($argv -notmatch '-s') { throw "argv missing -s flag: $argv" }
        if ($argv -notmatch 'read-only') { throw "argv missing read-only: $argv" }
    } finally { Remove-RecordingShim $shim }
}

Test-Case "-SandboxMode workspace-write is passed through" {
    $shim = New-RecordingShim
    try {
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "hi", "-SandboxMode", "workspace-write")
        if ($r.ExitCode -ne 0) { throw "wrapper exited $($r.ExitCode): $($r.Output)" }
        $argv = Get-Content $shim.ArgvPath -Raw -Encoding UTF8
        if ($argv -notmatch 'workspace-write') { throw "argv missing workspace-write: $argv" }
    } finally { Remove-RecordingShim $shim }
}

Test-Case "-SandboxMode rejects bogus value" {
    $r = Invoke-Wrapper @("-Prompt", "hi", "-SandboxMode", "bogus-mode")
    if ($r.ExitCode -eq 0) {
        throw "Expected non-zero exit on bogus -SandboxMode, got 0 with output: $($r.Output)"
    }
}

Test-Case "-Cd is accepted as an alias for -WorkDir" {
    $shim = New-RecordingShim
    try {
        $aliasDir = Join-Path $env:TEMP "cd_alias_$(Get-Random)"
        New-Item -ItemType Directory -Path $aliasDir -Force | Out-Null
        try {
            $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "hi", "-Cd", $aliasDir)
            if ($r.ExitCode -ne 0) { throw "wrapper exited $($r.ExitCode): $($r.Output)" }
            $argv = Get-Content $shim.ArgvPath -Raw -Encoding UTF8
            if ($argv -notmatch [regex]::Escape($aliasDir)) {
                throw "argv missing -Cd directory '$aliasDir': $argv"
            }
        } finally { Remove-Item $aliasDir -Recurse -Force -ErrorAction SilentlyContinue }
    } finally { Remove-RecordingShim $shim }
}

Test-Case "-Cd and -WorkDir together is an error (no silent precedence)" {
    $tmpDir = Join-Path $env:TEMP "cd_dup_$(Get-Random)"
    New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
    try {
        $r = Invoke-Wrapper @("-Prompt", "hi", "-Cd", $tmpDir, "-WorkDir", $tmpDir)
        if ($r.ExitCode -eq 0) {
            throw "Expected non-zero exit when both -Cd and -WorkDir given, got 0: $($r.Output)"
        }
        if ($r.Output -notmatch 'Cd' -or $r.Output -notmatch 'WorkDir') {
            throw "Expected error message mentioning Cd and WorkDir, got: $($r.Output)"
        }
    } finally { Remove-Item $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case "argv quoting survives trailing backslash on -Cd (issue #11)" {
    # The case that broke the old simple-quote implementation: a path ending in
    # one or more backslashes inside a quoted token gets eaten by the
    # de-quoter, splitting argv. We can't easily test "did codex receive the
    # right path" without a real shim that prints %~1-style decomposition, but
    # we *can* test that the wrapper itself does not crash on this input and
    # that the trailing-backslash directory appears in the recorded argv.
    $shim = New-RecordingShim
    try {
        $trailDir = Join-Path $env:TEMP "trail_bs_$(Get-Random)"
        New-Item -ItemType Directory -Path $trailDir -Force | Out-Null
        # Append a trailing backslash to the path we pass to -Cd.
        $trailDirWithSlash = "$trailDir\"
        try {
            $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "hi", "-Cd", $trailDirWithSlash)
            if ($r.ExitCode -ne 0) { throw "wrapper exited $($r.ExitCode): $($r.Output)" }
            $argv = Get-Content $shim.ArgvPath -Raw -Encoding UTF8
            if ($argv -notmatch [regex]::Escape($trailDir)) {
                throw "argv missing trailing-backslash dir '$trailDir': $argv"
            }
        } finally { Remove-Item $trailDir -Recurse -Force -ErrorAction SilentlyContinue }
    } finally { Remove-RecordingShim $shim }
}

Test-Case "Convert-ArgumentToCommandLine handles CommandLineToArgvW edge cases" {
    # Unit-test the quoting function. Extract the function definition from the
    # wrapper source by reading lines from `function Convert-ArgumentToCommandLine`
    # to its closing `}`, then evaluate that body inside this PS session so the
    # function is in scope locally without spawning a child or modifying the
    # wrapper file.
    $body = Get-Content $Wrapper -Encoding UTF8
    $startIdx = -1; $endIdx = -1; $depth = 0
    for ($i = 0; $i -lt $body.Count; $i++) {
        if ($startIdx -lt 0 -and $body[$i] -match '^function\s+Convert-ArgumentToCommandLine\b') {
            $startIdx = $i
            $depth = 0
        }
        if ($startIdx -ge 0) {
            $depth += ([regex]::Matches($body[$i], '\{')).Count
            $depth -= ([regex]::Matches($body[$i], '\}')).Count
            if ($depth -eq 0 -and $i -ge $startIdx -and $body[$i] -match '\}') {
                $endIdx = $i; break
            }
        }
    }
    if ($startIdx -lt 0 -or $endIdx -lt 0) {
        throw "Could not locate Convert-ArgumentToCommandLine in wrapper"
    }
    $defText = ($body[$startIdx..$endIdx] -join "`n")
    Invoke-Expression $defText

    $cases = @(
        @{ In = 'plain';                  Expected = 'plain' }
        @{ In = '';                       Expected = '""' }
        @{ In = 'with space';             Expected = '"with space"' }
        @{ In = 'has"quote';              Expected = '"has\"quote"' }
        @{ In = 'ends\';                  Expected = 'ends\' }
        @{ In = 'C:\path with space\';    Expected = '"C:\path with space\\"' }
        @{ In = 'a\\"b';                  Expected = '"a\\\\\"b"' }
        # Additional cases from Codex review:
        @{ In = 'a\b';                    Expected = 'a\b' }           # no ws/quote: no wrap
        @{ In = 'a\b\';                   Expected = 'a\b\' }          # trailing backslash but no ws/quote
        @{ In = 'a\b c\';                 Expected = '"a\b c\\"' }     # ws → wrap, trailing \ doubled
        @{ In = "line1`nline2";           Expected = "`"line1`nline2`"" }  # newline is whitespace
        @{ In = "tab`there";              Expected = "`"tab`there`"" }     # tab is whitespace
    )
    $fails = @()
    foreach ($c in $cases) {
        $got = Convert-ArgumentToCommandLine -Argument $c.In
        if ($got -ne $c.Expected) {
            $fails += "in='$($c.In)' expected='$($c.Expected)' got='$got'"
        }
    }
    if ($fails.Count -gt 0) {
        throw "Quoting cases failed:`n  " + ($fails -join "`n  ")
    }
}

# --------------------------------------------------
Write-Host ""
Write-Host "[Group 4g: Error sentinel for skill-side failure detection]" -ForegroundColor Yellow

# Skills run the wrapper as a bare single command (no $() capture, no 2>file)
# under Claude Code's permit umbrella. Without a sentinel, a wrapper failure
# can be misread by the skill as "Codex's answer". Every failure path must
# put [CODEX_WRAPPER_ERROR] on stdout — the umbrella stream the skill sees.

$Sentinel = '\[CODEX_WRAPPER_ERROR\]'

Test-Case "Sentinel: missing -Prompt → stdout sentinel" {
    $r = Invoke-Wrapper @()
    if ($r.ExitCode -eq 0) { throw "expected non-zero exit, got 0" }
    if ($r.Output -notmatch $Sentinel) {
        throw "stdout did not contain sentinel. Output: $($r.Output)"
    }
}

Test-Case "Sentinel: bogus -SandboxMode → stdout sentinel (not PS ValidateSet error)" {
    # ValidateSet would fail before the script body runs and emit a PS-level
    # error with no sentinel. We removed ValidateSet for that reason; this
    # test guards against regressing it.
    $r = Invoke-Wrapper @("-Prompt", "hi", "-SandboxMode", "bogus")
    if ($r.ExitCode -eq 0) { throw "expected non-zero exit, got 0" }
    if ($r.Output -notmatch $Sentinel) {
        throw "stdout did not contain sentinel. Output: $($r.Output)"
    }
    if ($r.Output -match 'ValidateSet') {
        throw "Output mentions ValidateSet — PS-level validation re-introduced? Output: $($r.Output)"
    }
}

Test-Case "Sentinel: unsafe -Model → stdout sentinel" {
    $r = Invoke-Wrapper @("-Prompt", "hi", "-Model", "evil`nMODEL: spoof")
    if ($r.ExitCode -eq 0) { throw "expected non-zero exit, got 0" }
    if ($r.Output -notmatch $Sentinel) {
        throw "stdout did not contain sentinel. Output: $($r.Output)"
    }
}

Test-Case "Sentinel: -Cd + -WorkDir together → stdout sentinel" {
    $tmpDir = Join-Path $env:TEMP "sentinel_dup_$(Get-Random)"
    New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
    try {
        $r = Invoke-Wrapper @("-Prompt", "hi", "-Cd", $tmpDir, "-WorkDir", $tmpDir)
        if ($r.ExitCode -eq 0) { throw "expected non-zero exit, got 0" }
        if ($r.Output -notmatch $Sentinel) {
            throw "stdout did not contain sentinel. Output: $($r.Output)"
        }
    } finally { Remove-Item $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Case "Sentinel: success path does NOT contain sentinel" {
    # Use the recording shim so we don't need a real codex (and we don't want
    # to wait for a real network round-trip in a unit test).
    $shim = New-RecordingShim
    try {
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "hi")
        if ($r.ExitCode -ne 0) { throw "expected exit 0, got $($r.ExitCode)" }
        if ($r.Output -match $Sentinel) {
            throw "stdout unexpectedly contained sentinel on success path. Output: $($r.Output)"
        }
    } finally { Remove-RecordingShim $shim }
}

Write-Host ""
Write-Host "[Group 4h: Image attachments]" -ForegroundColor Yellow

Test-Case "Multiple PNG/JPEG attachments preserve order and clean staging" {
    $shim = New-RecordingShim
    $mediaRoot = Join-Path $env:TEMP "codex_media_test_$(Get-Random)"
    New-Item -ItemType Directory -Path $mediaRoot | Out-Null
    $png = Join-Path $mediaRoot "画像, one.bin"
    $jpg = Join-Path $mediaRoot "two image.dat"
    [IO.File]::WriteAllBytes($png, [byte[]](0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a))
    [IO.File]::WriteAllBytes($jpg, [byte[]](0xff,0xd8,0xff,0xe0))
    try {
        $list = Join-Path $mediaRoot "attachments.txt"
        [IO.File]::WriteAllLines($list, [string[]]@($png,$jpg), (New-Object Text.UTF8Encoding($false)))
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "inspect", "-AttachmentList", $list)
        if ($r.ExitCode -ne 0) { throw "wrapper exited $($r.ExitCode): $($r.Output)" }
        if ($r.Output -notmatch 'MEDIA:.*manifest=' -or $r.Output -notmatch 'MEDIA_ITEM:.*original_name=.*staged_path=') {
            throw "media diagnostics are incomplete: $($r.Output)"
        }
        $argv = @(Get-Content $shim.ArgvPath -Encoding UTF8)
        $imageIndexes = @(0..($argv.Count - 1) | Where-Object { $argv[$_] -eq "-i" })
        if ($imageIndexes.Count -ne 2) { throw "expected two -i flags: $($argv -join '|')" }
        $first = $argv[$imageIndexes[0] + 1]; $second = $argv[$imageIndexes[1] + 1]
        if (-not $first.EndsWith("image-001.png") -or -not $second.EndsWith("image-002.jpg")) { throw "order/type mismatch: $first $second" }
        if ((Test-Path $first) -or (Test-Path $second)) { throw "staging leaked" }

        # Verify manifest.json
        $manifestPath = Join-Path $shim.Dir "manifest.json"
        if (-not (Test-Path $manifestPath)) { throw "manifest.json was not generated" }
        $json = Get-Content -Raw -LiteralPath $manifestPath -Encoding UTF8 | ConvertFrom-Json
        if ($json.Count -ne 2) { throw "manifest item count mismatch: $($json.Count)" }
        if ($json[0].order -ne 1 -or $json[0].original_name -ne "画像, one.bin" -or $json[0].mime -ne "image/png") { throw "manifest item 0 mismatch" }
        if ($json[1].order -ne 2 -or $json[1].original_name -ne "two image.dat" -or $json[1].mime -ne "image/jpeg") { throw "manifest item 1 mismatch" }
    } finally {
        Remove-RecordingShim $shim
        Remove-Item $mediaRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case "Attachment list accepts UTF-8 BOM and CRLF" {
    $shim = New-RecordingShim
    $root = Join-Path $env:TEMP "codex_media_list_crlf_$(Get-Random)"
    New-Item -ItemType Directory -Path $root | Out-Null
    try {
        $png1 = Join-Path $root "first image.png"
        $png2 = Join-Path $root "second image.png"
        $list = Join-Path $root "attachments.txt"
        [IO.File]::WriteAllBytes($png1, [byte[]](0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a))
        [IO.File]::WriteAllBytes($png2, [byte[]](0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a))
        [IO.File]::WriteAllText($list, "$png1`r`n$png2`r`n", (New-Object Text.UTF8Encoding($true)))
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "inspect", "-AttachmentList", $list)
        $argv = @(Get-Content $shim.ArgvPath -Encoding UTF8)
        if ($r.ExitCode -ne 0 -or @($argv | Where-Object { $_ -eq "-i" }).Count -ne 2) { throw $r.Output }
    } finally {
        Remove-RecordingShim $shim
        Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case "Attachment list accepts LF without BOM" {
    $shim = New-RecordingShim
    $root = Join-Path $env:TEMP "codex_media_list_lf_$(Get-Random)"
    New-Item -ItemType Directory -Path $root | Out-Null
    try {
        $png1 = Join-Path $root "first.png"
        $png2 = Join-Path $root "second.png"
        $list = Join-Path $root "attachments.txt"
        [IO.File]::WriteAllBytes($png1, [byte[]](0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a))
        [IO.File]::WriteAllBytes($png2, [byte[]](0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a))
        [IO.File]::WriteAllText($list, "$png1`n$png2`n", (New-Object Text.UTF8Encoding($false)))
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "inspect", "-AttachmentList", $list)
        $argv = @(Get-Content $shim.ArgvPath -Encoding UTF8)
        if ($r.ExitCode -ne 0 -or @($argv | Where-Object { $_ -eq "-i" }).Count -ne 2) { throw $r.Output }
    } finally {
        Remove-RecordingShim $shim
        Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case "Attachment list ignores whitespace-only lines" {
    $shim = New-RecordingShim
    $root = Join-Path $env:TEMP "codex_media_list_space_$(Get-Random)"
    New-Item -ItemType Directory -Path $root | Out-Null
    try {
        $png = Join-Path $root "only.png"
        $list = Join-Path $root "attachments.txt"
        [IO.File]::WriteAllBytes($png, [byte[]](0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a))
        [IO.File]::WriteAllText($list, "   `n`t`n$png`n", (New-Object Text.UTF8Encoding($false)))
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "inspect", "-AttachmentList", $list)
        $argv = @(Get-Content $shim.ArgvPath -Encoding UTF8)
        if ($r.ExitCode -ne 0 -or @($argv | Where-Object { $_ -eq "-i" }).Count -ne 1) { throw $r.Output }
    } finally {
        Remove-RecordingShim $shim
        Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case "Staged attachment is independent of source file lifecycle" {
    $shim = New-RecordingShim
    $root = Join-Path $env:TEMP "codex_media_source_remove_$(Get-Random)"
    New-Item -ItemType Directory -Path $root | Out-Null
    $oldRemoveSource = $env:CODEX_TEST_REMOVE_SOURCE
    try {
        $png = Join-Path $root "source.png"
        [IO.File]::WriteAllBytes($png, [byte[]](0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a))
        $env:CODEX_TEST_REMOVE_SOURCE = $png
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "inspect", "-Attachment", $png)
        $argv = @(Get-Content $shim.ArgvPath -Encoding UTF8)
        if ($r.ExitCode -ne 0 -or @($argv | Where-Object { $_ -eq "-i" }).Count -ne 1 -or (Test-Path $png)) { throw $r.Output }
    } finally {
        $env:CODEX_TEST_REMOVE_SOURCE = $oldRemoveSource
        Remove-RecordingShim $shim
        Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case "Unknown attachment format is rejected" {
    $bad = Join-Path $env:TEMP "codex_bad_$(Get-Random).txt"
    [IO.File]::WriteAllText($bad, "not an image")
    try {
        $r = Invoke-Wrapper @("-Prompt", "inspect", "-Attachment", $bad)
        if ($r.ExitCode -eq 0 -or $r.Output -notmatch "Unsupported or unrecognized") { throw $r.Output }
    } finally { Remove-Item $bad -Force -ErrorAction SilentlyContinue }
}

Test-Case "Timeout returns exit 2 and cleans attachment staging" {
    $shim = New-RecordingShim
    $root = Join-Path $env:TEMP "codex_media_timeout_$(Get-Random)"
    New-Item -ItemType Directory -Path $root | Out-Null
    $png = Join-Path $root "timeout.png"
    [IO.File]::WriteAllBytes($png, [byte[]](0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a))
    $oldTemp = $env:CODEX_WRAPPER_TEMP
    $oldSleep = $env:CODEX_TEST_SLEEP_SECONDS
    try {
        $env:CODEX_WRAPPER_TEMP = $root
        $env:CODEX_TEST_SLEEP_SECONDS = "30"
        $r = Invoke-WrapperWithShim -Shim $shim -Arguments @("-Prompt", "timeout", "-Attachment", $png, "-Timeout", "1")
        if ($r.ExitCode -ne 2 -or $r.Output -notmatch "timed out") {
            throw "expected timeout exit 2: exit=$($r.ExitCode) output=$($r.Output)"
        }
        if (Get-ChildItem -LiteralPath $root -Directory -Filter "codex-media-*") {
            throw "attachment staging leaked after timeout"
        }
    } finally {
        $env:CODEX_WRAPPER_TEMP = $oldTemp
        $env:CODEX_TEST_SLEEP_SECONDS = $oldSleep
        Remove-RecordingShim $shim
        Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --------------------------------------------------
Write-Host ""
Write-Host "[Group 5: Context File Support]" -ForegroundColor Yellow

Test-Case "Accepts -ContextFile parameter" {
    $ctxFile = Join-Path $env:TEMP "test_ctx_ps_$(Get-Random).txt"
    "The capital of France is Paris." | Out-File -FilePath $ctxFile -Encoding UTF8
    $r = Invoke-Wrapper @("-Prompt", "What city is mentioned in the context? Answer in one word.", "-ContextFile", $ctxFile)
    Remove-Item $ctxFile -Force -ErrorAction SilentlyContinue
    Assert-Equal 0 $r.ExitCode "Should exit with code 0, got output: $($r.Output)"
    if ($r.Output.Length -eq 0) {
        throw "Output should not be empty"
    }
}

Test-Case "Errors on missing context file" {
    $r = Invoke-Wrapper @("-Prompt", "test", "-ContextFile", "C:\nonexistent\file.txt")
    Assert-Equal 1 $r.ExitCode "Should exit with code 1 for missing context file"
}

# --------------------------------------------------
# Cleanup test config directory before reporting results.
if (Test-Path $ConfPath) { Remove-Item $ConfPath -Force }
Remove-Item -LiteralPath $CodexWrapperConfigTestDir -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "=== Results ===" -ForegroundColor Cyan
Write-Host "Passed: $passed / $total (skipped: $skipped)" -ForegroundColor $(if ($failed -eq 0) { "Green" } else { "Red" })
if ($failed -gt 0) {
    Write-Host "Failed: $failed" -ForegroundColor Red
    exit 1
}
exit 0
