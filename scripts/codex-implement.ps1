# codex-implement.ps1 - One-command wrapper for the /codex-implement workflow.
# Usage: powershell -ExecutionPolicy Bypass -NoProfile -File codex-implement.ps1
#            -Repo <abs path> -TaskFile <path> [-Model NAME] [-Timeout SEC] [-Allow p1,p2]
#
# Flow: preflight checks -> codex-verify snapshot -> build spec (safety text +
# task) -> git execution guard (record) -> codex-wrapper (workspace-write) ->
# git execution guard (compare) -> codex-verify check -> cleanup.
#
# Git execution guard: files that control how git runs (.git/config,
# config.worktree, commondir, the .git file of a worktree, hooks/*, and every file
# pulled in by include.path / includeIf.*.path) are recorded before Codex starts
# and compared right after it exits, by reading the files directly (git is never
# called). If anything changed, no git command is run at all.
#
# Exit codes:
#   0  everything succeeded
#   1  usage / preflight / snapshot failure (Codex was not called)
#   2  verification found a violation
#   3  codex-wrapper failed (verification itself found no violation)
#   4  verification itself failed
#   6  a file that controls git execution changed during the run: no git command
#      was run (no verification, the working tree was left as is)
#   7  the guard could not record the files before the run (Codex was not called)
#
# The last stdout line (when Codex was called) is:
#   [CODEX_IMPLEMENT_RESULT] codex=<ok|failed(exit=N)> verify=<ok|violation|error|skipped>
# (exit 7 prints [CODEX_GIT_GUARD_FAILED] and no result line.)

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

# Git execution guard: a change to a file that controls git (config, config.worktree, commondir, hooks/*, the
# .git file of a worktree, included config files) can make the next git command run arbitrary code
# (core.fsmonitor, core.pager, diff.external, hooks ...). So the state of these files is recorded before Codex
# starts, and after Codex exits it is compared by reading the files directly, before any git command runs.
# This code never calls git.
# Record format (one entry per path; codex-implement.sh uses the same format except that its "file" entries
# carry an extra executable-bit field: Windows has no exec bit and Git for Windows does not gate hooks on it,
# so this script records the content hash only; snapshots are never exchanged between the two scripts):
#   file <sha256 of the content>      a regular file (read through the entry itself)
#   dir / missing                     a directory marker / a path that does not exist (so a later creation is a change)
#   symlink <link target string>      a symbolic link or any other reparse point (junction ...): never followed,
#                                     a link to a directory is one entry and is not descended into
#   other                             a device or anything else that is not a regular file: only the kind, never opened
# Directories are descended into (except links). A hooks directory that is itself a link is recorded as the
# link entry plus, under "<path> (link content)", the tree behind it (its files are keyed below the link path).
# Hooks are recorded for <common>/hooks and for EVERY core.hooksPath value found in any parsed config file
# (precedence is not evaluated; relative values are relative to the working tree root).
# Any failure to list, open, hash or resolve something throws; the callers stop without running git.
function Get-GuardEntry([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        $t = $item.Target
        if ($null -eq $t) { return "symlink (reparse point, target unavailable: $($item.LinkType))" }
        return "symlink " + (@($t) -join ";")
    }
    if ($item.PSIsContainer) { throw "unexpected directory: $Path" }
    if ($item.Attributes -band [IO.FileAttributes]::Device) { return "other" }   # only the kind, never opened
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $h = ([BitConverter]::ToString($sha.ComputeHash($fs))).Replace("-", "").ToLowerInvariant() } finally { $sha.Dispose() }
    } finally { $fs.Dispose() }
    if ($h.Length -ne 64) { throw "hash failed: $Path" }
    return "file $h"
}
function Test-GuardExists([string]$Path) {
    try { $null = Get-Item -LiteralPath $Path -Force -ErrorAction Stop; return $true }
    catch [Management.Automation.ItemNotFoundException] { return $false }
}
function Resolve-GuardDir([string]$Base, [string]$P) {
    if (-not [IO.Path]::IsPathRooted($P)) { $P = Join-Path $Base $P }
    return [IO.Path]::GetFullPath($P)
}
function Add-GuardTree([hashtable]$State, [string]$Dir) {
    foreach ($item in @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction Stop)) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not $item.PSIsContainer) {
            $State[$item.FullName] = Get-GuardEntry $item.FullName
        } else { Add-GuardTree $State $item.FullName }
    }
}
# --- config include following (git's include.path / includeIf.<condition>.path), parsed without git ---
# The parser mirrors git's config.c (and the one in codex-implement.sh): case-insensitive section and
# variable names, "..." subsections, quoted values with \n \t \b \\ \" escapes, ; and # comments,
# backslash-newline continuation, CRLF, leading BOM. Anything it cannot parse, and anything it cannot resolve
# (~user/, %(prefix)/, empty paths, a directory as the target, nesting deeper than 10, a cycle), is a failure:
# the guard stops instead of guessing. Conditions of includeIf are never evaluated: every target is followed.
function Test-GuardSpace([char]$C) { return ($C -eq ' ' -or $C -eq "`t" -or $C -eq "`n" -or $C -eq "`r") }
function Get-GuardConfigIncludes([string]$T) {
    # returns @{ Inc = <values of include/includeIf "path">; Hooks = <values of core.hookspath> }
    $n = $T.Length; $i = 0; $isinc = $false; $iscore = $false; $hassub = $false
    $result = New-Object Collections.Generic.List[string]
    $hooks = New-Object Collections.Generic.List[string]
    while ($i -lt $n) {
        $c = $T[$i]
        if (Test-GuardSpace $c) { $i++; continue }
        if ($c -eq '#' -or $c -eq ';') { while ($i -lt $n -and $T[$i] -ne "`n") { $i++ }; continue }
        if ($c -eq '[') {
            $i++; $sec = ""; $hassub = $false
            while ($true) {
                if ($i -ge $n) { throw "unterminated section header" }
                $c = $T[$i]; $i++
                if ($c -eq ']') { break }
                if (Test-GuardSpace $c) {
                    if ($c -eq "`n") { throw "bad section header" }
                    while ($true) {
                        if ($i -ge $n) { throw "bad section header" }
                        $c = $T[$i]; $i++
                        if ($c -eq "`n") { throw "bad section header" }
                        if (-not (Test-GuardSpace $c)) { break }
                    }
                    if ($c -ne '"') { throw "bad section header" }
                    while ($true) {
                        if ($i -ge $n) { throw "bad section header" }
                        $c = $T[$i]; $i++
                        if ($c -eq "`n") { throw "bad section header" }
                        if ($c -eq '"') { break }
                        if ($c -eq '\') {
                            if ($i -ge $n) { throw "bad section header" }
                            $c = $T[$i]; $i++
                            if ($c -eq "`n") { throw "bad section header" }
                        }
                    }
                    if ($i -ge $n -or $T[$i] -ne ']') { throw "bad section header" }
                    $i++; $hassub = $true; break
                }
                if ($c -cmatch '^[a-zA-Z0-9.\-]$') { $sec += $c } else { throw "bad section header" }
            }
            $sec = $sec.ToLowerInvariant(); $first = $sec.Split('.')[0]
            $isinc = ($first -eq "include" -or $first -eq "includeif")
            # core.hooksPath lives in the plain [core] section (no subsection)
            $iscore = ($sec -eq "core" -and -not $hassub)
            continue
        }
        if ($c -cnotmatch '^[a-zA-Z]$') { throw "bad config line" }
        $name = ""
        while ($i -lt $n -and $T[$i] -cmatch '^[a-zA-Z0-9\-]$') { $name += $T[$i]; $i++ }
        $name = $name.ToLowerInvariant()
        while ($i -lt $n -and ($T[$i] -eq ' ' -or $T[$i] -eq "`t")) { $i++ }
        if ($i -ge $n -or $T[$i] -eq "`n") {
            if ($isinc -and $name -eq "path") { throw "include path without a value" }
            if ($iscore -and $name -eq "hookspath") { throw "core.hooksPath without a value" }
            continue
        }
        if ($T[$i] -ne '=') { throw "bad config line" }
        $i++
        $val = New-Object Text.StringBuilder; $quote = $false; $space = 0; $comment = $false
        while ($true) {
            if ($i -ge $n) { $c = "`n" } else { $c = $T[$i]; $i++ }
            if ($c -eq "`n") { if ($quote) { throw "unterminated quote" }; break }
            if ($comment) { continue }
            if (-not $quote -and (Test-GuardSpace $c)) { if ($val.Length -gt 0) { $space++ }; continue }
            if (-not $quote -and ($c -eq ';' -or $c -eq '#')) { $comment = $true; continue }
            while ($space -gt 0) { [void]$val.Append(' '); $space-- }
            if ($c -eq '\') {
                if ($i -ge $n) { $c = "`n" } else { $c = $T[$i]; $i++ }
                switch -CaseSensitive ([string]$c) {
                    "`n" { }
                    "t" { [void]$val.Append("`t") }
                    "b" { [void]$val.Append([char]8) }
                    "n" { [void]$val.Append("`n") }
                    "\" { [void]$val.Append('\') }
                    '"' { [void]$val.Append('"') }
                    default { throw "invalid escape sequence" }
                }
                continue
            }
            if ($c -eq '"') { $quote = -not $quote; continue }
            [void]$val.Append($c)
        }
        if ($isinc -and $name -eq "path") { $result.Add($val.ToString()) }
        if ($iscore -and $name -eq "hookspath") { $hooks.Add($val.ToString()) }
    }
    return @{ Inc = @($result); Hooks = @($hooks) }
}
function Resolve-GuardInclude([string]$Value, [string]$From) {
    if (-not $Value) { throw "empty include path" }
    if ($Value.StartsWith("~/")) {
        $home_ = $env:HOME; if (-not $home_) { $home_ = $env:USERPROFILE }
        if (-not $home_) { throw "no home directory for include path $Value" }
        return [IO.Path]::GetFullPath((Join-Path $home_ $Value.Substring(2)))
    }
    if ($Value.StartsWith("~")) { throw "unsupported include path (~user): $Value" }
    if ($Value.StartsWith("%(prefix)/")) { throw "unsupported include path (%(prefix)): $Value" }
    $p = $Value.Replace("/", "\")
    if (-not [IO.Path]::IsPathRooted($p)) { $p = Join-Path (Split-Path -Parent $From) $p }
    return [IO.Path]::GetFullPath($p)
}
function Get-GuardContentEntry([string]$Path) {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $h = ([BitConverter]::ToString($sha.ComputeHash($fs))).Replace("-", "").ToLowerInvariant() } finally { $sha.Dispose() }
    } finally { $fs.Dispose() }
    return "file $h"
}
# Records a top-level guard file (config, config.worktree, .git file, commondir). When it is a link, the string
# of the target is not enough: the content it points to is recorded as well, under "<key> (link content)", the
# same way include targets are. A directory behind the link is a failure; a dangling link is recorded as missing.
function Add-GuardFileEntry([hashtable]$State, [string]$Key, [string]$Path) {
    $State[$Key] = Get-GuardEntry $Path
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
    $through = $null
    try { $through = Get-Item -LiteralPath $Path -ErrorAction Stop } catch { }
    if ($null -eq $through -or -not (Test-Path -LiteralPath $Path)) { $State["$Key (link content)"] = "missing"; return }
    if ($through.PSIsContainer) { throw "guarded path is a link to a directory: $Path" }
    $State["$Key (link content)"] = Get-GuardContentEntry $Path
}
function Add-GuardConfig([hashtable]$State, [string]$File, [int]$Depth, [hashtable]$Ctx) {
    # parses an already recorded config file and records every include target
    if ($Depth -gt 10) { throw "config include nesting is deeper than 10 at $File" }
    if ($Ctx.Stack.ContainsKey($File)) { throw "config include cycle at $File" }
    if ($Ctx.Done.ContainsKey($File)) { return }
    $Ctx.Stack[$File] = $true
    $bytes = [IO.File]::ReadAllBytes($File)
    $text = (New-Object Text.UTF8Encoding($false)).GetString($bytes).Replace("`r`n", "`n")
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
    try { $parsed = Get-GuardConfigIncludes $text } catch { throw "cannot parse config file ${File}: $($_.Exception.Message)" }
    foreach ($hv in $parsed.Hooks) { $Ctx.Hooks.Add([string]$hv) }
    foreach ($v in $parsed.Inc) {
        try { $target = Resolve-GuardInclude $v $File } catch { throw "cannot resolve include path '$v' in ${File}: $($_.Exception.Message)" }
        $item = $null
        try { $item = Get-Item -LiteralPath $target -Force -ErrorAction Stop } catch [Management.Automation.ItemNotFoundException] { }
        if ($null -eq $item) { $State[$target] = "missing"; continue }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            $State[$target] = Get-GuardEntry $target
            $through = $null
            try { $through = Get-Item -LiteralPath $target -ErrorAction Stop } catch { }
            if ($null -eq $through -or -not (Test-Path -LiteralPath $target)) { $State["$target (link content)"] = "missing"; continue }
            if ($through.PSIsContainer) { throw "included path is not a file: $target" }
            $State["$target (link content)"] = Get-GuardContentEntry $target
            Add-GuardConfig $State $target ($Depth + 1) $Ctx
        } elseif ($item.PSIsContainer) {
            throw "included path is not a file: $target"
        } else {
            $State[$target] = Get-GuardEntry $target
            Add-GuardConfig $State $target ($Depth + 1) $Ctx
        }
    }
    $Ctx.Stack.Remove($File)
    $Ctx.Done[$File] = $true
}
# core.hooksPath: ~/ = home, ~user/ and %(prefix)/ fail, an empty value fails (git does not treat it as "use the
# default"), a relative path is relative to the working tree root
function Resolve-GuardHooksPath([string]$Value, [string]$Root) {
    if (-not $Value) { throw "empty core.hooksPath" }
    if ($Value.StartsWith("~/")) {
        $home_ = $env:HOME; if (-not $home_) { $home_ = $env:USERPROFILE }
        if (-not $home_) { throw "no home directory for core.hooksPath $Value" }
        return [IO.Path]::GetFullPath((Join-Path $home_ $Value.Substring(2)))
    }
    if ($Value.StartsWith("~")) { throw "unsupported core.hooksPath (~user): $Value" }
    if ($Value.StartsWith("%(prefix)/")) { throw "unsupported core.hooksPath (%(prefix)): $Value" }
    $p = $Value.Replace("/", "\")
    if (-not [IO.Path]::IsPathRooted($p)) { $p = Join-Path $Root $p }
    return [IO.Path]::GetFullPath($p)
}
# Records a hooks directory (default or core.hooksPath). A link (junction, symlink) is recorded as the link entry
# plus, under "<path> (link content)", the tree behind it (its files are keyed below the link path).
function Add-GuardHooksDir([hashtable]$State, [string]$Dir) {
    if (-not (Test-GuardExists $Dir)) { $State[$Dir] = "missing"; return }   # a later creation shows up as a change
    $item = Get-Item -LiteralPath $Dir -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        $State[$Dir] = Get-GuardEntry $Dir
        if ([IO.Directory]::Exists($Dir)) {
            $State["$Dir (link content)"] = "dir"
            Add-GuardTree $State $Dir
        } elseif ([IO.File]::Exists($Dir)) {
            $State["$Dir (link content)"] = Get-GuardContentEntry $Dir
        } else { $State["$Dir (link content)"] = "missing" }
    } elseif ($item.PSIsContainer) {
        $State[$Dir] = "dir"   # the existence of a real hooks directory is recorded too
        Add-GuardTree $State $Dir
    } else {
        $State[$Dir] = Get-GuardEntry $Dir   # exists but is neither a directory nor a link: one entry
    }
}
function Get-GitGuardState([string]$Root) {
    $state = @{}
    $guardCtx = @{ Stack = @{}; Done = @{}; Hooks = (New-Object Collections.Generic.List[string]) }
    $dotGit = Join-Path $Root ".git"
    $gitDir = $dotGit
    $di = Get-Item -LiteralPath $dotGit -Force -ErrorAction Stop
    if (-not $di.PSIsContainer) {
        Add-GuardFileEntry $state "$dotGit (gitdir file)" $dotGit
        $text = [IO.File]::ReadAllText($dotGit)
        if ($text -notmatch '(?m)^gitdir:\s*(.+?)\s*$') { throw ".git file has no gitdir line" }
        $gitDir = Resolve-GuardDir $Root $matches[1]
        if (-not (Test-Path -LiteralPath $gitDir -PathType Container)) { throw "gitdir not found: $gitDir" }
    }
    $common = $gitDir
    $commonFile = Join-Path $gitDir "commondir"
    if (Test-GuardExists $commonFile) {
        Add-GuardFileEntry $state $commonFile $commonFile
        $c = ([IO.File]::ReadAllText($commonFile)).Trim()
        if (-not $c) { throw "commondir is empty: $commonFile" }
        $common = Resolve-GuardDir $gitDir $c
        if (-not (Test-Path -LiteralPath $common -PathType Container)) { throw "commondir target not found: $common" }
    }
    foreach ($dir in @($common, $gitDir) | Select-Object -Unique) {
        foreach ($name in @("config", "config.worktree")) {
            $f = Join-Path $dir $name
            if (Test-GuardExists $f) {
                Add-GuardFileEntry $state $f $f
                Add-GuardConfig $state ([IO.Path]::GetFullPath($f)) 0 $guardCtx   # follow include.path / includeIf.*.path
            }
        }
    }
    $hooks = Join-Path $common "hooks"
    if (Test-GuardExists $hooks) { Add-GuardHooksDir $state $hooks }
    # every core.hooksPath value found in a parsed config file (no precedence evaluation)
    foreach ($hv in $guardCtx.Hooks) {
        try { $hp = Resolve-GuardHooksPath $hv $Root } catch { throw "cannot resolve core.hooksPath '$hv': $($_.Exception.Message)" }
        Add-GuardHooksDir $state $hp
    }
    return $state
}
function Compare-GitGuardState($Before, $After) {
    $changes = New-Object Collections.Generic.List[string]
    foreach ($k in ($Before.Keys | Sort-Object)) {
        if (-not $After.ContainsKey($k)) { $changes.Add("removed: $k") }
        elseif ($After[$k] -ne $Before[$k]) { $changes.Add("modified: $k") }
    }
    foreach ($k in ($After.Keys | Sort-Object)) { if (-not $Before.ContainsKey($k)) { $changes.Add("added: $k") } }
    return @($changes)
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

    # --- Git execution guard: record (Codex has not started) ---
    # A failure to record stops here: Codex is not started and no further git command runs.
    try { $guardBefore = Get-GitGuardState $repoFull }
    catch {
        $gmsg = "$($_.Exception.Message)"
        [Console]::Error.WriteLine("Error: git guard: cannot record the Git control files: $gmsg")
        Write-Output "[CODEX_GIT_GUARD_FAILED] The state of the files that control Git execution could not be recorded, so Codex was not started and no further git command was run. $gmsg"
        Remove-TempArtifacts
        exit 7
    }

    Write-Output "--- codex response ---"
    & powershell -ExecutionPolicy Bypass -NoProfile -File $wrapper @wrapperArgs
    $codexExit = $LASTEXITCODE

    # --- Git execution guard: compare, before anything that could call git ---
    # A failure to collect "after" is treated as a change.
    try { $guardChanges = @(Compare-GitGuardState $guardBefore (Get-GitGuardState $repoFull)) }
    catch { $guardChanges = @("unverifiable: $($_.Exception.Message)") }
    if ($guardChanges.Count -gt 0) {
        foreach ($gc in $guardChanges) { [Console]::Error.WriteLine("CODEX: git guard: $gc") }
        Write-Output "[CODEX_GIT_CONFIG_CHANGED] Files that control Git execution changed during the run, so no git command was run (no verification; the working tree was left as is). Changed: $($guardChanges -join '; ')"
        Remove-TempArtifacts
        if ($codexExit -eq 0) { $codexLabelG = "ok" } else { $codexLabelG = "failed(exit=$codexExit)" }
        Write-Output "$ResultSentinel codex=$codexLabelG verify=skipped"
        exit 6
    }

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
