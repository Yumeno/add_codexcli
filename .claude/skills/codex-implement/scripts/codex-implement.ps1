# codex-implement.ps1 - One-command wrapper for the /codex-implement workflow.
# Usage: powershell -ExecutionPolicy Bypass -NoProfile -File codex-implement.ps1
#            -Repo <abs path> -TaskFile <path> [-Model NAME] [-Timeout SEC] [-Allow p1,p2]
#            [-Session <path> [-AdoptChanges]]
#        powershell -ExecutionPolicy Bypass -NoProfile -File codex-implement.ps1
#            -Repo <abs path> -Session <path> -CloseSession
#
# Flow: preflight checks -> codex-verify snapshot -> build spec (safety text +
# task) -> git execution guard (record) -> codex-wrapper (workspace-write) ->
# git execution guard (compare) -> codex-verify check -> session update -> cleanup.
#
# Git execution guard: files that control how git runs (.git/config,
# config.worktree, commondir, the .git file of a worktree, hooks/*, and every file
# pulled in by include.path / includeIf.*.path) are recorded before Codex starts
# and compared right after it exits, by reading the files directly (git is never
# called). If anything changed, no git command is run at all.
#
# Sessions (continued delegation): without -Session the working tree must be
# clean and the snapshot is temporary (the behaviour described above). With
# -Session <path> (a file outside the repository; the snapshot is kept next to it
# as <path>.snapshot and a lock as <path>.lock while a run is active):
#   - the first run (the session file does not exist) needs a clean tree, takes
#     the snapshot and creates the session file (round 1);
#   - a later run (the session file exists) may start on a dirty tree as long as
#     every dirty path was touched by an earlier round of the same session
#     ("owned" paths). Other dirty paths stop the run (exit 1) unless
#     -AdoptChanges adds them to the owned set. No new snapshot is taken:
#     verification always compares with the snapshot of round 1;
#   - after the run, owned = previous owned + the paths that are dirty now, and
#     the round number is advanced;
#   - -CloseSession removes the session file and the snapshot (Codex is not run). The snapshot is deleted only
#     when it is a regular file whose sha256 equals the value recorded in the session file (snapshot_sha256,
#     written in round 1; a continuation checks it too). A missing snapshot is noted and the session is closed;
#     any other snapshot stops the close with an error and nothing is deleted (inspect and remove by hand).
# Codex does not remember earlier rounds: every round is a new Codex run that
# only sees the working tree and the task file of that round. A session must be
# continued with the same script flavour (.sh or .ps1) that started it.
# If the guard stops a run (exit 6) the session is not updated (no git command may
# run); inspect the working tree and close the session by hand.
#
# Exit codes:
#   0  everything succeeded
#   1  usage / preflight / snapshot failure (Codex was not called)
#   2  verification found a violation
#   3  codex-wrapper failed (verification itself found no violation)
#   4  verification itself failed
#   5  the session file could not be updated after the run
#   6  a file that controls git execution changed during the run: no git command
#      was run (no verification, no session update, the working tree was left as is)
#   7  the guard could not record the files before the run (Codex was not called)
# When several apply, the most severe is returned: 6 > 2 > 4 > 5 > 3 > 0.
#
# The last stdout line (when Codex was called) is:
#   [CODEX_IMPLEMENT_RESULT] codex=<ok|failed(exit=N)> verify=<ok|violation|error|skipped>
# (exit 7 prints [CODEX_GIT_GUARD_FAILED] and no result line.) Nothing after the Codex call may fail the run
# without it: a stop that was not foreseen still prints the result line (verify=error) and exits 4.
# With -Session, "[CODEX_SESSION] ..." lines are printed before it:
#   [CODEX_SESSION] adopted=N paths=...        -AdoptChanges took over N paths
#   [CODEX_SESSION] round=N owned=M path=...   the session was updated
#   [CODEX_SESSION] update_failed path=...     the update failed or was refused: the session must not be
#                                              continued (the exit code is 5, or 2 / 4 when those apply)
#   [CODEX_SESSION] closed path=...            -CloseSession (no result line)

# Arguments are parsed by hand from $args (no typed param block) so that every
# argument error is reported in the same [CODEX_IMPLEMENT_ERROR] format as in
# codex-implement.sh. Option names are case-insensitive.

[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = [Console]::OutputEncoding

$ErrorSentinel = "[CODEX_IMPLEMENT_ERROR]"
$ResultSentinel = "[CODEX_IMPLEMENT_RESULT]"
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$SessionSentinel = "[CODEX_SESSION]"

$script:SpecFile = ""
$script:SnapshotPath = ""
$script:SessionPath = ""
$script:SnapSidecar = ""
$script:LockPath = ""
$script:LockHeld = $false
$script:LockToken = ""
# What a NEW session created before Codex started; removed again if the run stops before Codex starts
# (RollbackArmed is cleared right before the wrapper is called).
$script:RollbackArmed = $false
$script:SnapCreated = $false
$script:SessionCreated = $false
$script:LockContent = ""
# CodexCalled / ResultPrinted: once Codex was called the result line must be the last stdout line on every exit
# path (the catch block prints it when a path that was not foreseen leaves without it).
$script:CodexCalled = $false
$script:ResultPrinted = $false
$script:CodexExitForResult = ""
$script:SnapSha = ""

# Removes the temporary files and releases the session lock (plain file removals, no git command); a failure
# only produces a warning so it can never change the result line or the exit code. Safe to call repeatedly.
function Remove-TempArtifacts {
    foreach ($p in @($script:SpecFile, $script:SnapshotPath)) {
        if ($p -and [IO.File]::Exists($p)) {
            try { Remove-Item -LiteralPath $p -Force -ErrorAction Stop }
            catch { [Console]::Error.WriteLine("Warning: failed to remove temporary file: $p") }
        }
    }
    $script:SpecFile = ""
    $script:SnapshotPath = ""
    if ($script:RollbackArmed) {
        $script:RollbackArmed = $false
        foreach ($rp in @($(if ($script:SessionCreated) { $script:SessionPath }), $(if ($script:SnapCreated) { $script:SnapSidecar }))) {
            if ($rp -and [IO.File]::Exists($rp)) {
                try { Remove-Item -LiteralPath $rp -Force -ErrorAction Stop }
                catch { [Console]::Error.WriteLine("Warning: failed to remove session file: $rp") }
            }
        }
        $script:SessionCreated = $false
        $script:SnapCreated = $false
    }
    if ($script:LockHeld) {
        $script:LockHeld = $false
        # only a lock whose whole content is exactly what this run wrote is removed; anything else is somebody else's
        $cur = ""
        try {
            if ([IO.File]::Exists($script:LockPath) -and -not (Test-ReparsePoint $script:LockPath)) {
                $cur = [IO.File]::ReadAllText($script:LockPath, $Utf8NoBom)
            }
        } catch { $cur = "" }
        if ($script:LockContent -and $cur -ceq $script:LockContent) {
            try { Remove-Item -LiteralPath $script:LockPath -Force -ErrorAction Stop }
            catch { [Console]::Error.WriteLine("Warning: failed to remove session lock: $($script:LockPath)") }
        } else {
            [Console]::Error.WriteLine("Warning: the session lock was changed during the run and is left in place: $($script:LockPath)")
        }
    }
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

# --- Session helpers (continued delegation) ---
# Session file format (one "key=value" per line, LF; "owned" is repeated; same as codex-implement.sh):
#   version=1
#   repo=<base64 (UTF-8) of the repository root>
#   snapshot=<base64 of the snapshot path (always <session>.snapshot)>
#   snapshot_sha256=<sha256 (64 lower-case hex) of the snapshot, recorded in round 1 and kept by every later round>
#   round=<number of the last finished round, a positive integer>
#   owned=<base64 of a repo-relative path with forward slashes>   (zero or more)
function ConvertTo-B64([string]$Value) { return [Convert]::ToBase64String($Utf8NoBom.GetBytes($Value)) }
function ConvertFrom-B64([string]$Value) {
    try { return (New-Object Text.UTF8Encoding($false, $true)).GetString([Convert]::FromBase64String($Value)) }
    catch { return $null }
}

# Display only: join with commas, a line break inside a name shown as the text "\n" so one log line cannot be
# split by a crafted file name. The arrays stay the source of truth.
function Join-Display([string[]]$Items) {
    return ((@($Items) | ForEach-Object { $_ -replace "`r?`n", '\n' }) -join ',')
}

# Unique (exact, ordinal comparison: git reports a path with the case it has in the index, and a name that differs
# only in case is a different path for the "owned" check) and sorted in ordinal order.
function Get-SortedUnique([string[]]$Items) {
    $set = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($x in @($Items)) { if ($x) { [void]$set.Add($x) } }
    $arr = New-Object string[] $set.Count
    $set.CopyTo($arr)
    [Array]::Sort($arr, [StringComparer]::Ordinal)
    return $arr   # callers wrap the call in @(): a single element or none stays an array
}

# Every path git reports as changed (staged, unstaged, untracked; both sides of a rename), repo-relative with
# forward slashes, read from the NUL-separated status output. Throws when git fails.
function Get-DirtyPaths([string]$Root) {
    $raw = & git -C $Root status --porcelain=v1 --untracked-files=all --ignore-submodules=none -z 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Unable to read git status." }
    # the native-output capture splits on line breaks, not NUL: rejoin with LF before splitting on NUL
    $text = (@($raw) -join "`n")
    $fields = New-Object Collections.Generic.List[string]
    foreach ($f in ($text -split "`0")) { if ($f -ne "") { $fields.Add($f) } }
    $paths = New-Object Collections.Generic.List[string]
    $k = 0
    while ($k -lt $fields.Count) {
        $entry = $fields[$k]
        if ($entry.Length -ge 4) {
            $paths.Add($entry.Substring(3).Replace("\", "/"))
            if ($entry[0] -eq 'R' -or $entry[1] -eq 'R' -or $entry[0] -eq 'C' -or $entry[1] -eq 'C') {
                $k++
                if ($k -lt $fields.Count) { $paths.Add($fields[$k].Replace("\", "/")) }
            }
        }
        $k++
    }
    return (Get-SortedUnique $paths.ToArray())
}

function Test-OwnedPathValid([string]$Path) {
    if ([string]::IsNullOrEmpty($Path)) { Stop-Preflight "Session file is invalid: empty owned entry." }
    if ($Path.StartsWith("/") -or $Path -match '^[A-Za-z]:' -or [IO.Path]::IsPathRooted($Path)) { Stop-Preflight "Session file is invalid: owned entry is absolute: $Path" }
    if ($Path.Contains("\")) { Stop-Preflight "Session file is invalid: owned entry must use forward slashes: $Path" }
    foreach ($seg in ($Path -split "/")) { if ($seg -eq "..") { Stop-Preflight "Session file is invalid: owned entry contains '..': $Path" } }
}

# Writes a temporary file next to the session file (exclusive create, so it is always a file this call made) and
# replaces the session file with it, so a failure never leaves a half-written session file. The destination must be
# an existing regular file (not a directory or a link); after the replace it is read back and must hold exactly what
# was written. Throws on any failure; only the temporary and backup files this call created are ever removed.
function Write-SessionFile([string]$Path, [string]$Snap, [string]$SnapSha, [int]$Round, [string[]]$Owned) {
    if ($SnapSha -cnotmatch '^[0-9a-f]{64}$') { throw "invalid snapshot checksum" }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append("version=1`n")
    [void]$sb.Append("repo=" + (ConvertTo-B64 $script:RepoFull) + "`n")
    [void]$sb.Append("snapshot=" + (ConvertTo-B64 $Snap) + "`n")
    [void]$sb.Append("snapshot_sha256=$SnapSha`n")
    [void]$sb.Append("round=$Round`n")
    foreach ($o in @($Owned)) { if ($o) { [void]$sb.Append("owned=" + (ConvertTo-B64 $o) + "`n") } }
    $bytes = $Utf8NoBom.GetBytes($sb.ToString())
    if (-not [IO.File]::Exists($Path) -or (Test-ReparsePoint $Path)) { throw "The session file is not a regular file: $Path" }
    $tmp = "$Path.tmp." + [guid]::NewGuid().ToString("N")
    $bak = "$Path.bak." + [guid]::NewGuid().ToString("N")
    $fs = [IO.File]::Open($tmp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
        # (PowerShell passes $null as an empty string, which Replace rejects as a backup name: use a real one)
        [IO.File]::Replace($tmp, $Path, $bak)
        try { if ([IO.File]::Exists($bak)) { [IO.File]::Delete($bak) } } catch { }
    } catch {
        try { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } } catch { }
        throw
    }
    if (-not [IO.File]::Exists($Path) -or (Test-ReparsePoint $Path)) { throw "The session file is not a regular file after the update: $Path" }
    $back = [IO.File]::ReadAllBytes($Path)
    if ($back.Length -ne $bytes.Length) { throw "The session file does not hold what was written: $Path" }
    for ($bi = 0; $bi -lt $bytes.Length; $bi++) { if ($back[$bi] -ne $bytes[$bi]) { throw "The session file does not hold what was written: $Path" } }
}

# A fingerprint (kind and content hash) kept only in memory, to notice a change made while Codex ran.
# Lower-case hex sha256 of a regular file's content.
function Get-FileSha256([string]$Path) {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { return ([BitConverter]::ToString($sha.ComputeHash($fs))).Replace("-", "").ToLowerInvariant() } finally { $sha.Dispose() }
    } finally { $fs.Dispose() }
}

function Get-Fingerprint([string]$Path) {
    if ([IO.Directory]::Exists($Path)) { return "dir" }
    if (-not [IO.File]::Exists($Path)) { return "missing" }
    if (Test-ReparsePoint $Path) { return "link" }
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $h = ([BitConverter]::ToString($sha.ComputeHash($fs))).Replace("-", "").ToLowerInvariant() } finally { $sha.Dispose() }
    } finally { $fs.Dispose() }
    return "file $h"
}

function Enter-SessionLock {
    # exclusive create: never races past another run's lock. The lock counts as held from the moment it exists and
    # carries a random token, so only this run's lock is ever removed.
    $script:LockToken = [guid]::NewGuid().ToString("N")
    $fs = $null
    try {
        $fs = [IO.File]::Open($script:LockPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    } catch {
        $info = ""
        if ([IO.File]::Exists($script:LockPath)) {
            try { $info = ([IO.File]::ReadAllText($script:LockPath, $Utf8NoBom)) -replace "[\r\n]+", " " } catch { }
        }
        if (-not $info) { $info = "unreadable" }
        $script:LockToken = ""
        Stop-Preflight "Session is locked by another run (lock file: $($script:LockPath), content: $($info.Trim())). If that run is no longer active, remove the lock file by hand and run again."
    }
    $script:LockHeld = $true
    try {
        try {
            $iso = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            # the exact content written is kept in memory: cleanup removes the lock only when the file holds exactly this
            $script:LockContent = "pid=$PID time=$iso token=$($script:LockToken)`n"
            $bytes = $Utf8NoBom.GetBytes($script:LockContent)
            $fs.Write($bytes, 0, $bytes.Length)
        } finally { $fs.Dispose() }
    } catch {
        # the token could not be written: the empty lock this run just created is removed again
        $script:LockHeld = $false
        try { Remove-Item -LiteralPath $script:LockPath -Force -ErrorAction Stop } catch { }
        Stop-Preflight "Unable to write the session lock: $($script:LockPath)"
    }
}

# Strict validation of the session file (it must be exactly what this script writes). Returns the number of the round
# about to run and the owned paths; stops (Stop-Preflight) on any problem.
function Read-SessionFile([bool]$RequireSidecar) {
    $fields = @{}
    try { $sLines = [IO.File]::ReadAllLines($script:SessionPath, (New-Object Text.UTF8Encoding($false, $true))) }
    catch { Stop-Preflight "Session file is invalid: unreadable." }
    foreach ($line in $sLines) {
        if ($line -eq "") { continue }
        $eq = $line.IndexOf("=")
        if ($eq -lt 0) { Stop-Preflight "Session file is invalid: malformed line." }
        $key = $line.Substring(0, $eq)
        if (@("version", "repo", "snapshot", "snapshot_sha256", "round", "owned") -cnotcontains $key) { Stop-Preflight "Session file is invalid: unknown field $key" }
        if (-not $fields.ContainsKey($key)) { $fields[$key] = New-Object Collections.Generic.List[string] }
        $fields[$key].Add($line.Substring($eq + 1))
    }
    foreach ($req in @("version", "repo", "snapshot", "snapshot_sha256", "round")) {
        if (-not $fields.ContainsKey($req) -or $fields[$req].Count -ne 1) { Stop-Preflight "Session file is invalid: duplicated or missing '$req' field." }
    }
    if ($fields["version"][0] -cne "1") { Stop-Preflight "Session file is invalid: unsupported version." }
    $sRepo = ConvertFrom-B64 $fields["repo"][0]
    if ($null -eq $sRepo) { Stop-Preflight "Session file is invalid: unreadable repo field." }
    if (-not $sRepo.Equals($script:RepoFull, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-Preflight "Session belongs to a different repository: $sRepo (this run: $($script:RepoFull)). A session must be continued with the same script flavour (.sh or .ps1) that started it."
    }
    $sSnap = ConvertFrom-B64 $fields["snapshot"][0]
    if ($null -eq $sSnap) { Stop-Preflight "Session file is invalid: unreadable snapshot field." }
    if (-not $sSnap.Equals($script:SnapSidecar, [StringComparison]::OrdinalIgnoreCase)) { Stop-Preflight "Session file is invalid: unexpected snapshot path: $sSnap" }
    $sSha = $fields["snapshot_sha256"][0]
    if ($sSha -cnotmatch '^[0-9a-f]{64}$') { Stop-Preflight "Session file is invalid: snapshot_sha256 is not a sha256 value." }
    $script:SnapSha = $sSha
    if ($RequireSidecar) {
        # the sidecar is identified by its content, not only by its name
        if (-not (Test-Path -LiteralPath $script:SnapSidecar) -and -not (Test-ReparsePoint $script:SnapSidecar)) { Stop-Preflight "Session snapshot not found: $($script:SnapSidecar)" }
        if (-not [IO.File]::Exists($script:SnapSidecar) -or (Test-ReparsePoint $script:SnapSidecar)) { Stop-Preflight "Session snapshot is not a regular file: $($script:SnapSidecar)" }
        try { $gotSha = Get-FileSha256 $script:SnapSidecar } catch { Stop-Preflight "Unable to read the session snapshot: $($script:SnapSidecar)" }
        if ($gotSha -cne $sSha) { Stop-Preflight "Session snapshot does not match the checksum recorded in the session file (it was replaced or modified): $($script:SnapSidecar) . The session cannot be continued; close it with -CloseSession after inspecting the files." }
    }
    if ($fields["round"][0] -notmatch '^[1-9][0-9]{0,8}$') { Stop-Preflight "Session file is invalid: round is not a positive integer: $($fields['round'][0])" }
    $ownedList = New-Object Collections.Generic.List[string]
    if ($fields.ContainsKey("owned")) {
        foreach ($enc in $fields["owned"]) {
            if ([string]::IsNullOrEmpty($enc)) { Stop-Preflight "Session file is invalid: empty owned entry." }
            $dec = ConvertFrom-B64 $enc
            if ($null -eq $dec) { Stop-Preflight "Session file is invalid: unreadable owned entry." }
            Test-OwnedPathValid $dec
            $ownedList.Add($dec)
        }
    }
    return @{ Round = ([int]$fields["round"][0] + 1); Owned = @(Get-SortedUnique $ownedList.ToArray()) }
}

# Win32 real path of an existing directory (every reparse point hop resolved), used to compare the repository
# with the session location when the repository itself is reached through a link.
function Get-Win32RealPath([string]$Path) {
    if (-not ('CodexImplementWin32.NativeMethods' -as [type])) {
        Add-Type -Namespace CodexImplementWin32 -Name NativeMethods -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
    IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern uint GetFinalPathNameByHandleW(IntPtr hFile, System.Text.StringBuilder lpszFilePath, uint cchFilePath, uint dwFlags);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool CloseHandle(IntPtr hObject);
'@
    }
    $h = [CodexImplementWin32.NativeMethods]::CreateFileW($Path, 0, 7, [IntPtr]::Zero, 3, 0x02000000, [IntPtr]::Zero)
    if ($h -eq [IntPtr]::new(-1)) { throw "Could not open path to resolve its real location: $Path" }
    try {
        $sb = New-Object Text.StringBuilder 32768
        $len = [CodexImplementWin32.NativeMethods]::GetFinalPathNameByHandleW($h, $sb, $sb.Capacity, 0)
        if ($len -eq 0 -or $len -ge $sb.Capacity) { throw "Could not resolve the real path of: $Path" }
        $resolved = $sb.ToString(0, [int]$len)
    } finally { [void][CodexImplementWin32.NativeMethods]::CloseHandle($h) }
    if ($resolved.StartsWith('\\?\UNC\')) { $resolved = '\\' + $resolved.Substring(8) }
    elseif ($resolved.StartsWith('\\?\')) { $resolved = $resolved.Substring(4) }
    return $resolved.TrimEnd("\", "/")
}

$exitCode = 1
$Repo = ""
$TaskFile = ""
$Model = ""
$Timeout = 600
$Allow = @()
$Session = ""
$CloseSession = $false
$AdoptChanges = $false
$script:RepoFull = ""
try {
    # --- Parse arguments ---
    $i = 0
    while ($i -lt $args.Count) {
        $name = "$($args[$i])".ToLowerInvariant()
        if (@("-repo", "-taskfile", "-model", "-timeout", "-allow", "-session", "-closesession", "-adoptchanges") -notcontains $name) {
            Stop-Preflight "Unknown option: $($args[$i]) (usage: -Repo <abs path> -TaskFile <path> [-Model NAME] [-Timeout SEC] [-Allow p1,p2] [-Session <path> [-AdoptChanges]] | -Repo <abs path> -Session <path> -CloseSession)"
        }
        if ($name -eq "-closesession") { $CloseSession = $true; $i++; continue }
        if ($name -eq "-adoptchanges") { $AdoptChanges = $true; $i++; continue }
        if ($i + 1 -ge $args.Count) { Stop-Preflight "$($args[$i]) requires a value." }
        $val = $args[$i + 1]
        $i += 2
        switch ($name) {
            "-repo"     { $Repo = "$val" }
            "-taskfile" { $TaskFile = "$val" }
            "-model"    { $Model = "$val" }
            "-session"  {
                if ([string]::IsNullOrWhiteSpace("$val")) { Stop-Preflight "-Session requires a non-empty value." }
                $Session = "$val"
            }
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
    if ($CloseSession) {
        if (-not $Session) { Stop-Preflight "-CloseSession requires -Session." }
        if (-not [string]::IsNullOrWhiteSpace($TaskFile)) { Stop-Preflight "-CloseSession cannot be combined with -TaskFile." }
        if ($AdoptChanges) { Stop-Preflight "-AdoptChanges cannot be combined with -CloseSession." }
    } else {
        if ([string]::IsNullOrWhiteSpace($TaskFile)) { Stop-Preflight "-TaskFile is required." }
        if ($AdoptChanges -and -not $Session) { Stop-Preflight "-AdoptChanges is only valid together with -Session (when continuing an existing session)." }
    }
    if ($Timeout -le 0) { Stop-Preflight "-Timeout must be a positive integer (got: $Timeout)." }
    if ($Model -and $Model -notmatch '^[A-Za-z0-9._:/-]+$') {
        Stop-Preflight "-Model contains unsafe characters: '$Model' (allowed: A-Z a-z 0-9 . _ : / -)"
    }
    if (-not [IO.File]::Exists($wrapper)) { Stop-Preflight "codex-wrapper.ps1 not found next to this script: $wrapper" }
    if (-not [IO.File]::Exists($verify)) { Stop-Preflight "codex-verify.ps1 not found next to this script: $verify" }
    if (-not [IO.File]::Exists($safety)) { Stop-Preflight "codex-implement-safety.txt not found next to this script: $safety" }

    if (-not $CloseSession) {
        if (-not (Test-Path -LiteralPath $TaskFile -PathType Leaf)) { Stop-Preflight "Task file not found: $TaskFile" }
        $taskFull = (Resolve-Path -LiteralPath $TaskFile).ProviderPath
        # Reject the task file or any parent directory (except the drive root) that is a reparse point.
        $taskRp = Find-ReparsePoint $taskFull
        if ($taskRp) { Stop-Preflight "Task file path must not be or pass through a symlink or reparse point: $taskRp" }
        $taskText = [IO.File]::ReadAllText($taskFull, $Utf8NoBom).TrimStart([char]0xFEFF)
        if ([string]::IsNullOrWhiteSpace($taskText)) { Stop-Preflight "Task file is empty: $taskFull" }
    }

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

    $script:RepoFull = $repoFull

    # --- Session path, lock, -CloseSession ---
    $isContinuation = $false
    $owned = @()
    $round = 1
    $snapFile = ""
    if ($Session) {
        $sessFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Session)
        $sessLeaf = [IO.Path]::GetFileName($sessFull)
        $sessParent = [IO.Path]::GetDirectoryName($sessFull)
        if (-not $sessLeaf -or -not $sessParent) { Stop-Preflight "Session path is not a file path: $Session" }
        if (-not (Test-Path -LiteralPath $sessParent -PathType Container)) { Stop-Preflight "Session directory not found: $sessParent" }
        $sessParentFull = (Resolve-Path -LiteralPath $sessParent).ProviderPath.TrimEnd("\", "/")
        # a parent directory that is a link could hide a session file inside the repository
        $sessRp = Find-ReparsePoint $sessParentFull
        if ($sessRp) { Stop-Preflight "Session path must not pass through a symlink or reparse point: $sessRp" }
        $script:SessionPath = Join-Path $sessParentFull $sessLeaf
        $script:SnapSidecar = "$($script:SessionPath).snapshot"
        $script:LockPath = "$($script:SessionPath).lock"
        if ([IO.Directory]::Exists($script:SessionPath)) { Stop-Preflight "Session path is a directory: $($script:SessionPath)" }
        $repoReal = $repoFull
        try { $repoReal = Get-Win32RealPath $repoFull } catch { Stop-Preflight "Unable to resolve the real path of the repository: $repoFull" }
        # the session location and the repository are both resolved with the same function (Win32 real path: every
        # link hop and 8.3 short name resolved), and compared in that form as well as in the form given
        $sessParentReal = $sessParentFull
        try { $sessParentReal = Get-Win32RealPath $sessParentFull } catch { Stop-Preflight "Unable to resolve the real path of the session directory: $sessParentFull" }
        $sessRealBase = Join-Path $sessParentReal $sessLeaf
        foreach ($sp in @($script:SessionPath, $script:SnapSidecar, $script:LockPath, $sessRealBase, "$sessRealBase.snapshot", "$sessRealBase.lock")) {
            if ((Test-PathWithin $sp $repoFull) -or (Test-PathWithin $sp $repoReal)) {
                Stop-Preflight "Session file must be outside the repository: $($script:SessionPath)"
            }
        }
        if (Test-ReparsePoint $script:SessionPath) { Stop-Preflight "Session file must not be a link: $($script:SessionPath)" }
        if (Test-ReparsePoint $script:SnapSidecar) { Stop-Preflight "Session snapshot must not be a link: $($script:SnapSidecar)" }
        Enter-SessionLock
    }
    if ($CloseSession) {
        if (-not [IO.File]::Exists($script:SessionPath)) { Stop-Preflight "Session file not found: $($script:SessionPath)" }
        # only a valid session of this repository is removed (nothing is deleted when the file is something else)
        $null = Read-SessionFile $false
        if ((Test-Path -LiteralPath $script:SnapSidecar) -or (Test-ReparsePoint $script:SnapSidecar)) {
            if (-not [IO.File]::Exists($script:SnapSidecar) -or (Test-ReparsePoint $script:SnapSidecar)) {
                Stop-Preflight "Session snapshot is not a regular file, nothing was removed (inspect the files and remove them by hand): $($script:SnapSidecar)"
            }
            # only the file this session recorded is deleted: any other content is left in place and nothing is removed
            try { $closeSha = Get-FileSha256 $script:SnapSidecar } catch { Stop-Preflight "Unable to read the session snapshot, nothing was removed (inspect the files and remove them by hand): $($script:SnapSidecar)" }
            if ($closeSha -cne $script:SnapSha) {
                Stop-Preflight "Session snapshot does not match the checksum recorded in the session file, nothing was removed (inspect the files and remove them by hand): $($script:SnapSidecar)"
            }
            # the snapshot goes first and the session file last, so a failed close can be repeated with the same command
            try { Remove-Item -LiteralPath $script:SnapSidecar -Force -ErrorAction Stop }
            catch { Stop-Preflight "Unable to remove the session snapshot: $($script:SnapSidecar)" }
        } else {
            [Console]::Error.WriteLine("CODEX: the session snapshot was already missing: $($script:SnapSidecar)")
        }
        try { Remove-Item -LiteralPath $script:SessionPath -Force -ErrorAction Stop }
        catch { Stop-Preflight "Unable to remove the session file: $($script:SessionPath)" }
        Write-Output "$SessionSentinel closed path=$($script:SessionPath)"
        Remove-TempArtifacts
        exit 0
    }

    # --- Working tree state: clean (no session / new session) or only owned paths (continuation) ---
    if ($Session -and (Test-Path -LiteralPath $script:SessionPath)) {
        if (-not [IO.File]::Exists($script:SessionPath)) { Stop-Preflight "Session path exists but is not a regular file: $($script:SessionPath)" }
        $isContinuation = $true
    }
    if ($isContinuation) {
        $sess = Read-SessionFile $true
        $round = $sess.Round
        $owned = @($sess.Owned)
        try { $dirtyNow = @(Get-DirtyPaths $repoFull) } catch { Stop-Preflight "Unable to read git status." }
        $ownedSet = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        foreach ($p in $owned) { [void]$ownedSet.Add($p) }
        $outside = @($dirtyNow | Where-Object { -not $ownedSet.Contains($_) })
        if ($outside.Count -gt 0) {
            if (-not $AdoptChanges) {
                Stop-Preflight "Working tree has changes outside this delegation session: $(Join-Display $outside) . Commit or stash them, or add them to the session with -AdoptChanges after confirming they belong to this work."
            }
            $owned = @(Get-SortedUnique @($owned + $outside))
            Write-Output "$SessionSentinel adopted=$($outside.Count) paths=$(Join-Display $outside)"
            [Console]::Error.WriteLine("CODEX: adopted=$(Join-Display $outside)")
        }
    } else {
        if ($AdoptChanges) { Stop-Preflight "-AdoptChanges is only valid when continuing an existing session (no session file at $($script:SessionPath))." }
        # --untracked-files=all: a status.showUntrackedFiles=no setting must not hide untracked files here
        $statusOut = @(& git -C $repoFull status --porcelain --untracked-files=all --ignore-submodules=none)
        if ($LASTEXITCODE -ne 0) { Stop-Preflight "Unable to read git status." }
        if ($statusOut.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace(($statusOut -join ""))) {
            Stop-Preflight "Working tree is not clean. Commit or stash your changes first."
        }
        if ($Session -and (Test-Path -LiteralPath $script:SnapSidecar)) {
            Stop-Preflight "Session snapshot exists without a session file: $($script:SnapSidecar) . Remove it by hand if it is a leftover."
        }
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
    # Continuation of a session: no new snapshot, verification compares with the snapshot of round 1.
    # New session: the snapshot is written to the sidecar next to the session file and kept; a run that stops
    # before Codex starts removes what it created here (RollbackArmed). No session: a temporary snapshot.
    if ($isContinuation) {
        $snapFile = $script:SnapSidecar
    } else {
        $snapArgs = @("-Snapshot", "-Repo", $repoFull)
        if ($Session) {
            $snapArgs += @("-Out", $script:SnapSidecar)
            $script:SnapCreated = $true; $script:RollbackArmed = $true
        }
        $snapOut = @(& powershell -ExecutionPolicy Bypass -NoProfile -File $verify @snapArgs)
        $snapCode = $LASTEXITCODE
        if ($snapCode -ne 0) {
            foreach ($line in $snapOut) { Write-Output $line }
            Stop-Preflight "codex-verify snapshot failed (exit=$snapCode)." }
        $snapLine = @($snapOut | Where-Object { "$_".StartsWith("SNAPSHOT: ") }) | Select-Object -Last 1
        if (-not $snapLine) { Stop-Preflight "codex-verify snapshot did not report a SNAPSHOT: path." }
        if ($Session) {
            # the sidecar is kept: it is not a temporary file and must not be removed by Remove-TempArtifacts
            if (-not [IO.File]::Exists($script:SnapSidecar)) { Stop-Preflight "codex-verify snapshot did not create the session snapshot: $($script:SnapSidecar)" }
            $snapFile = $script:SnapSidecar
            try {
                $fsNew = [IO.File]::Open($script:SessionPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                $fsNew.Dispose()
            } catch { Stop-Preflight "Could not create session file exclusively: $($script:SessionPath)" }
            $script:SessionCreated = $true
            try { $script:SnapSha = Get-FileSha256 $snapFile }
            catch { Stop-Preflight "Unable to compute the checksum of the session snapshot: $snapFile" }
            try { Write-SessionFile $script:SessionPath $snapFile $script:SnapSha 1 @() }
            catch { Stop-Preflight "Unable to write the session file: $($script:SessionPath)" }
        } else {
            $script:SnapshotPath = ("$snapLine").Substring(10).Trim()
            $snapFile = $script:SnapshotPath
        }
    }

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

    # Fingerprints (kept only in memory) of what the result depends on and Codex could reach: the snapshot used for
    # the verification and, in a session, the session file. The location outside the repository is not a protection
    # by itself (the sandbox may allow the temporary directory), so a change made during the run is detected afterwards.
    try {
        $fpSnapBefore = Get-Fingerprint $snapFile
        if ($Session) { $fpSessBefore = Get-Fingerprint $script:SessionPath }
    } catch { Stop-Preflight "Unable to fingerprint the snapshot or the session file." }

    $script:RollbackArmed = $false   # Codex starts now: from here on the session files stay
    Write-Output "--- codex response ---"
    $script:CodexCalled = $true   # from here on nothing may leave the script without the result line (see the catch block)
    & powershell -ExecutionPolicy Bypass -NoProfile -File $wrapper @wrapperArgs
    $codexExit = $LASTEXITCODE
    $script:CodexExitForResult = "$codexExit"

    # --- Git execution guard: compare, before anything that could call git ---
    # A failure to collect "after" is treated as a change.
    try { $guardChanges = @(Compare-GitGuardState $guardBefore (Get-GitGuardState $repoFull)) }
    catch { $guardChanges = @("unverifiable: $($_.Exception.Message)") }
    if ($guardChanges.Count -gt 0) {
        foreach ($gc in $guardChanges) { [Console]::Error.WriteLine("CODEX: git guard: $gc") }
        Write-Output "[CODEX_GIT_CONFIG_CHANGED] Files that control Git execution changed during the run, so no git command was run (no verification; the working tree was left as is). Changed: $($guardChanges -join '; ')"
        Remove-TempArtifacts
        if ($codexExit -eq 0) { $codexLabelG = "ok" } else { $codexLabelG = "failed(exit=$codexExit)" }
        $script:ResultPrinted = $true
        Write-Output "$ResultSentinel codex=$codexLabelG verify=skipped"
        exit 6
    }

    # --- Did Codex touch the snapshot or the session file? (reads files only, no git command) ---
    $snapChanged = $false
    $sessChanged = $false
    try { $fpSnapAfter = Get-Fingerprint $snapFile } catch { $fpSnapAfter = "unreadable" }
    if ($fpSnapAfter -cne $fpSnapBefore) { $snapChanged = $true }
    if ($Session) {
        try { $fpSessAfter = Get-Fingerprint $script:SessionPath } catch { $fpSessAfter = "unreadable" }
        if ($fpSessAfter -cne $fpSessBefore) { $sessChanged = $true }
    }

    # --- Verification (always, even if Codex failed) ---
    Write-Output "--- verification ---"
    if ($snapChanged) {
        # the snapshot is the reference of the check: a changed one is not trusted, so nothing is compared with it
        Write-Output "[CODEX_VERIFY_ERROR] The snapshot changed during the run ($snapFile), so it was not used and the working tree was not verified."
        [Console]::Error.WriteLine("Error: the snapshot changed during the run; verification was not performed.")
        $verifyExit = 4
    } else {
        $checkArgs = @("-Check", "-Repo", $repoFull, "-SnapshotFile", $snapFile)
        $allowJoined = (@($Allow | Where-Object { $_ }) -join ",")
        if ($allowJoined) { $checkArgs += @("-Allow", $allowJoined) }
        & powershell -ExecutionPolicy Bypass -NoProfile -File $verify @checkArgs
        $verifyExit = $LASTEXITCODE
    }

    # --- Session update (the guard passed, so git may run again) ---
    # owned = previous owned + every path that is dirty now. A failure here is reported as exit 5.
    $sessionWriteFailed = $false
    $sessionFailReason = "could not update the session file"
    if ($Session) {
        try {
            if ($snapChanged) { $sessionFailReason = "the snapshot changed during the run"; throw "snapshot changed" }
            if ($sessChanged) { $sessionFailReason = "the session file changed during the run"; throw "session file changed" }
            $finalDirty = @(Get-DirtyPaths $repoFull)
            $newOwned = @(Get-SortedUnique @($owned + $finalDirty))
            Write-SessionFile $script:SessionPath $snapFile $script:SnapSha $round $newOwned
            Write-Output "$SessionSentinel round=$round owned=$($newOwned.Count) path=$($script:SessionPath)"
            [Console]::Error.WriteLine("CODEX: owned=$(Join-Display $newOwned)")
        } catch {
            $sessionWriteFailed = $true
            Write-Output "$SessionSentinel update_failed path=$($script:SessionPath)"
            [Console]::Error.WriteLine("Error: $sessionFailReason ($($script:SessionPath)). The session was not updated: do not continue it. The working tree is as Codex left it; inspect it and close or recreate the session.")
        }
    }

    Remove-TempArtifacts

    if ($codexExit -eq 0) { $codexLabel = "ok" } else { $codexLabel = "failed(exit=$codexExit)" }
    if ($verifyExit -eq 0) { $verifyLabel = "ok" }
    elseif ($verifyExit -eq 2) { $verifyLabel = "violation" }
    else { $verifyLabel = "error" }
    $script:ResultPrinted = $true
    Write-Output "$ResultSentinel codex=$codexLabel verify=$verifyLabel"

    # Precedence (most severe first): 6 (above) > 2 > 4 > 5 > 3 > 0
    # A session update failure must not hide a violation or a failed verification from a caller that
    # only looks at the exit code; the next round fails closed anyway when the session is stale.
    if ($verifyExit -eq 2) { $exitCode = 2 }
    elseif ($verifyExit -ne 0) { $exitCode = 4 }
    elseif ($sessionWriteFailed) { $exitCode = 5 }
    elseif ($codexExit -ne 0) { $exitCode = 3 }
    else { $exitCode = 0 }
} catch {
    $msg = "$($_.Exception.Message)"
    if ($msg.StartsWith("PREFLIGHT:")) { $msg = $msg.Substring(10) }
    Write-Output "$ErrorSentinel $msg"
    [Console]::Error.WriteLine("Error: $msg")
    $exitCode = 1
    if ($script:CodexCalled -and -not $script:ResultPrinted) {
        # a failure that was not foreseen after the Codex call: the result line is still printed last
        $script:ResultPrinted = $true
        try { Remove-TempArtifacts } catch { }
        if (-not $script:CodexExitForResult) { $cl = "failed(exit=unknown)" }
        elseif ($script:CodexExitForResult -eq "0") { $cl = "ok" }
        else { $cl = "failed(exit=$($script:CodexExitForResult))" }
        Write-Output "$ResultSentinel codex=$cl verify=error"
        $exitCode = 4
    }
} finally {
    Remove-TempArtifacts
}
exit $exitCode
