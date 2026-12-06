# test-list-models.ps1 - Tests for list-codex-models.ps1
# Usage: powershell -ExecutionPolicy Bypass -File scripts/tests/test-list-models.ps1

$ScriptDir = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$Helper = Join-Path (Join-Path $ScriptDir "scripts") "list-codex-models.ps1"

$passed = 0
$failed = 0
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
        Write-Host "FAIL: $_" -ForegroundColor Red
        $script:failed++
    }
}

function Invoke-Helper {
    param([string]$ArgString)
    $cmd = "powershell -ExecutionPolicy Bypass -NoProfile -File '$Helper' $ArgString"
    $output = Invoke-Expression $cmd 2>&1
    $code = $LASTEXITCODE
    return @{
        ExitCode = $code
        Output = ($output | Out-String).Trim()
    }
}

Write-Host ""
Write-Host "=== list-codex-models.ps1 Tests ===" -ForegroundColor Cyan
Write-Host ""

Test-Case "Lists at least one model name (default mode)" {
    $r = Invoke-Helper ""
    if ($r.ExitCode -ne 0) { throw "Expected exit 0, got $($r.ExitCode). Output: $($r.Output)" }
    if ([string]::IsNullOrWhiteSpace($r.Output)) { throw "Output should not be empty" }
}

Test-Case "-Json mode emits JSON (starts with { or [)" {
    $r = Invoke-Helper "-Json"
    if ($r.ExitCode -ne 0) { throw "Expected exit 0, got $($r.ExitCode)" }
    $trimmed = $r.Output.TrimStart()
    if (-not ($trimmed.StartsWith("{") -or $trimmed.StartsWith("["))) {
        throw "Expected JSON output, got: $($r.Output)"
    }
}

Test-Case "-Bundled mode also produces output" {
    $r = Invoke-Helper "-Bundled"
    if ($r.ExitCode -ne 0) { throw "Expected exit 0, got $($r.ExitCode). Output: $($r.Output)" }
    if ([string]::IsNullOrWhiteSpace($r.Output)) { throw "Output should not be empty" }
}

# --------------------------------------------------
# Name extraction against a fake codex (fixed JSON catalogs, issue #51)
$FakeDir = Join-Path $env:TEMP ("codex_listfake_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $FakeDir -Force | Out-Null
$FakeJson = Join-Path $FakeDir "models.json"
[IO.File]::WriteAllText((Join-Path $FakeDir "codex.cmd"), "@echo off`r`ntype `"%FAKE_MODELS_JSON%`"`r`n", [Text.Encoding]::ASCII)
$origPath = $env:Path
$origJson = $env:FAKE_MODELS_JSON
$utf8NoBom = New-Object Text.UTF8Encoding($false)
try {
    $env:Path = "$FakeDir;$origPath"
    $env:FAKE_MODELS_JSON = $FakeJson

    Test-Case "slug wins over service-tier id/name (no Fast / priority in list)" {
        [IO.File]::WriteAllText($FakeJson, '{"models":[{"slug":"gpt-9-test","service_tiers":[{"id":"priority","name":"Fast"}]},{"slug":"gpt-8-mini","service_tiers":[{"id":"priority","name":"Fast"}]}]}', $utf8NoBom)
        $r = Invoke-Helper ""
        $lines = @($r.Output -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (($lines -join ",") -ne "gpt-8-mini,gpt-9-test") { throw "got: $($lines -join ',')" }
    }

    Test-Case "no slug anywhere: falls back to id/name extraction" {
        [IO.File]::WriteAllText($FakeJson, '[{"id":"old-model-a","name":"Old A"},{"id":"old-model-b"}]', $utf8NoBom)
        $r = Invoke-Helper ""
        $lines = @($r.Output -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $sorted = [string[]]$lines; [Array]::Sort($sorted, [StringComparer]::Ordinal)
        if (($sorted -join ",") -ne "Old A,old-model-a,old-model-b") { throw "got: $($lines -join ',')" }
    }

    Test-Case "no names at all: prints raw JSON" {
        [IO.File]::WriteAllText($FakeJson, '{"unrelated": 1}', $utf8NoBom)
        $r = Invoke-Helper ""
        if ($r.ExitCode -ne 0 -or $r.Output -notmatch '"unrelated"') { throw "exit=$($r.ExitCode) got: $($r.Output)" }
    }
} finally {
    $env:Path = $origPath
    $env:FAKE_MODELS_JSON = $origJson
    Remove-Item $FakeDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "=== Results ===" -ForegroundColor Cyan
Write-Host "Passed: $passed / $total" -ForegroundColor $(if ($failed -eq 0) { "Green" } else { "Red" })
if ($failed -gt 0) {
    Write-Host "Failed: $failed" -ForegroundColor Red
    exit 1
}
exit 0
