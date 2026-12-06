#!/usr/bin/env bash
# codex-implement.sh - One-command wrapper for the /codex-implement workflow.
# Usage: bash codex-implement.sh --repo <abs path> --task-file <path>
#            [--model NAME] [--timeout SEC] [--allow PATTERN]...
#            [--session <path> [--adopt-changes]]
#        bash codex-implement.sh --repo <abs path> --session <path> --close-session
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
# Sessions (continued delegation): without --session the working tree must be
# clean and the snapshot is temporary (the behaviour described above). With
# --session <path> (a file outside the repository; the snapshot is kept next to it
# as <path>.snapshot and a lock as <path>.lock while a run is active):
#   - the first run (the session file does not exist) needs a clean tree, takes
#     the snapshot and creates the session file (round 1);
#   - a later run (the session file exists) may start on a dirty tree as long as
#     every dirty path was touched by an earlier round of the same session
#     ("owned" paths). Other dirty paths stop the run (exit 1) unless
#     --adopt-changes adds them to the owned set. No new snapshot is taken:
#     verification always compares with the snapshot of round 1;
#   - after the run, owned = previous owned + the paths that are dirty now, and
#     the round number is advanced;
#   - --close-session removes the session file and the snapshot (Codex is not run). The snapshot is deleted only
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
# (exit 7 prints [CODEX_GIT_GUARD_FAILED] and no result line.) Nothing after the Codex call may die: a failure there
# is reported through the exit codes above, and a stop that was not foreseen still prints the result line
# (verify=error) and exits 4.
# With --session, "[CODEX_SESSION] ..." lines are printed before it:
#   [CODEX_SESSION] adopted=N paths=...        --adopt-changes took over N paths
#   [CODEX_SESSION] round=N owned=M path=...   the session was updated
#   [CODEX_SESSION] update_failed path=...     the update failed or was refused: the session must not be
#                                              continued (the exit code is 5, or 2 / 4 when those apply)
#   [CODEX_SESSION] closed path=...            --close-session (no result line)

set -euo pipefail

ERROR_SENTINEL="[CODEX_IMPLEMENT_ERROR]"
RESULT_SENTINEL="[CODEX_IMPLEMENT_RESULT]"
SESSION_SENTINEL="[CODEX_SESSION]"

SPEC_FILE=""
SNAPSHOT_PATH=""
DIRTY_TMP=""
SESSION=""
SESSION_PATH=""
SNAP_SIDECAR=""
LOCK_PATH=""
LOCK_HELD=0
LOCK_TOKEN=""
FP_SNAP_BEFORE=""
FP_SESS_BEFORE=""
# What a NEW session created before Codex started; removed again if the run stops before Codex starts
# (ROLLBACK_ARMED is cleared right before the wrapper is called).
ROLLBACK_ARMED=0
SNAP_CREATED=0
SESSION_CREATED=0
LOCK_CONTENT=""
# CODEX_CALLED / RESULT_PRINTED: once Codex was called the result line must be the last stdout line on every exit
# path (on_exit prints it when a path that was not foreseen leaves without it).
CODEX_CALLED=0
RESULT_PRINTED=0
CODEX_EXIT=""
SNAP_SHA=""
DIRTY_ERR=""
TMP_ERR=""

# Always attempts to remove the temporary files and to release the session lock; a failure only produces a
# warning so it can never change the result line or the exit code. It runs no git command.
cleanup() {
    local p
    for p in "$SPEC_FILE" "$SNAPSHOT_PATH" "$DIRTY_TMP"; do
        [[ -n "$p" ]] || continue
        if ! rm -f -- "$p" 2>/dev/null; then
            printf 'Warning: failed to remove temporary file: %s\n' "$p" >&2
        fi
    done
    SPEC_FILE=""
    SNAPSHOT_PATH=""
    DIRTY_TMP=""
    if [[ "$ROLLBACK_ARMED" -eq 1 ]]; then
        ROLLBACK_ARMED=0
        if [[ "$SESSION_CREATED" -eq 1 ]]; then rm -f -- "$SESSION_PATH" 2>/dev/null || printf 'Warning: failed to remove session file: %s\n' "$SESSION_PATH" >&2; fi
        if [[ "$SNAP_CREATED" -eq 1 ]]; then rm -f -- "$SNAP_SIDECAR" 2>/dev/null || printf 'Warning: failed to remove session snapshot: %s\n' "$SNAP_SIDECAR" >&2; fi
        SESSION_CREATED=0
        SNAP_CREATED=0
    fi
    if [[ "$LOCK_HELD" -eq 1 ]]; then
        LOCK_HELD=0
        # only a lock whose whole content is exactly what this run wrote is removed; anything else is somebody else's
        local cur=""
        if [[ -f "$LOCK_PATH" && ! -L "$LOCK_PATH" ]]; then cur="$(cat -- "$LOCK_PATH" 2>/dev/null; printf x)"; fi
        if [[ -n "$LOCK_CONTENT" && "$cur" == "${LOCK_CONTENT}"$'\n'"x" ]]; then
            rm -f -- "$LOCK_PATH" 2>/dev/null || printf 'Warning: failed to remove session lock: %s\n' "$LOCK_PATH" >&2
        else
            printf 'Warning: the session lock was changed during the run and is left in place: %s\n' "$LOCK_PATH" >&2
        fi
    fi
    return 0
}
# EXIT trap: cleanup, then (only when Codex was called and no result line was printed) the result line, so that no
# path after the Codex call can end without it. verify=error and exit 4 for such an unforeseen stop (a signal keeps
# its own exit code).
on_exit() {
    local rc=$? label
    cleanup
    if [[ "$CODEX_CALLED" -eq 1 && "$RESULT_PRINTED" -eq 0 ]]; then
        RESULT_PRINTED=1
        if [[ -z "$CODEX_EXIT" ]]; then label="failed(exit=unknown)"
        elif [[ "$CODEX_EXIT" -eq 0 ]]; then label="ok"
        else label="failed(exit=$CODEX_EXIT)"; fi
        printf '%s codex=%s verify=error\n' "$RESULT_SENTINEL" "$label" || true
        if [[ $rc -ne 129 && $rc -ne 130 && $rc -ne 143 ]]; then exit 4; fi
    fi
    return 0
}
trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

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
sha256_hex() {
    # sha256_hex FILE: prints the lower-case hex sha256 of the content (read through links)
    local h
    if command -v sha256sum >/dev/null 2>&1; then h="$(sha256sum -- "$1")" || return 1
    else h="$(shasum -a 256 -- "$1")" || return 1; fi
    h="${h#\\}"; h="${h%% *}"
    [[ "$h" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s' "$h"
}
guard_sha() {
    # guard_sha FILE: prints "file <sha256> <x|->" of the content (read through links)
    local h
    h="$(sha256_hex "$1")" || return 1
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
CLOSE_SESSION=0
ADOPT_CHANGES=0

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
        --session)   require_value "$1" "$(( $# - 1 ))"; [[ -n "$2" ]] || die "--session requires a non-empty value."; SESSION="$2"; shift 2 ;;
        --close-session) CLOSE_SESSION=1; shift ;;
        --adopt-changes) ADOPT_CHANGES=1; shift ;;
        *) die "Unknown option: $1 (usage: --repo <abs path> --task-file <path> [--model NAME] [--timeout SEC] [--allow PATTERN]... [--session <path> [--adopt-changes]] | --repo <abs path> --session <path> --close-session)" ;;
    esac
done

# --- Preflight ---
[[ -n "$REPO" ]] || die "--repo is required."
if [[ "$CLOSE_SESSION" -eq 1 ]]; then
    [[ -n "$SESSION" ]] || die "--close-session requires --session."
    [[ -z "$TASK_FILE" ]] || die "--close-session cannot be combined with --task-file."
    [[ "$ADOPT_CHANGES" -eq 0 ]] || die "--adopt-changes cannot be combined with --close-session."
else
    [[ -n "$TASK_FILE" ]] || die "--task-file is required."
    if [[ "$ADOPT_CHANGES" -eq 1 && -z "$SESSION" ]]; then
        die "--adopt-changes is only valid together with --session (when continuing an existing session)."
    fi
fi
if [[ ! "$TIMEOUT" =~ ^[0-9]+$ || "$TIMEOUT" -le 0 ]]; then
    die "--timeout must be a positive integer (got: '$TIMEOUT')."
fi
if [[ -n "$MODEL" && ! "$MODEL" =~ ^[A-Za-z0-9._:/-]+$ ]]; then
    die "--model contains unsafe characters: '$MODEL' (allowed: A-Z a-z 0-9 . _ : / -)"
fi

[[ -f "$WRAPPER" ]] || die "codex-wrapper.sh not found next to this script: $WRAPPER"
[[ -f "$VERIFY" ]] || die "codex-verify.sh not found next to this script: $VERIFY"
[[ -f "$SAFETY" ]] || die "codex-implement-safety.txt not found next to this script: $SAFETY"

if [[ "$CLOSE_SESSION" -eq 0 ]]; then
    [[ ! -L "$TASK_FILE" ]] || die "Task file must not be a symlink: $TASK_FILE"
    [[ -f "$TASK_FILE" ]] || die "Task file not found: $TASK_FILE"
    if ! grep -q '[^[:space:]]' "$TASK_FILE"; then
        die "Task file is empty: $TASK_FILE"
    fi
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

# The temporary directory must be outside the repository (checked here because the session code needs it too).
TMP_BASE="${TMPDIR:-/tmp}"
# It never dies: it returns 1 with the message in TMP_ERR, so that code running after Codex was called can report
# the failure without leaving the script (preflight callers die with the message).
check_tmp_dir() {
    TMP_ERR=""
    TMP_REAL="$(cd "$TMP_BASE" 2>/dev/null && pwd -P)" || { TMP_ERR="Temporary directory not found: $TMP_BASE"; return 1; }
    if path_within "$TMP_REAL" "$REPO_REAL"; then
        TMP_ERR="Temporary directory must be outside the repository (TMPDIR=$TMP_REAL). Point TMPDIR to a directory outside the repository."
        return 1
    fi
    return 0
}

# --- Session helpers (continued delegation) ---
# Session file format (one "key=value" per line, LF; "owned" is repeated):
#   version=1
#   repo=<base64 of the repository root>
#   snapshot=<base64 of the snapshot path (always <session>.snapshot)>
#   snapshot_sha256=<sha256 (64 lower-case hex) of the snapshot, recorded in round 1 and kept by every later round>
#   round=<number of the last finished round, a positive integer>
#   owned=<base64 of a repo-relative path>   (zero or more)
b64e() { printf '%s' "$1" | base64 | tr -d '\r\n'; }
B64_DECODE_FLAG="--decode"
if ! printf '' | base64 --decode >/dev/null 2>&1; then B64_DECODE_FLAG="-D"; fi
b64d_raw() {
    # b64d_raw VALUE: prints the decoded bytes exactly (callers append a sentinel char to keep trailing newlines)
    printf '%s' "$1" | base64 "$B64_DECODE_FLAG" 2>/dev/null
}

# Display only: join with commas, a newline inside a name shown as the text "\n" so one log line cannot be split
# by a crafted file name. The arrays stay the source of truth.
display_join() {
    local out='' first=1 p esc
    for p in "$@"; do
        esc="${p//$'\n'/\\n}"
        [[ "$first" -eq 1 ]] || out+=','
        out+="$esc"
        first=0
    done
    printf '%s' "$out"
}

# dirty_paths ARRAYNAME: every path git reports as changed (staged, unstaged, untracked; both sides of a rename)
# as repo-relative paths, read from the NUL-separated status output so no name is split or unquoted wrongly.
# Returns 1 when git fails (the caller decides what that means).
dirty_paths() {
    local -n __dp_out="$1"
    local entry status path
    __dp_out=()
    DIRTY_ERR=""
    check_tmp_dir || { DIRTY_ERR="$TMP_ERR"; return 1; }
    DIRTY_TMP="$(mktemp "$TMP_REAL/codex_implement_status_XXXXXX")" || return 1
    if ! git -C "$REPO_REAL" status --porcelain=v1 --untracked-files=all --ignore-submodules=none -z >"$DIRTY_TMP" 2>/dev/null; then
        rm -f -- "$DIRTY_TMP"; DIRTY_TMP=""
        return 1
    fi
    while IFS= read -r -d '' entry; do
        [[ ${#entry} -ge 4 ]] || continue
        status="${entry:0:2}"
        path="${entry:3}"
        __dp_out+=("$path")
        if [[ "$status" == *R* || "$status" == *C* ]]; then
            IFS= read -r -d '' path || true
            [[ -z "$path" ]] || __dp_out+=("$path")
        fi
    done <"$DIRTY_TMP"
    rm -f -- "$DIRTY_TMP"; DIRTY_TMP=""
    return 0
}

# dedup_sorted SRC DST: unique, sorted (byte order) copy. SRC and DST may be the same array. The sort works on
# NUL-delimited streams so a path with a newline is never split.
dedup_sorted() {
    local -n __ds_src="$1" __ds_dst="$2"
    local -A __ds_seen=()
    local __ds_uniq=() __ds_sorted=() __ds_p
    for __ds_p in ${__ds_src[@]+"${__ds_src[@]}"}; do
        [[ -n "$__ds_p" ]] || continue
        [[ -z "${__ds_seen[$__ds_p]+x}" ]] || continue
        __ds_seen["$__ds_p"]=1
        __ds_uniq+=("$__ds_p")
    done
    if [[ ${#__ds_uniq[@]} -gt 0 ]]; then
        while IFS= read -r -d '' __ds_p; do __ds_sorted+=("$__ds_p"); done < <(printf '%s\0' "${__ds_uniq[@]}" | LC_ALL=C sort -z)
    fi
    __ds_dst=(${__ds_sorted[@]+"${__ds_sorted[@]}"})
}

read_session_field() { awk -F= -v key="$2" '$1==key{print substr($0, length($1)+2); exit}' "$1"; }
count_session_field() { awk -F= -v key="$2" '$1==key{c++} END{print c+0}' "$1"; }

validate_owned_path() {
    # non-empty, relative, no ".." segment (backslashes are legal characters in a POSIX file name)
    local p="$1"
    [[ -n "$p" ]] || die 'Session file is invalid: empty owned entry.'
    [[ "$p" != /* ]] || die "Session file is invalid: owned entry is absolute: $p"
    [[ "/$p/" != *'/../'* ]] || die "Session file is invalid: owned entry contains '..': $p"
}

# session_write DEST SNAPSHOT SNAPSHOT_SHA256 ROUND [OWNED...]: writes a temporary file next to DEST (created by mktemp, so it is
# always a file this call made; mode 600) and renames it over DEST, so a failure never leaves a half-written
# session file. DEST must be absent or a regular file (never a directory or a link): mv would move the file INTO a
# directory. After the rename DEST is read back and must hold exactly what was written. Returns 1 on any failure;
# only the temporary file this call created is ever removed.
session_write() {
    local dest="$1" snap="$2" sha="$3" round="$4" tmp enc p content got
    shift 4
    [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || return 1
    content="version=1"$'\n'
    enc="$(b64e "$REPO_REAL")"; [[ -n "$enc" ]] || return 1
    content+="repo=$enc"$'\n'
    enc="$(b64e "$snap")"; [[ -n "$enc" ]] || return 1
    content+="snapshot=$enc"$'\n'"snapshot_sha256=$sha"$'\n'"round=$round"$'\n'
    for p in "$@"; do
        [[ -n "$p" ]] || continue
        enc="$(b64e "$p")"; [[ -n "$enc" ]] || return 1
        content+="owned=$enc"$'\n'
    done
    tmp="$( umask 077; mktemp "$dest.tmp.XXXXXX" 2>/dev/null )" || return 1
    [[ -n "$tmp" && -f "$tmp" ]] || return 1
    if ! printf '%s' "$content" >"$tmp" 2>/dev/null; then rm -f -- "$tmp" 2>/dev/null; return 1; fi
    if [[ -e "$dest" || -L "$dest" ]]; then
        if [[ -L "$dest" || ! -f "$dest" ]]; then rm -f -- "$tmp" 2>/dev/null; return 1; fi
    fi
    if ! mv -f -- "$tmp" "$dest" 2>/dev/null; then rm -f -- "$tmp" 2>/dev/null; return 1; fi
    if [[ -L "$dest" || ! -f "$dest" ]]; then
        # something replaced DEST between the check and the rename: take back what this call may have moved into it
        if [[ -d "$dest" ]]; then rm -f -- "$dest/$(basename -- "$tmp")" 2>/dev/null; fi
        return 1
    fi
    got="$(cat -- "$dest" 2>/dev/null; printf x)" || return 1
    [[ "$got" == "${content}x" ]] || return 1
    return 0
}

create_exclusive() {
    # fails if the path exists (also as a link), so nothing existing is ever written through
    ( set -o noclobber; : >"$1" ) 2>/dev/null || die "Could not create session file exclusively: $1"
}

acquire_lock() {
    # exclusive create (noclobber): never races past another run's lock. The lock counts as held from the moment
    # it exists, and carries a random token so that only this run's lock is ever removed.
    LOCK_TOKEN="$$.$RANDOM$RANDOM$RANDOM.$(date +%s)"
    # the exact line written (without its newline) is kept in memory: cleanup removes the lock only when the file
    # holds exactly this
    LOCK_CONTENT="$(printf 'pid=%s time=%s token=%s' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$LOCK_TOKEN")"
    if ( set -o noclobber; : >"$LOCK_PATH" ) 2>/dev/null; then
        LOCK_HELD=1
        if ! printf '%s\n' "$LOCK_CONTENT" >"$LOCK_PATH" 2>/dev/null; then
            # cannot write the token: the empty lock this run just created is removed again
            LOCK_HELD=0
            rm -f -- "$LOCK_PATH" 2>/dev/null || true
            die "Unable to write the session lock: $LOCK_PATH"
        fi
        return 0
    fi
    local info=''
    [[ -f "$LOCK_PATH" ]] && info="$(cat -- "$LOCK_PATH" 2>/dev/null | tr -d '\r\n' || true)"
    die "Session is locked by another run (lock file: $LOCK_PATH, content: ${info:-unreadable}). If that run is no longer active, remove the lock file by hand and run again."
}

# fp_of PATH: a fingerprint (kind and content hash) kept only in memory, to notice a change made while Codex ran.
fp_of() {
    local f="$1" t
    if [[ -L "$f" ]]; then t="$(readlink -- "$f")" || return 1; printf 'link %s' "$t"; return 0; fi
    if [[ -f "$f" ]]; then guard_sha "$f"; return; fi
    if [[ -e "$f" ]]; then printf 'other'; return 0; fi
    printf 'missing'
}

# load_session_file REQUIRE_SIDECAR: strict validation of the session file (it must be exactly what this script
# writes). Sets OWNED and ROUND (the number of the round about to run). Dies on any problem.
load_session_file() {
    local require_sidecar="$1" line field cnt dec SREPO SSNAP SROUND enc got
    OWNED=()
    # strict validation: a session file that is not exactly what this script writes is refused
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -n "$line" ]] || continue
        case "$line" in
            *=*) ;;
            *) die "Session file is invalid: malformed line." ;;
        esac
        case "${line%%=*}" in
            version|repo|snapshot|snapshot_sha256|round|owned) ;;
            *) die "Session file is invalid: unknown field ${line%%=*}" ;;
        esac
    done <"$SESSION_PATH"
    for field in version repo snapshot snapshot_sha256 round; do
        cnt="$(count_session_field "$SESSION_PATH" "$field")"
        [[ "$cnt" -eq 1 ]] || die "Session file is invalid: duplicated or missing '$field' field."
    done
    [[ "$(read_session_field "$SESSION_PATH" version)" == 1 ]] || die "Session file is invalid: unsupported version."
    dec="$(b64d_raw "$(read_session_field "$SESSION_PATH" repo)" || exit 1; printf x)" || die "Session file is invalid: unreadable repo field."
    SREPO="${dec%x}"
    [[ "$SREPO" == "$REPO_REAL" ]] || die "Session belongs to a different repository: $SREPO (this run: $REPO_REAL). A session must be continued with the same script flavour (.sh or .ps1) that started it."
    dec="$(b64d_raw "$(read_session_field "$SESSION_PATH" snapshot)" || exit 1; printf x)" || die "Session file is invalid: unreadable snapshot field."
    SSNAP="${dec%x}"
    [[ "$SSNAP" == "$SNAP_SIDECAR" ]] || die "Session file is invalid: unexpected snapshot path: $SSNAP"
    SNAP_SHA="$(read_session_field "$SESSION_PATH" snapshot_sha256)"
    [[ "$SNAP_SHA" =~ ^[0-9a-f]{64}$ ]] || die "Session file is invalid: snapshot_sha256 is not a sha256 value."
    if [[ "$require_sidecar" -eq 1 ]]; then
        # the sidecar is identified by its content, not only by its name
        [[ -e "$SNAP_SIDECAR" || -L "$SNAP_SIDECAR" ]] || die "Session snapshot not found: $SNAP_SIDECAR"
        [[ -f "$SNAP_SIDECAR" && ! -L "$SNAP_SIDECAR" ]] || die "Session snapshot is not a regular file: $SNAP_SIDECAR"
        got="$(sha256_hex "$SNAP_SIDECAR")" || die "Unable to read the session snapshot: $SNAP_SIDECAR"
        [[ "$got" == "$SNAP_SHA" ]] || die "Session snapshot does not match the checksum recorded in the session file (it was replaced or modified): $SNAP_SIDECAR . The session cannot be continued; close it with --close-session after inspecting the files."
    fi
    SROUND="$(read_session_field "$SESSION_PATH" round)"
    [[ "$SROUND" =~ ^[1-9][0-9]{0,8}$ ]] || die "Session file is invalid: round is not a positive integer: $SROUND"
    ROUND=$((SROUND + 1))
    while IFS= read -r enc; do
        enc="${enc#v:}"
        [[ -n "$enc" ]] || die "Session file is invalid: empty owned entry."
        dec="$(b64d_raw "$enc" || exit 1; printf x)" || die "Session file is invalid: unreadable owned entry."
        validate_owned_path "${dec%x}"
        OWNED+=("${dec%x}")
    done < <(awk -F= '$1=="owned"{print "v:" substr($0, length($1)+2)}' "$SESSION_PATH")
}

# --- Session path, lock, --close-session ---
if [[ -n "$SESSION" ]]; then
    SESSION_DIR_IN="$(dirname -- "$SESSION")"
    [[ -d "$SESSION_DIR_IN" ]] || die "Session directory not found: $SESSION_DIR_IN"
    # the parent is resolved to its real path, so a linked parent cannot hide a session file inside the repository
    SESSION_DIR="$(cd "$SESSION_DIR_IN" && pwd -P)" || die "Unable to resolve the session directory: $SESSION_DIR_IN"
    SESSION_PATH="$SESSION_DIR/$(basename -- "$SESSION")"
    SNAP_SIDECAR="$SESSION_PATH.snapshot"
    LOCK_PATH="$SESSION_PATH.lock"
    [[ ! -d "$SESSION_PATH" ]] || die "Session path is a directory: $SESSION_PATH"
    if path_within "$SESSION_PATH" "$REPO_REAL" || path_within "$SNAP_SIDECAR" "$REPO_REAL" || path_within "$LOCK_PATH" "$REPO_REAL"; then
        die "Session file must be outside the repository: $SESSION_PATH"
    fi
    [[ ! -L "$SESSION_PATH" ]] || die "Session file must not be a link: $SESSION_PATH"
    [[ ! -L "$SNAP_SIDECAR" ]] || die "Session snapshot must not be a link: $SNAP_SIDECAR"
    acquire_lock
fi
if [[ "$CLOSE_SESSION" -eq 1 ]]; then
    [[ -f "$SESSION_PATH" ]] || die "Session file not found: $SESSION_PATH"
    # only a valid session of this repository is removed (nothing is deleted when the file is something else)
    load_session_file 0
    if [[ -e "$SNAP_SIDECAR" || -L "$SNAP_SIDECAR" ]]; then
        [[ -f "$SNAP_SIDECAR" && ! -L "$SNAP_SIDECAR" ]] || die "Session snapshot is not a regular file, nothing was removed (inspect the files and remove them by hand): $SNAP_SIDECAR"
        # only the file this session recorded is deleted: any other content is left in place and nothing is removed
        CLOSE_SHA="$(sha256_hex "$SNAP_SIDECAR")" || die "Unable to read the session snapshot, nothing was removed (inspect the files and remove them by hand): $SNAP_SIDECAR"
        [[ "$CLOSE_SHA" == "$SNAP_SHA" ]] || die "Session snapshot does not match the checksum recorded in the session file, nothing was removed (inspect the files and remove them by hand): $SNAP_SIDECAR"
        # the snapshot goes first and the session file last, so a failed close can be repeated with the same command
        rm -f -- "$SNAP_SIDECAR" || die "Unable to remove the session snapshot: $SNAP_SIDECAR"
    else
        printf 'CODEX: the session snapshot was already missing: %s\n' "$SNAP_SIDECAR" >&2
    fi
    rm -f -- "$SESSION_PATH" || die "Unable to remove the session file: $SESSION_PATH"
    printf '%s closed path=%s\n' "$SESSION_SENTINEL" "$SESSION_PATH"
    exit 0
fi

# --- Working tree state: clean (no session / new session) or only owned paths (continuation) ---
IS_CONTINUATION=0
OWNED=()
ROUND=1
if [[ -n "$SESSION" && -e "$SESSION_PATH" ]]; then
    [[ -f "$SESSION_PATH" ]] || die "Session path exists but is not a regular file: $SESSION_PATH"
    IS_CONTINUATION=1
fi

if [[ "$IS_CONTINUATION" -eq 1 ]]; then
    load_session_file 1

    dirty_paths CURRENT_DIRTY || die "${DIRTY_ERR:-Unable to read git status.}"
    declare -A OWNED_SET=()
    for p in ${OWNED[@]+"${OWNED[@]}"}; do OWNED_SET["$p"]=1; done
    OUTSIDE=()
    for p in ${CURRENT_DIRTY[@]+"${CURRENT_DIRTY[@]}"}; do
        [[ -n "${OWNED_SET[$p]+x}" ]] || OUTSIDE+=("$p")
    done
    dedup_sorted OUTSIDE OUTSIDE
    if [[ ${#OUTSIDE[@]} -gt 0 ]]; then
        if [[ "$ADOPT_CHANGES" -ne 1 ]]; then
            die "Working tree has changes outside this delegation session: $(display_join "${OUTSIDE[@]}") . Commit or stash them, or add them to the session with --adopt-changes after confirming they belong to this work."
        fi
        ADOPTED=(${OWNED[@]+"${OWNED[@]}"} "${OUTSIDE[@]}")
        dedup_sorted ADOPTED OWNED
        printf '%s adopted=%s paths=%s\n' "$SESSION_SENTINEL" "${#OUTSIDE[@]}" "$(display_join "${OUTSIDE[@]}")"
        printf 'CODEX: adopted=%s\n' "$(display_join "${OUTSIDE[@]}")" >&2
    fi
else
    if [[ "$ADOPT_CHANGES" -eq 1 ]]; then
        die "--adopt-changes is only valid when continuing an existing session (no session file at $SESSION_PATH)."
    fi
    # --untracked-files=all: a status.showUntrackedFiles=no setting must not hide untracked files here
    STATUS_OUT="$(git -C "$REPO_REAL" status --porcelain --untracked-files=all --ignore-submodules=none)" || die "Unable to read git status."
    if [[ -n "$STATUS_OUT" ]]; then
        die "Working tree is not clean. Commit or stash your changes first."
    fi
    if [[ -n "$SESSION" ]]; then
        [[ ! -e "$SNAP_SIDECAR" ]] || die "Session snapshot exists without a session file: $SNAP_SIDECAR . Remove it by hand if it is a leftover."
    fi
fi

TASK_DIR="$(cd "$(dirname "$TASK_FILE")" && pwd -P)" || die "Unable to resolve task file path: $TASK_FILE"
TASK_REAL="$TASK_DIR/$(basename "$TASK_FILE")"
if path_within "$TASK_REAL" "$REPO_REAL"; then
    die "Task file must be outside the repository: $TASK_REAL"
fi

# --- Build the specification (outside the repository) ---
check_tmp_dir || die "$TMP_ERR"
# Created under the resolved path, so cleanup removes this very file even if TMPDIR is re-pointed during the run.
SPEC_FILE="$(mktemp "$TMP_REAL/codex_implement_spec_XXXXXX")" ||
    die "Unable to create temporary specification file under $TMP_REAL"
SAFETY_TEXT="$(cat "$SAFETY")"
{
    printf '%s\n\n---\n\n' "$SAFETY_TEXT"
    # Strip a leading UTF-8 BOM from the task file.
    sed '1s/^\xEF\xBB\xBF//' "$TASK_FILE"
} >"$SPEC_FILE" || die "Unable to write specification file: $SPEC_FILE"

# --- Snapshot ---
# Continuation of a session: no new snapshot, verification compares with the snapshot of round 1.
# New session: the snapshot is written to the sidecar next to the session file and kept; a run that stops
# before Codex starts removes what it created here (ROLLBACK_ARMED).
# No session: a temporary snapshot, removed by cleanup.
if [[ "$IS_CONTINUATION" -eq 1 ]]; then
    SNAP_FILE="$SNAP_SIDECAR"
else
    SNAP_ARGS=(snapshot --repo "$REPO_REAL")
    if [[ -n "$SESSION" ]]; then
        SNAP_ARGS+=(--out "$SNAP_SIDECAR")
        SNAP_CREATED=1; ROLLBACK_ARMED=1
    fi
    set +e
    SNAP_OUT="$(bash "$VERIFY" "${SNAP_ARGS[@]}")"
    SNAP_CODE=$?
    set -e
    if [[ $SNAP_CODE -ne 0 ]]; then
        if [[ -n "$SNAP_OUT" ]]; then printf '%s\n' "$SNAP_OUT"; fi
        die "codex-verify snapshot failed (exit=$SNAP_CODE)."
    fi
    SNAP_REPORTED="$(printf '%s\n' "$SNAP_OUT" | sed -n 's/^SNAPSHOT: //p' | tail -n 1)"
    SNAP_REPORTED="${SNAP_REPORTED%$'\r'}"
    if [[ -n "$SESSION" ]]; then
        # the sidecar is kept: it is not a temporary file and must not be removed by cleanup
        [[ -f "$SNAP_SIDECAR" ]] || die "codex-verify snapshot did not create the session snapshot: $SNAP_SIDECAR"
        SNAP_FILE="$SNAP_SIDECAR"
        create_exclusive "$SESSION_PATH"
        SESSION_CREATED=1
        SNAP_SHA="$(sha256_hex "$SNAP_FILE")" || die "Unable to compute the checksum of the session snapshot: $SNAP_FILE"
        session_write "$SESSION_PATH" "$SNAP_FILE" "$SNAP_SHA" 1 || die "Unable to write the session file: $SESSION_PATH"
    else
        SNAPSHOT_PATH="$SNAP_REPORTED"
        [[ -n "$SNAPSHOT_PATH" ]] || die "codex-verify snapshot did not report a SNAPSHOT: path."
        SNAP_FILE="$SNAPSHOT_PATH"
    fi
fi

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

# Fingerprints (kept only in memory) of what the result depends on and Codex could reach: the snapshot used for the
# verification and, in a session, the session file. The location outside the repository is not a protection by
# itself (the sandbox may allow the temporary directory), so a change made during the run is detected afterwards.
FP_SNAP_BEFORE="$(fp_of "$SNAP_FILE")" || die "Unable to fingerprint the snapshot: $SNAP_FILE"
if [[ -n "$SESSION" ]]; then
    FP_SESS_BEFORE="$(fp_of "$SESSION_PATH")" || die "Unable to fingerprint the session file: $SESSION_PATH"
fi

ROLLBACK_ARMED=0   # Codex starts now: from here on the session files stay
printf '%s\n' '--- codex response ---'
CODEX_CALLED=1   # from here on nothing may leave the script without the result line (see on_exit)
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
    RESULT_PRINTED=1
    printf '%s codex=%s verify=skipped\n' "$RESULT_SENTINEL" "$CODEX_LABEL"
    exit 6
fi

# --- Did Codex touch the snapshot or the session file? (reads files only, no git command) ---
SNAP_CHANGED=0
SESS_CHANGED=0
FP_SNAP_AFTER="$(fp_of "$SNAP_FILE" 2>/dev/null)" || FP_SNAP_AFTER="unreadable"
[[ "$FP_SNAP_AFTER" == "$FP_SNAP_BEFORE" ]] || SNAP_CHANGED=1
if [[ -n "$SESSION" ]]; then
    FP_SESS_AFTER="$(fp_of "$SESSION_PATH" 2>/dev/null)" || FP_SESS_AFTER="unreadable"
    [[ "$FP_SESS_AFTER" == "$FP_SESS_BEFORE" ]] || SESS_CHANGED=1
fi

# --- Verification (always, even if Codex failed) ---
printf '%s\n' '--- verification ---'
if [[ "$SNAP_CHANGED" -eq 1 ]]; then
    # the snapshot is the reference of the check: a changed one is not trusted, so nothing is compared with it
    printf '[CODEX_VERIFY_ERROR] The snapshot changed during the run (%s), so it was not used and the working tree was not verified.\n' "$SNAP_FILE"
    printf 'Error: the snapshot changed during the run; verification was not performed.\n' >&2
    VERIFY_EXIT=4
else
    CHECK_ARGS=(check --repo "$REPO_REAL" --snapshot "$SNAP_FILE")
    for pattern in ${ALLOWS[@]+"${ALLOWS[@]}"}; do
        CHECK_ARGS+=(--allow "$pattern")
    done
    set +e
    bash "$VERIFY" "${CHECK_ARGS[@]}"
    VERIFY_EXIT=$?
    set -e
fi

# --- Session update (the guard passed, so git may run again) ---
# owned = previous owned + every path that is dirty now. A failure here is reported as exit 5 (see precedence).
SESSION_WRITE_FAILED=0
SESSION_FAIL_REASON="could not update the session file"
if [[ -n "$SESSION" ]]; then
    if [[ "$SNAP_CHANGED" -eq 1 ]]; then
        # the snapshot is the reference of every later round: a session on a changed snapshot must not go on
        SESSION_WRITE_FAILED=1; SESSION_FAIL_REASON="the snapshot changed during the run"
    elif [[ "$SESS_CHANGED" -eq 1 ]]; then
        SESSION_WRITE_FAILED=1; SESSION_FAIL_REASON="the session file changed during the run"
    elif dirty_paths FINAL_DIRTY; then
        NEW_OWNED_RAW=(${OWNED[@]+"${OWNED[@]}"} ${FINAL_DIRTY[@]+"${FINAL_DIRTY[@]}"})
        dedup_sorted NEW_OWNED_RAW NEW_OWNED
        if session_write "$SESSION_PATH" "$SNAP_FILE" "$SNAP_SHA" "$ROUND" ${NEW_OWNED[@]+"${NEW_OWNED[@]}"}; then
            printf '%s round=%s owned=%s path=%s\n' "$SESSION_SENTINEL" "$ROUND" "${#NEW_OWNED[@]}" "$SESSION_PATH"
            printf 'CODEX: owned=%s\n' "$(display_join ${NEW_OWNED[@]+"${NEW_OWNED[@]}"})" >&2
        else
            SESSION_WRITE_FAILED=1
        fi
    else
        SESSION_WRITE_FAILED=1; SESSION_FAIL_REASON="could not read the git status${DIRTY_ERR:+ ($DIRTY_ERR)}"
    fi
    if [[ $SESSION_WRITE_FAILED -eq 1 ]]; then
        printf '%s update_failed path=%s\n' "$SESSION_SENTINEL" "$SESSION_PATH"
        printf 'Error: %s (%s). The session was not updated: do not continue it. The working tree is as Codex left it; inspect it and close or recreate the session.\n' "$SESSION_FAIL_REASON" "$SESSION_PATH" >&2
    fi
fi

cleanup

if [[ $CODEX_EXIT -eq 0 ]]; then CODEX_LABEL="ok"; else CODEX_LABEL="failed(exit=$CODEX_EXIT)"; fi
case "$VERIFY_EXIT" in
    0) VERIFY_LABEL="ok" ;;
    2) VERIFY_LABEL="violation" ;;
    *) VERIFY_LABEL="error" ;;
esac
RESULT_PRINTED=1
printf '%s codex=%s verify=%s\n' "$RESULT_SENTINEL" "$CODEX_LABEL" "$VERIFY_LABEL"

# Precedence (most severe first): 6 (above) > 2 > 4 > 5 > 3 > 0
# A session update failure must not hide a violation or a failed verification from a caller that
# only looks at the exit code; the next round fails closed anyway when the session is stale.
if [[ $VERIFY_EXIT -eq 2 ]]; then exit 2; fi
if [[ $VERIFY_EXIT -ne 0 ]]; then exit 4; fi
if [[ $SESSION_WRITE_FAILED -eq 1 ]]; then exit 5; fi
if [[ $CODEX_EXIT -ne 0 ]]; then exit 3; fi
exit 0
