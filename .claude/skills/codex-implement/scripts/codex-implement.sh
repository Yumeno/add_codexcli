#!/usr/bin/env bash
# codex-implement.sh - One-command wrapper for the /codex-implement workflow.
# Usage: bash codex-implement.sh --repo <abs path> --task-file <path>
#            [--model NAME] [--timeout SEC] [--allow PATTERN]...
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

set -euo pipefail

ERROR_SENTINEL="[CODEX_IMPLEMENT_ERROR]"
RESULT_SENTINEL="[CODEX_IMPLEMENT_RESULT]"

SPEC_FILE=""
SNAPSHOT_PATH=""

# Always attempts to remove both files; a failure only produces a warning so it
# can never change the result line or the exit code.
cleanup() {
    local p
    for p in "$SPEC_FILE" "$SNAPSHOT_PATH"; do
        [[ -n "$p" ]] || continue
        if ! rm -f -- "$p" 2>/dev/null; then
            printf 'Warning: failed to remove temporary file: %s\n' "$p" >&2
        fi
    done
    SPEC_FILE=""
    SNAPSHOT_PATH=""
    return 0
}
trap cleanup EXIT

# die <message>: sentinel on stdout, same message on stderr, exit 1.
die() {
    printf '%s %s\n' "$ERROR_SENTINEL" "$*"
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

# Git execution guard: a change to a file that controls git (config, config.worktree, commondir, hooks/*, the
# .git file of a worktree, included config files) can make the next git command run arbitrary code
# (core.fsmonitor, core.pager, diff.external, hooks ...). So the state of these files is recorded before Codex
# starts, and after Codex exits it is compared by reading the files directly, before any git command runs.
# This code never calls git.
# Record format (one entry per path; codex-implement.ps1 uses the same format except that its "file" entries
# have no executable-bit field, because Windows has no exec bit and Git for Windows does not gate hooks on it;
# snapshots are never exchanged between the two scripts):
#   file <sha256 of the content> <x|->  a regular file; x / - = executable bit set / not set (shell test -x)
#   symlink <link target string>      a symbolic link: never followed when walking a directory
#   other                             anything else (FIFO, device, socket): only the kind, never opened
#   dir / missing                     a directory marker / a path that does not exist (so a later creation is a change)
# Directories are descended into (except links). A hooks directory that is itself a link is recorded as the
# link entry plus, under "<path> (link content)", the tree behind it (its files are keyed below the link path).
# Hooks are recorded for <common>/hooks and for EVERY core.hooksPath value found in any parsed config file
# (precedence is not evaluated; relative values are relative to the working tree root).
# Any failure to list, open, hash or resolve something makes guard_collect return 1 (message in GUARD_ERR);
# the callers then stop without running git.
GUARD_ERR=''
GUARD_HP=(); GUARD_HOOKS=(); GUARD_INC=()
declare -A GUARD_STACK=() GUARD_DONE=()
guard_entry() {
    local f="$1" t
    if [[ -L "$f" ]]; then
        t="$(readlink -- "$f")" || return 1
        printf 'symlink %s' "$t"; return 0
    fi
    [[ -d "$f" ]] && return 1                      # directories are never entries
    [[ -f "$f" ]] || { printf 'other'; return 0; }   # FIFO, device, socket ...: only the kind, never opened
    guard_sha "$f"
}
guard_sha() {
    # guard_sha FILE: prints "file <sha256>" of the content (read through links)
    local h
    if command -v sha256sum >/dev/null 2>&1; then h="$(sha256sum -- "$1")" || return 1
    else h="$(shasum -a 256 -- "$1")" || return 1; fi
    h="${h#\\}"; h="${h%% *}"
    [[ "$h" =~ ^[0-9a-f]{64}$ ]] || return 1
    # the executable bit is part of the entry: making an existing hook executable activates it without
    # changing its content (shell test only, no stat)
    if [[ -x "$1" ]]; then printf 'file %s x' "$h"; else printf 'file %s -' "$h"; fi
}
# --- config include following (git's include.path / includeIf.<condition>.path), parsed without git ---
# The parser mirrors git's config.c: case-insensitive section and variable names, "..." subsections, quoted
# values with \n \t \b \\ \" escapes, ; and # comments, backslash-newline continuation, CRLF, leading BOM.
# Anything it cannot parse, and anything it cannot resolve (~user/, %(prefix)/, empty paths, a directory as the
# target, nesting deeper than 10, a cycle), is a failure: the guard stops instead of guessing.
# Conditions of includeIf are never evaluated: every includeIf target is followed.
guard_is_space() { [[ "$1" == ' ' || "$1" == $'\t' || "$1" == $'\n' || "$1" == $'\r' ]]; }
guard_parse_config() {
    # guard_parse_config TEXT: fills GUARD_INC with the values of every "path" variable of include/includeIf sections
    local LC_ALL=C
    local t="$1" n i=0 c sec first name val quote space comment isinc=0 hassub=0 iscore=0
    GUARD_INC=(); GUARD_HOOKS=()
    n=${#t}
    while (( i < n )); do
        c="${t:i:1}"
        if guard_is_space "$c"; then i=$((i + 1)); continue; fi
        if [[ "$c" == '#' || "$c" == ';' ]]; then
            while (( i < n )) && [[ "${t:i:1}" != $'\n' ]]; do i=$((i + 1)); done
            continue
        fi
        if [[ "$c" == '[' ]]; then
            i=$((i + 1)); sec=''; hassub=0
            while :; do
                (( i < n )) || return 1
                c="${t:i:1}"; i=$((i + 1))
                if [[ "$c" == ']' ]]; then break; fi
                if guard_is_space "$c"; then
                    [[ "$c" != $'\n' ]] || return 1
                    while :; do
                        (( i < n )) || return 1
                        c="${t:i:1}"; i=$((i + 1))
                        [[ "$c" != $'\n' ]] || return 1
                        guard_is_space "$c" || break
                    done
                    [[ "$c" == '"' ]] || return 1
                    while :; do
                        (( i < n )) || return 1
                        c="${t:i:1}"; i=$((i + 1))
                        [[ "$c" != $'\n' ]] || return 1
                        [[ "$c" != '"' ]] || break
                        if [[ "$c" == '\' ]]; then
                            (( i < n )) || return 1
                            c="${t:i:1}"; i=$((i + 1))
                            [[ "$c" != $'\n' ]] || return 1
                        fi
                    done
                    (( i < n )) && [[ "${t:i:1}" == ']' ]] || return 1
                    i=$((i + 1)); hassub=1; break
                fi
                case "$c" in
                    [a-zA-Z0-9.-]) sec+="$c" ;;
                    *) return 1 ;;
                esac
            done
            sec="${sec,,}"; first="${sec%%.*}"
            if [[ "$first" == include || "$first" == includeif ]]; then isinc=1; else isinc=0; fi
            # core.hooksPath lives in the plain [core] section (no subsection)
            if [[ "$sec" == core && "$hassub" -eq 0 ]]; then iscore=1; else iscore=0; fi
            continue
        fi
        case "$c" in
            [a-zA-Z]) ;;
            *) return 1 ;;
        esac
        name=''
        while (( i < n )); do
            c="${t:i:1}"
            case "$c" in
                [a-zA-Z0-9-]) name+="$c"; i=$((i + 1)) ;;
                *) break ;;
            esac
        done
        name="${name,,}"
        while (( i < n )) && [[ "${t:i:1}" == ' ' || "${t:i:1}" == $'\t' ]]; do i=$((i + 1)); done
        if (( i >= n )) || [[ "${t:i:1}" == $'\n' ]]; then
            # a variable without a value: git refuses a valueless include path, so do we
            if (( isinc )) && [[ "$name" == path ]]; then return 1; fi
            if (( iscore )) && [[ "$name" == hookspath ]]; then return 1; fi
            continue
        fi
        [[ "${t:i:1}" == '=' ]] || return 1
        i=$((i + 1))
        val=''; quote=0; space=0; comment=0
        while :; do
            if (( i >= n )); then c=$'\n'; else c="${t:i:1}"; i=$((i + 1)); fi
            if [[ "$c" == $'\n' ]]; then
                (( quote == 0 )) || return 1
                break
            fi
            if (( comment )); then continue; fi
            if (( quote == 0 )) && guard_is_space "$c"; then
                if [[ -n "$val" ]]; then space=$((space + 1)); fi
                continue
            fi
            if (( quote == 0 )) && [[ "$c" == ';' || "$c" == '#' ]]; then comment=1; continue; fi
            while (( space > 0 )); do val+=' '; space=$((space - 1)); done
            if [[ "$c" == '\' ]]; then
                if (( i >= n )); then c=$'\n'; else c="${t:i:1}"; i=$((i + 1)); fi
                case "$c" in
                    $'\n') ;;
                    t) val+=$'\t' ;;
                    b) val+=$'\b' ;;
                    n) val+=$'\n' ;;
                    '\') val+='\' ;;
                    '"') val+='"' ;;
                    *) return 1 ;;
                esac
                continue
            fi
            if [[ "$c" == '"' ]]; then quote=$((1 - quote)); continue; fi
            val+="$c"
        done
        if (( isinc )) && [[ "$name" == path ]]; then GUARD_INC+=("$val"); fi
        if (( iscore )) && [[ "$name" == hookspath ]]; then GUARD_HOOKS+=("$val"); fi
    done
    return 0
}
guard_resolve_include() {
    # guard_resolve_include VALUE INCLUDING_FILE: sets GUARD_RESOLVED (git rules: ~/ = home, relative = next to the
    # including file; ~user/ and %(prefix)/ are not supported and fail)
    local v="$1" from="$2"
    GUARD_RESOLVED=''
    [[ -n "$v" ]] || return 1
    case "$v" in
        '~/'*) [[ -n "${HOME:-}" ]] || return 1; GUARD_RESOLVED="$HOME/${v#\~/}"; return 0 ;;
        '~'*) return 1 ;;
        '%(prefix)/'*) return 1 ;;
    esac
    if [[ "$v" == /* || "$v" =~ ^[A-Za-z]:[\\/] || "$v" == '\\'* ]]; then GUARD_RESOLVED="$v"; else GUARD_RESOLVED="${from%/*}/$v"; fi
    return 0
}
guard_record() {
    # guard_record KEY FILE ARRAYNAME: records a top-level guard file (config, config.worktree, .git file, commondir).
    # When it is a link, the target string is not enough: the content behind it is recorded too, under
    # "KEY (link content)", like include targets. A directory behind the link fails; a dangling link is "missing".
    local key="$1" f="$2" e
    local -n _gr="$3"
    e="$(guard_entry "$f")" || return 1
    _gr["$key"]="$e"
    [[ -L "$f" ]] || return 0
    if [[ -f "$f" ]]; then
        e="$(guard_sha "$f")" || return 1
        _gr["$key (link content)"]="$e"
    elif [[ -e "$f" ]]; then return 1
    else _gr["$key (link content)"]="missing"; fi
    return 0
}
guard_add_config() {
    # guard_add_config FILE DEPTH ARRAYNAME: parses FILE (an already recorded config file) and records every include target
    local f="$1" depth="$2" text target v e
    local -n _gg="$3"
    local -a incs
    if (( depth > 10 )); then GUARD_ERR="config include nesting is deeper than 10 at $f"; return 1; fi
    if [[ "${GUARD_STACK[$f]-}" == 1 ]]; then GUARD_ERR="config include cycle at $f"; return 1; fi
    if [[ -n "${GUARD_DONE[$f]+x}" ]]; then return 0; fi
    GUARD_STACK["$f"]=1
    if ! text="$(cat -- "$f" && printf x)"; then GUARD_ERR="cannot read config file $f"; return 1; fi
    text="${text%x}"
    text="${text//$'\r\n'/$'\n'}"
    text="${text#$'\xef\xbb\xbf'}"
    if ! guard_parse_config "$text"; then GUARD_ERR="cannot parse config file $f"; return 1; fi
    incs=("${GUARD_INC[@]+"${GUARD_INC[@]}"}")
    for v in "${GUARD_HOOKS[@]+"${GUARD_HOOKS[@]}"}"; do GUARD_HP+=("$v"); done
    for v in "${incs[@]+"${incs[@]}"}"; do
        guard_resolve_include "$v" "$f" || { GUARD_ERR="cannot resolve include path '$v' in $f"; return 1; }
        target="$GUARD_RESOLVED"
        if [[ -L "$target" ]]; then
            e="$(guard_entry "$target")" || { GUARD_ERR="cannot record included file $target"; return 1; }
            _gg["$target"]="$e"
            if [[ -f "$target" ]]; then
                e="$(guard_sha "$target")" || { GUARD_ERR="cannot record included file $target"; return 1; }
                _gg["$target (link content)"]="$e"
                guard_add_config "$target" $((depth + 1)) "$3" || return 1
            elif [[ -e "$target" ]]; then GUARD_ERR="included path is not a file: $target"; return 1
            else _gg["$target (link content)"]="missing"; fi
        elif [[ -f "$target" ]]; then
            e="$(guard_entry "$target")" || { GUARD_ERR="cannot record included file $target"; return 1; }
            _gg["$target"]="$e"
            guard_add_config "$target" $((depth + 1)) "$3" || return 1
        elif [[ -e "$target" ]]; then GUARD_ERR="included path is not a file: $target"; return 1
        else _gg["$target"]="missing"; fi
    done
    GUARD_STACK["$f"]=0
    GUARD_DONE["$f"]=1
    return 0
}
guard_collect() {
    # guard_collect ARRAYNAME: fills an associative array path -> entry; returns 1 (GUARD_ERR set) on any failure
    local -n _g="$1"
    _g=()
    GUARD_ERR=''
    GUARD_STACK=(); GUARD_DONE=(); GUARD_HP=()
    local dot_git="$REPO_REAL/.git" git_dir common text p c f dir name e
    git_dir="$dot_git"
    if [[ -L "$dot_git" || ! -d "$dot_git" ]]; then
        [[ -f "$dot_git" ]] || { GUARD_ERR="cannot read $dot_git"; return 1; }
        guard_record "$dot_git (gitdir file)" "$dot_git" "$1" || { GUARD_ERR="cannot record $dot_git"; return 1; }
        IFS= read -r text <"$dot_git" || [[ -n "$text" ]] || { GUARD_ERR="cannot read $dot_git"; return 1; }
        text="${text%$'\r'}"
        [[ "$text" == gitdir:* ]] || { GUARD_ERR="$dot_git has no gitdir line"; return 1; }
        p="${text#gitdir:}"; p="${p#"${p%%[![:space:]]*}"}"; p="${p%"${p##*[![:space:]]}"}"
        [[ -n "$p" ]] || { GUARD_ERR="$dot_git has an empty gitdir"; return 1; }
        [[ "$p" == /* || "$p" =~ ^[A-Za-z]:[\\/] ]] || p="$REPO_REAL/$p"
        git_dir="$p"
        [[ -d "$git_dir" ]] || { GUARD_ERR="gitdir not found: $git_dir"; return 1; }
    fi
    common="$git_dir"
    if [[ -e "$git_dir/commondir" || -L "$git_dir/commondir" ]]; then
        guard_record "$git_dir/commondir" "$git_dir/commondir" "$1" || { GUARD_ERR="cannot record $git_dir/commondir"; return 1; }
        IFS= read -r c <"$git_dir/commondir" || [[ -n "$c" ]] || { GUARD_ERR="cannot read $git_dir/commondir"; return 1; }
        c="${c%$'\r'}"
        [[ -n "$c" ]] || { GUARD_ERR="commondir is empty: $git_dir/commondir"; return 1; }
        [[ "$c" == /* || "$c" =~ ^[A-Za-z]:[\\/] ]] || c="$git_dir/$c"
        common="$c"
        [[ -d "$common" ]] || { GUARD_ERR="commondir target not found: $common"; return 1; }
    fi
    for dir in "$common" "$git_dir"; do
        for name in config config.worktree; do
            f="$dir/$name"
            if [[ -e "$f" || -L "$f" ]]; then
                guard_record "$f" "$f" "$1" || { GUARD_ERR="cannot record $f"; return 1; }
                guard_add_config "$f" 0 "$1" || return 1     # follow include.path / includeIf.*.path (never evaluates conditions)
            fi
        done
    done
    if [[ -e "$common/hooks" || -L "$common/hooks" ]]; then
        guard_hooks_dir "$common/hooks" "$1" || return 1
    fi
    # every core.hooksPath value found in a parsed config file (no precedence evaluation)
    local v hp
    for v in "${GUARD_HP[@]+"${GUARD_HP[@]}"}"; do
        guard_resolve_hookspath "$v" || { GUARD_ERR="cannot resolve core.hooksPath '$v'"; return 1; }
        hp="$GUARD_RESOLVED"
        guard_hooks_dir "$hp" "$1" || return 1
    done
    return 0
}
guard_resolve_hookspath() {
    # guard_resolve_hookspath VALUE: sets GUARD_RESOLVED. ~/ = home, ~user/ and %(prefix)/ fail, an empty value fails
    # (git does not treat it as "use the default"), a relative path is relative to the working tree root
    local v="$1"
    GUARD_RESOLVED=''
    [[ -n "$v" ]] || return 1
    case "$v" in
        '~/'*) [[ -n "${HOME:-}" ]] || return 1; GUARD_RESOLVED="$HOME/${v#\~/}"; return 0 ;;
        '~'*) return 1 ;;
        '%(prefix)/'*) return 1 ;;
    esac
    if [[ "$v" == /* || "$v" =~ ^[A-Za-z]:[\\/] || "$v" == '\\'* ]]; then GUARD_RESOLVED="$v"; else GUARD_RESOLVED="$REPO_REAL/$v"; fi
    return 0
}
guard_hooks_tree() {
    # guard_hooks_tree DIR ARRAYNAME: records every non-directory entry below DIR (a link given as DIR is followed
    # for the command-line argument only; links found below it are entries and are not followed)
    local d="$1" f list errf e
    local -n _ht="$2"
    list="$(mktemp)" || { GUARD_ERR="mktemp failed"; return 1; }
    errf="$list.err"
    if ! find -H "$d" -mindepth 1 ! -type d -print0 >"$list" 2>"$errf"; then
        GUARD_ERR="cannot list $d"; rm -f "$list" "$errf"; return 1
    fi
    while IFS= read -r -d '' f; do
        e="$(guard_entry "$f")" || { GUARD_ERR="cannot record $f"; rm -f "$list" "$errf"; return 1; }
        _ht["$f"]="$e"
    done <"$list"
    rm -f "$list" "$errf"
    return 0
}
guard_hooks_dir() {
    # guard_hooks_dir DIR ARRAYNAME: records a hooks directory (default or core.hooksPath)
    local d="$1" e
    local -n _hd="$2"
    if [[ -L "$d" ]]; then
        e="$(guard_entry "$d")" || { GUARD_ERR="cannot record $d"; return 1; }
        _hd["$d"]="$e"
        if [[ -d "$d" ]]; then
            _hd["$d (link content)"]="dir"
            guard_hooks_tree "$d" "$2" || return 1
        elif [[ -f "$d" ]]; then
            e="$(guard_sha "$d")" || { GUARD_ERR="cannot record $d"; return 1; }
            _hd["$d (link content)"]="$e"
        elif [[ -e "$d" ]]; then
            _hd["$d (link content)"]="other"
        else _hd["$d (link content)"]="missing"; fi
    elif [[ ! -e "$d" ]]; then
        _hd["$d"]="missing"                         # a later creation shows up as a change
    elif [[ -d "$d" ]]; then
        _hd["$d"]="dir"                             # the existence of a real hooks directory is recorded too
        guard_hooks_tree "$d" "$2" || return 1
    else
        e="$(guard_entry "$d")" || { GUARD_ERR="cannot record $d"; return 1; }
        _hd["$d"]="$e"                              # exists but is neither a directory nor a link: one entry
    fi
    return 0
}
guard_compare() {
    # guard_compare BEFORE AFTER: prints one line per change
    local -n _b="$1" _a="$2"
    local k
    for k in "${!_b[@]}"; do
        if [[ -z "${_a[$k]+x}" ]]; then printf 'removed: %s\n' "$k"
        elif [[ "${_a[$k]}" != "${_b[$k]}" ]]; then printf 'modified: %s\n' "$k"; fi
    done
    for k in "${!_a[@]}"; do [[ -n "${_b[$k]+x}" ]] || printf 'added: %s\n' "$k"; done
    return 0
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WRAPPER="$SCRIPT_DIR/codex-wrapper.sh"
VERIFY="$SCRIPT_DIR/codex-verify.sh"
SAFETY="$SCRIPT_DIR/codex-implement-safety.txt"

REPO=""
TASK_FILE=""
MODEL=""
TIMEOUT=600
ALLOWS=()

require_value() {
    [[ "$2" -ge 1 ]] || die "$1 requires a value."
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --repo)      require_value "$1" "$(( $# - 1 ))"; REPO="$2"; shift 2 ;;
        --task-file) require_value "$1" "$(( $# - 1 ))"; TASK_FILE="$2"; shift 2 ;;
        --model)     require_value "$1" "$(( $# - 1 ))"; MODEL="$2"; shift 2 ;;
        --timeout)   require_value "$1" "$(( $# - 1 ))"; TIMEOUT="$2"; shift 2 ;;
        --allow)     require_value "$1" "$(( $# - 1 ))"; ALLOWS+=("$2"); shift 2 ;;
        *) die "Unknown option: $1 (usage: --repo <abs path> --task-file <path> [--model NAME] [--timeout SEC] [--allow PATTERN]...)" ;;
    esac
done

# --- Preflight ---
[[ -n "$REPO" ]] || die "--repo is required."
[[ -n "$TASK_FILE" ]] || die "--task-file is required."
if [[ ! "$TIMEOUT" =~ ^[0-9]+$ || "$TIMEOUT" -le 0 ]]; then
    die "--timeout must be a positive integer (got: '$TIMEOUT')."
fi
if [[ -n "$MODEL" && ! "$MODEL" =~ ^[A-Za-z0-9._:/-]+$ ]]; then
    die "--model contains unsafe characters: '$MODEL' (allowed: A-Z a-z 0-9 . _ : / -)"
fi

[[ -f "$WRAPPER" ]] || die "codex-wrapper.sh not found next to this script: $WRAPPER"
[[ -f "$VERIFY" ]] || die "codex-verify.sh not found next to this script: $VERIFY"
[[ -f "$SAFETY" ]] || die "codex-implement-safety.txt not found next to this script: $SAFETY"

[[ ! -L "$TASK_FILE" ]] || die "Task file must not be a symlink: $TASK_FILE"
[[ -f "$TASK_FILE" ]] || die "Task file not found: $TASK_FILE"
if ! grep -q '[^[:space:]]' "$TASK_FILE"; then
    die "Task file is empty: $TASK_FILE"
fi

[[ -d "$REPO" ]] || die "Repository directory not found: $REPO"
REPO_REAL="$(cd "$REPO" && pwd -P)" || die "Unable to resolve repository path: $REPO"
TOPLEVEL="$(git -C "$REPO_REAL" rev-parse --show-toplevel 2>/dev/null)" ||
    die "Not a git repository: $REPO_REAL"
TOPLEVEL_REAL="$(cd "$TOPLEVEL" && pwd -P)" || die "Unable to resolve repository root: $TOPLEVEL"

# Case-insensitive path comparison on Windows-hosted shells.
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
same_path() {
    case "$(uname -s 2>/dev/null)" in
        MINGW*|MSYS*|CYGWIN*) [[ "$(lower "$1")" == "$(lower "$2")" ]] ;;
        *) [[ "$1" == "$2" ]] ;;
    esac
}
path_within() {
    # path_within <path> <dir>: 0 if <path> is <dir> or below it.
    local p="$1" d="$2"
    case "$(uname -s 2>/dev/null)" in
        MINGW*|MSYS*|CYGWIN*) p="$(lower "$p")"; d="$(lower "$d")" ;;
    esac
    [[ "$p" == "$d" || "$p" == "$d/"* ]]
}

if ! same_path "$REPO_REAL" "$TOPLEVEL_REAL"; then
    die "--repo must be the repository root ($TOPLEVEL_REAL), not a subdirectory: $REPO_REAL"
fi

if ! LC_ALL=C grep -q '^[ -~]*$' <<< "$REPO_REAL"; then
    die "Repository path must be ASCII-only (Codex CLI WebSocket limitation): $REPO_REAL . Create a git worktree at an ASCII path (e.g. git worktree add -b codex-work-NAME /tmp/work-NAME) and run again from there."
fi

STATUS_OUT="$(git -C "$REPO_REAL" status --porcelain)" || die "Unable to read git status."
if [[ -n "$STATUS_OUT" ]]; then
    die "Working tree is not clean. Commit or stash your changes first."
fi

TASK_DIR="$(cd "$(dirname "$TASK_FILE")" && pwd -P)" || die "Unable to resolve task file path: $TASK_FILE"
TASK_REAL="$TASK_DIR/$(basename "$TASK_FILE")"
if path_within "$TASK_REAL" "$REPO_REAL"; then
    die "Task file must be outside the repository: $TASK_REAL"
fi

# --- Build the specification (outside the repository) ---
TMP_BASE="${TMPDIR:-/tmp}"
TMP_REAL="$(cd "$TMP_BASE" 2>/dev/null && pwd -P)" || die "Temporary directory not found: $TMP_BASE"
if path_within "$TMP_REAL" "$REPO_REAL"; then
    die "Temporary directory must be outside the repository (TMPDIR=$TMP_REAL). Point TMPDIR to a directory outside the repository."
fi
SPEC_FILE="$(mktemp "$TMP_BASE/codex_implement_spec_XXXXXX")" ||
    die "Unable to create temporary specification file under $TMP_BASE"
SAFETY_TEXT="$(cat "$SAFETY")"
{
    printf '%s\n\n---\n\n' "$SAFETY_TEXT"
    # Strip a leading UTF-8 BOM from the task file.
    sed '1s/^\xEF\xBB\xBF//' "$TASK_FILE"
} >"$SPEC_FILE" || die "Unable to write specification file: $SPEC_FILE"

# --- Snapshot ---
set +e
SNAP_OUT="$(bash "$VERIFY" snapshot --repo "$REPO_REAL")"
SNAP_CODE=$?
set -e
if [[ $SNAP_CODE -ne 0 ]]; then
    if [[ -n "$SNAP_OUT" ]]; then printf '%s\n' "$SNAP_OUT"; fi
    die "codex-verify snapshot failed (exit=$SNAP_CODE)."
fi
SNAPSHOT_PATH="$(printf '%s\n' "$SNAP_OUT" | sed -n 's/^SNAPSHOT: //p' | tail -n 1)"
SNAPSHOT_PATH="${SNAPSHOT_PATH%$'\r'}"
[[ -n "$SNAPSHOT_PATH" ]] || die "codex-verify snapshot did not report a SNAPSHOT: path."

# --- Codex ---
PROMPT="Implement the task described in the specification provided on stdin. Follow the safety constraints at the top of the specification."
WRAPPER_ARGS=(--prompt "$PROMPT" --context-file "$SPEC_FILE" --cd "$REPO_REAL" --sandbox workspace-write --timeout "$TIMEOUT")
if [[ -n "$MODEL" ]]; then WRAPPER_ARGS+=(--model "$MODEL"); fi

# --- Git execution guard: record (Codex has not started) ---
# A failure to record stops here: Codex is not started and no further git command runs.
declare -A GUARD_BEFORE=() GUARD_AFTER=()
if ! guard_collect GUARD_BEFORE; then
    printf 'Error: git guard: cannot record the Git control files: %s\n' "$GUARD_ERR" >&2
    printf '[CODEX_GIT_GUARD_FAILED] The state of the files that control Git execution could not be recorded, so Codex was not started and no further git command was run. %s\n' "$GUARD_ERR"
    cleanup
    exit 7
fi

printf '%s\n' '--- codex response ---'
set +e
bash "$WRAPPER" "${WRAPPER_ARGS[@]}"
CODEX_EXIT=$?
set -e

# --- Git execution guard: compare, before anything that could call git ---
# A failure to collect "after" is treated as a change.
if guard_collect GUARD_AFTER; then GUARD_CHANGES="$(guard_compare GUARD_BEFORE GUARD_AFTER)"
else GUARD_CHANGES="unverifiable: $GUARD_ERR"; fi
if [[ -n "$GUARD_CHANGES" ]]; then
    while IFS= read -r guard_line; do printf 'CODEX: git guard: %s\n' "$guard_line" >&2; done <<<"$GUARD_CHANGES"
    printf '[CODEX_GIT_CONFIG_CHANGED] Files that control Git execution changed during the run, so no git command was run (no verification; the working tree was left as is). Changed: %s\n' "$(printf '%s' "$GUARD_CHANGES" | tr '\n' ';' | sed 's/;/; /g; s/; $//')"
    cleanup
    if [[ $CODEX_EXIT -eq 0 ]]; then CODEX_LABEL="ok"; else CODEX_LABEL="failed(exit=$CODEX_EXIT)"; fi
    printf '%s codex=%s verify=skipped\n' "$RESULT_SENTINEL" "$CODEX_LABEL"
    exit 6
fi

# --- Verification (always, even if Codex failed) ---
CHECK_ARGS=(check --repo "$REPO_REAL" --snapshot "$SNAPSHOT_PATH")
for pattern in ${ALLOWS[@]+"${ALLOWS[@]}"}; do
    CHECK_ARGS+=(--allow "$pattern")
done

printf '%s\n' '--- verification ---'
set +e
bash "$VERIFY" "${CHECK_ARGS[@]}"
VERIFY_EXIT=$?
set -e

cleanup

if [[ $CODEX_EXIT -eq 0 ]]; then CODEX_LABEL="ok"; else CODEX_LABEL="failed(exit=$CODEX_EXIT)"; fi
case "$VERIFY_EXIT" in
    0) VERIFY_LABEL="ok" ;;
    2) VERIFY_LABEL="violation" ;;
    *) VERIFY_LABEL="error" ;;
esac
printf '%s codex=%s verify=%s\n' "$RESULT_SENTINEL" "$CODEX_LABEL" "$VERIFY_LABEL"

if [[ $VERIFY_EXIT -eq 2 ]]; then exit 2; fi
if [[ $VERIFY_EXIT -ne 0 ]]; then exit 4; fi
if [[ $CODEX_EXIT -ne 0 ]]; then exit 3; fi
exit 0
