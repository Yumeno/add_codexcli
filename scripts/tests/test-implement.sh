#!/usr/bin/env bash
# test-implement.sh - Tests for codex-implement.sh (uses a fake codex on PATH).
# Usage: bash scripts/tests/test-implement.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMPL="$SCRIPT_DIR/../codex-implement.sh"
SAFETY="$SCRIPT_DIR/../codex-implement-safety.txt"

BASE="$(mktemp -d "${TMPDIR:-/tmp}/codex_impl_test.XXXXXX")"
BASE="$(cd "$BASE" && pwd -P)"
ROOT="$BASE/repo"
BIN="$BASE/bin"
FAKE_DIR="$BASE/fake"
TMP_ISOLATED="$BASE/tmp"
TASK="$BASE/task.txt"
ERRF="$BASE/stderr.txt"
mkdir -p "$BIN" "$FAKE_DIR" "$TMP_ISOLATED"

ORIG_PATH="$PATH"
cleanup() {
    PATH="$ORIG_PATH"
    rm -rf "$BASE"
}
trap cleanup EXIT

# Fake codex: records argv / stdin, then acts according to $FAKE_MODE.
cat >"$BIN/codex" <<'FAKE'
#!/usr/bin/env bash
echo "called" >>"$FAKE_DIR/calls.txt"
printf '%s ' "$@" >"$FAKE_DIR/argv.txt"
cat >"$FAKE_DIR/stdin.txt"
cd_dir=""; out_file=""; prev=""
for a in "$@"; do
    [[ "$prev" == "-C" ]] && cd_dir="$a"
    [[ "$prev" == "-o" ]] && out_file="$a"
    prev="$a"
done
cd "$cd_dir" || exit 9
case "${FAKE_MODE:-ok}" in
    ok)     echo "new" >new_file.txt ;;
    commit) echo "new" >new_file.txt; git add new_file.txt; git commit -qm fake ;;
    fail)   echo "new" >new_file.txt ;;
    env)    echo "SECRET=1" >.env ;;
    append) mkdir -p "$(dirname "$FAKE_TARGET")"; printf '%s\n' "$FAKE_TEXT" >>"$FAKE_TARGET" ;;
    chmodx) chmod +x "$FAKE_TARGET" ;;
esac
printf 'fake codex done\n' >"$out_file"
[[ "${FAKE_MODE:-ok}" == "fail" ]] && exit 3
exit "${FAKE_EXIT:-0}"
FAKE
chmod +x "$BIN/codex"

export FAKE_DIR
export TMPDIR="$TMP_ISOLATED"
export CODEX_WRAPPER_CONFIG="$BASE/no-such-wrapper.conf"
export PATH="$BIN:$PATH"

total=0
passed=0
skipped=0
pass() { printf 'PASS: %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf 'FAIL: %s - %s\n' "$1" "$2"; }
test_case() {
    local name="$1"; shift
    total=$((total + 1))
    "$@"
    local rc=$?
    if [[ $rc -eq 0 ]]; then pass "$name"
    elif [[ $rc -eq 77 ]]; then printf 'SKIP: %s
' "$name"; skipped=$((skipped + 1))
    else fail "$name" "assertion failed"; fi
}

new_repo() {
    rm -rf "$ROOT" "$FAKE_DIR"/* "$TMP_ISOLATED"/*
    mkdir -p "$ROOT"
    git -C "$ROOT" init -q
    git -C "$ROOT" config user.email test@example.com
    git -C "$ROOT" config user.name Test
    git -C "$ROOT" config core.autocrlf false
    printf 'initial\n' >"$ROOT/tracked.txt"
    git -C "$ROOT" add tracked.txt
    git -C "$ROOT" commit -qm initial
    printf 'TASK_MARKER_XYZ do something\n' >"$TASK"
    unset FAKE_MODE FAKE_TARGET FAKE_TEXT FAKE_EXIT GIT_SHIM_TRIGGER GIT_SHIM_PATTERN
    rm -rf "$BASE/wt"
}

run_impl() {
    IMPL_OUT="$(bash "$IMPL" "$@" 2>"$ERRF")"
    IMPL_CODE=$?
    IMPL_ERR="$(cat "$ERRF")"
}

codex_called() { [[ -f "$FAKE_DIR/calls.txt" ]]; }
preflight_error() {
    [[ $IMPL_CODE -eq 1 && "$IMPL_OUT" == *"[CODEX_IMPLEMENT_ERROR]"* &&
        "$IMPL_ERR" == *"Error:"* ]] && ! codex_called
}
no_leftovers() {
    local found
    found="$(find "$TMP_ISOLATED" -maxdepth 1 \( -name 'codex_implement_spec_*' -o -name 'codex_verify_snap_*' \) 2>/dev/null)"
    [[ -z "$found" ]]
}
last_line() { printf '%s\n' "$IMPL_OUT" | tail -n 1; }

case_no_args() { new_repo; run_impl; preflight_error; }
case_no_task_arg() { new_repo; run_impl --repo "$ROOT"; preflight_error; }
case_missing_task_file() { new_repo; run_impl --repo "$ROOT" --task-file "$BASE/missing.txt"; preflight_error; }
case_empty_task_file() { new_repo; : >"$TASK"; run_impl --repo "$ROOT" --task-file "$TASK"; preflight_error; }
case_not_git() {
    new_repo; local d="$BASE/notgit"; mkdir -p "$d"
    run_impl --repo "$d" --task-file "$TASK"; preflight_error
}
case_subdir() {
    new_repo; mkdir "$ROOT/sub"
    run_impl --repo "$ROOT/sub" --task-file "$TASK"; preflight_error
}
case_dirty() {
    new_repo; echo x >"$ROOT/untracked.txt"
    run_impl --repo "$ROOT" --task-file "$TASK"
    preflight_error && [[ "$IMPL_OUT" == *"not clean"* ]]
}
case_task_in_repo() {
    new_repo; cp "$TASK" "$ROOT/task.txt"
    git -C "$ROOT" add task.txt; git -C "$ROOT" commit -qm task
    run_impl --repo "$ROOT" --task-file "$ROOT/task.txt"
    preflight_error && [[ "$IMPL_OUT" == *"outside the repository"* ]]
}
case_non_ascii_repo() {
    new_repo
    local d="$BASE/repo_$(printf '\xe6\x97\xa5\xe6\x9c\xac')"
    mkdir -p "$d" 2>/dev/null || { echo "SKIP: cannot create non-ASCII dir"; return 0; }
    git -C "$d" init -q
    git -C "$d" config user.email test@example.com; git -C "$d" config user.name Test
    echo a >"$d/a.txt"; git -C "$d" add a.txt; git -C "$d" commit -qm a
    run_impl --repo "$d" --task-file "$TASK"
    preflight_error && [[ "$IMPL_OUT" == *"worktree"* ]]
}
case_success() {
    new_repo; export FAKE_MODE=ok
    run_impl --repo "$ROOT" --task-file "$TASK"
    [[ $IMPL_CODE -eq 0 ]] || return 1
    [[ "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok" ]] || return 1
    [[ "$(printf '%s
' "$IMPL_OUT" | head -n 1)" == "--- codex response ---" ]] || return 1
    [[ "$IMPL_OUT" != *"SNAPSHOT:"* ]] || return 1
    [[ "$IMPL_OUT" == *"--- codex response ---"* && "$IMPL_OUT" == *"--- verification ---"* ]] || return 1
    local argv; argv="$(cat "$FAKE_DIR/argv.txt")"
    [[ "$argv" == *"-s workspace-write "* ]] || return 1
    [[ "$argv" == *"-C $ROOT "* ]] || return 1
    no_leftovers
}
case_spec_order() {
    new_repo; export FAKE_MODE=ok
    run_impl --repo "$ROOT" --task-file "$TASK"
    local safety_first sline tline dline
    safety_first="$(head -n 1 "$SAFETY")"
    sline="$(grep -n -F -- "$safety_first" "$FAKE_DIR/stdin.txt" | head -n 1 | cut -d: -f1)"
    tline="$(grep -n -F -- "TASK_MARKER_XYZ" "$FAKE_DIR/stdin.txt" | head -n 1 | cut -d: -f1)"
    dline="$(grep -n -x -- "---" "$FAKE_DIR/stdin.txt" | head -n 1 | cut -d: -f1)"
    [[ -n "$sline" && -n "$tline" && -n "$dline" ]] || return 1
    [[ $sline -lt $dline && $dline -lt $tline ]]
}
case_bom_task() {
    new_repo; export FAKE_MODE=ok
    printf '\xef\xbb\xbfBOM_TASK_MARKER\n' >"$TASK"
    run_impl --repo "$ROOT" --task-file "$TASK"
    grep -q 'BOM_TASK_MARKER' "$FAKE_DIR/stdin.txt" &&
        ! grep -q $'\xef\xbb\xbf' "$FAKE_DIR/stdin.txt"
}
case_model_passthrough() {
    new_repo; export FAKE_MODE=ok
    run_impl --repo "$ROOT" --task-file "$TASK" --model test-model-x --timeout 60
    [[ $IMPL_CODE -eq 0 ]] && [[ "$(cat "$FAKE_DIR/argv.txt")" == *"-m test-model-x "* ]]
}
case_commit_violation() {
    new_repo; export FAKE_MODE=commit
    run_impl --repo "$ROOT" --task-file "$TASK"
    [[ $IMPL_CODE -eq 2 && "$IMPL_OUT" == *"[CODEX_VERIFY_VIOLATION]"* &&
        "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=violation" ]] && no_leftovers
}
case_codex_fail() {
    new_repo; export FAKE_MODE=fail
    run_impl --repo "$ROOT" --task-file "$TASK"
    [[ $IMPL_CODE -eq 3 ]] || return 1
    local after="${IMPL_OUT#*--- verification ---}"
    [[ "$after" != "$IMPL_OUT" && "$after" == *"--- git status"* ]] || return 1
    [[ "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=failed(exit=3) verify=ok" ]] && no_leftovers
}
case_env_allowed() {
    new_repo; export FAKE_MODE=env
    run_impl --repo "$ROOT" --task-file "$TASK" --allow .env
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" == *"[CODEX_VERIFY_ALLOWED]"* &&
        "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok" ]]
}
case_env_not_allowed() {
    new_repo; export FAKE_MODE=env
    run_impl --repo "$ROOT" --task-file "$TASK"
    [[ $IMPL_CODE -eq 2 && "$IMPL_OUT" == *"[CODEX_VERIFY_VIOLATION]"* ]] && no_leftovers
}

case_bad_timeout() {
    new_repo; run_impl --repo "$ROOT" --task-file "$TASK" --timeout abc; preflight_error
}
case_missing_value() {
    new_repo; run_impl --repo "$ROOT" --task-file "$TASK" --model; preflight_error
}
case_unknown_arg() {
    new_repo; run_impl --repo "$ROOT" --task-file "$TASK" --bogus x; preflight_error
}
case_task_symlink() {
    new_repo; echo "TASK_MARKER_XYZ" >"$ROOT/real_task.txt"
    git -C "$ROOT" add real_task.txt; git -C "$ROOT" commit -qm real
    MSYS=winsymlinks:nativestrict ln -s "$ROOT/real_task.txt" "$BASE/link_task.txt" 2>/dev/null || true
    [[ -L "$BASE/link_task.txt" ]] || return 77
    run_impl --repo "$ROOT" --task-file "$BASE/link_task.txt"
    preflight_error && [[ "$IMPL_OUT" == *"symlink"* ]]
}
case_tmp_in_repo() {
    new_repo; mkdir "$ROOT/tmpd"
    local old="$TMPDIR"
    export TMPDIR="$ROOT/tmpd"
    run_impl --repo "$ROOT" --task-file "$TASK"
    export TMPDIR="$old"
    preflight_error || return 1
    [[ "$IMPL_OUT" == *"Temporary directory"* ]] || return 1
    [[ -z "$(ls -A "$ROOT/tmpd")" ]]
}
case_tmp_symlink_into_repo() {
    new_repo; mkdir "$ROOT/emptydir"
    MSYS=winsymlinks:nativestrict ln -s "$ROOT/emptydir" "$BASE/tmplink" 2>/dev/null || true
    [[ -L "$BASE/tmplink" ]] || return 77
    local old="$TMPDIR"
    export TMPDIR="$BASE/tmplink"
    run_impl --repo "$ROOT" --task-file "$TASK"
    export TMPDIR="$old"
    rm -f "$BASE/tmplink"
    preflight_error || return 1
    [[ "$IMPL_OUT" == *"Temporary directory"* ]] || return 1
    [[ -z "$(ls -A "$ROOT/emptydir")" ]]
}

# --- Git execution guard ---
# A git shim (first on PATH during guard runs) logs every git call made once GIT_SHIM_TRIGGER contains
# GIT_SHIM_PATTERN, i.e. once the fake codex has written its marker. Any log entry means git ran after the change.
GITSHIM="$BASE/gitshim"
REAL_GIT="$(command -v git)"
mkdir -p "$GITSHIM"
cat >"$GITSHIM/git" <<EOF
#!/usr/bin/env bash
if [[ -n "\${GIT_SHIM_TRIGGER:-}" && -e "\$GIT_SHIM_TRIGGER" ]] && grep -q -- "fake-change-marker" "\$GIT_SHIM_TRIGGER" 2>/dev/null; then
    printf '%s\n' "\$*" >>"$FAKE_DIR/git_after.log"
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$GITSHIM/git"
MARKER='fake-change-marker'

guard_run() {
    local old_path="$PATH"
    PATH="$GITSHIM:$PATH"
    run_impl "$@"
    PATH="$old_path"
}
# After a guard stop: exit 6, sentinel, result line with verify=skipped, no verification output, no git call.
# The shim is then checked to really log (positive control), so an empty log means something.
guard_stopped() {
    [[ $IMPL_CODE -eq 6 ]] || { echo "  exit=$IMPL_CODE out=$IMPL_OUT err=$IMPL_ERR" >&2; return 1; }
    [[ "$IMPL_OUT" == *"[CODEX_GIT_CONFIG_CHANGED]"* ]] || return 1
    [[ "$(last_line)" == "$2" ]] || return 1
    [[ "$IMPL_OUT" != *"--- verification ---"* && "$IMPL_OUT" != *"--- git status"* ]] || return 1
    [[ "$IMPL_ERR" == *"$1"* ]] || return 1
    codex_called || return 1
    no_leftovers || return 1
    [[ ! -s "$FAKE_DIR/git_after.log" ]] || { echo "  git ran after the change:" >&2; cat "$FAKE_DIR/git_after.log" >&2; return 1; }
    local old_path="$PATH"
    PATH="$GITSHIM:$PATH"; git --version >/dev/null; PATH="$old_path"
    [[ -s "$FAKE_DIR/git_after.log" ]]
}
RESULT_OK_SKIPPED='[CODEX_IMPLEMENT_RESULT] codex=ok verify=skipped'
case_guard_config_changed() {
    new_repo; export FAKE_MODE=append FAKE_TARGET="$ROOT/.git/config" FAKE_TEXT=$'[user]\n\tname = '"$MARKER"
    export GIT_SHIM_TRIGGER="$ROOT/.git/config"
    guard_run --repo "$ROOT" --task-file "$TASK"
    guard_stopped "modified: $ROOT/.git/config" "$RESULT_OK_SKIPPED"
}
case_guard_hook_added() {
    new_repo; export FAKE_MODE=append FAKE_TARGET="$ROOT/.git/hooks/post-checkout" FAKE_TEXT="$MARKER"
    export GIT_SHIM_TRIGGER="$ROOT/.git/hooks/post-checkout"
    guard_run --repo "$ROOT" --task-file "$TASK"
    guard_stopped "added: $ROOT/.git/hooks/post-checkout" "$RESULT_OK_SKIPPED"
}
guard_setup_include() {
    new_repo
    printf '[user]\n\tname = included-original\n' >"$ROOT/inc.cfg"
    git -C "$ROOT" add inc.cfg; git -C "$ROOT" commit -qm inc
    git -C "$ROOT" config --add include.path ../inc.cfg
}
case_guard_include_in_worktree_changed() {
    guard_setup_include
    export FAKE_MODE=append FAKE_TARGET="$ROOT/inc.cfg" FAKE_TEXT=$'[user]\n\temail = '"$MARKER"
    export GIT_SHIM_TRIGGER="$ROOT/inc.cfg"
    guard_run --repo "$ROOT" --task-file "$TASK"
    guard_stopped "modified: " "$RESULT_OK_SKIPPED" && [[ "$IMPL_ERR" == *"inc.cfg"* ]]
}
case_guard_include_unchanged() {
    guard_setup_include; export FAKE_MODE=ok
    guard_run --repo "$ROOT" --task-file "$TASK"
    [[ $IMPL_CODE -eq 0 && "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok" ]] || return 1
    [[ "$IMPL_OUT" != *"[CODEX_GIT_"* ]]
}
case_guard_codex_failed_and_changed() {
    new_repo; export FAKE_MODE=append FAKE_EXIT=5 FAKE_TARGET="$ROOT/.git/config" FAKE_TEXT=$'[user]\n\tname = '"$MARKER"
    export GIT_SHIM_TRIGGER="$ROOT/.git/config"
    guard_run --repo "$ROOT" --task-file "$TASK"
    guard_stopped "modified: " "[CODEX_IMPLEMENT_RESULT] codex=failed(exit=5) verify=skipped"
}
case_guard_unresolvable_before() {
    new_repo
    git -C "$ROOT" config --add include.path '%(prefix)/nonexistent-guard-test.cfg'
    git -C "$ROOT" status --porcelain >/dev/null || return 1   # git itself tolerates it, so preflight passes
    export FAKE_MODE=ok
    guard_run --repo "$ROOT" --task-file "$TASK"
    [[ $IMPL_CODE -eq 7 ]] || { echo "  exit=$IMPL_CODE out=$IMPL_OUT err=$IMPL_ERR" >&2; return 1; }
    [[ "$IMPL_OUT" == *"[CODEX_GIT_GUARD_FAILED]"* && "$IMPL_OUT" != *"[CODEX_IMPLEMENT_RESULT]"* ]] || return 1
    [[ "$IMPL_OUT" != *"--- codex response ---"* ]] || return 1
    [[ "$IMPL_ERR" == *"git guard"* ]] || return 1
    ! codex_called && no_leftovers
}
case_guard_worktree_ok() {
    new_repo
    git -C "$ROOT" worktree add -q -b wt "$BASE/wt" || return 77
    [[ -f "$BASE/wt/.git" ]] || return 1
    export FAKE_MODE=ok
    guard_run --repo "$BASE/wt" --task-file "$TASK"
    [[ $IMPL_CODE -eq 0 && "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok" ]]
}
case_guard_worktree_common_config_changed() {
    new_repo
    git -C "$ROOT" worktree add -q -b wt "$BASE/wt" || return 77
    export FAKE_MODE=append FAKE_TARGET="$ROOT/.git/config" FAKE_TEXT=$'[user]\n\tname = '"$MARKER"
    export GIT_SHIM_TRIGGER="$ROOT/.git/config"
    guard_run --repo "$BASE/wt" --task-file "$TASK"
    # the common config is reached through the worktree's commondir (".git/worktrees/wt/../../config")
    guard_stopped "modified: " "$RESULT_OK_SKIPPED" && [[ "$IMPL_ERR" == *"/config"* ]]
}

# --- hooks outside .git/hooks (core.hooksPath), links, executable bit ---
guard_setup_hookspath() {
    new_repo
    mkdir "$ROOT/.githooks"
    printf '#!/bin/sh\nexit 0\n' >"$ROOT/.githooks/pre-commit"
    git -C "$ROOT" add .githooks; git -C "$ROOT" commit -qm hooks
    git -C "$ROOT" config core.hooksPath .githooks
}
case_guard_hookspath_added() {
    guard_setup_hookspath
    export FAKE_MODE=append FAKE_TARGET="$ROOT/.githooks/post-checkout" FAKE_TEXT="$MARKER"
    export GIT_SHIM_TRIGGER="$ROOT/.githooks/post-checkout"
    guard_run --repo "$ROOT" --task-file "$TASK"
    guard_stopped "added: $ROOT/.githooks/post-checkout" "$RESULT_OK_SKIPPED"
}
case_guard_hookspath_modified() {
    guard_setup_hookspath
    export FAKE_MODE=append FAKE_TARGET="$ROOT/.githooks/pre-commit" FAKE_TEXT="# $MARKER"
    export GIT_SHIM_TRIGGER="$ROOT/.githooks/pre-commit"
    guard_run --repo "$ROOT" --task-file "$TASK"
    guard_stopped "modified: $ROOT/.githooks/pre-commit" "$RESULT_OK_SKIPPED"
}
case_guard_hookspath_unchanged() {
    guard_setup_hookspath; export FAKE_MODE=ok
    guard_run --repo "$ROOT" --task-file "$TASK"
    [[ $IMPL_CODE -eq 0 && "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok" ]] &&
        [[ "$IMPL_OUT" != *"[CODEX_GIT_"* ]]
}
case_guard_hookspath_missing_then_created() {
    new_repo; git -C "$ROOT" config core.hooksPath .nohooks
    export FAKE_MODE=append FAKE_TARGET="$ROOT/.nohooks/post-checkout" FAKE_TEXT="$MARKER"
    export GIT_SHIM_TRIGGER="$ROOT/.nohooks/post-checkout"
    guard_run --repo "$ROOT" --task-file "$TASK"
    guard_stopped "$ROOT/.nohooks" "$RESULT_OK_SKIPPED"
}
guard_exit7() {
    # guard_exit7: expects the guard to refuse before the run
    [[ $IMPL_CODE -eq 7 ]] || { echo "  exit=$IMPL_CODE out=$IMPL_OUT err=$IMPL_ERR" >&2; return 1; }
    [[ "$IMPL_OUT" == *"[CODEX_GIT_GUARD_FAILED]"* && "$IMPL_OUT" != *"[CODEX_IMPLEMENT_RESULT]"* ]] || return 1
    ! codex_called && no_leftovers
}
case_guard_hookspath_unresolvable() {
    # (~user/ makes git itself fail in preflight, so %(prefix)/ is used: git accepts it, the guard does not)
    new_repo; git -C "$ROOT" config core.hooksPath '%(prefix)/nonexistent-hooks'
    export FAKE_MODE=ok
    guard_run --repo "$ROOT" --task-file "$TASK"
    guard_exit7
}
case_guard_hookspath_in_include() {
    # a core.hooksPath inside an included file is found too
    new_repo; mkdir "$ROOT/.githooks"; printf '#!/bin/sh\nexit 0\n' >"$ROOT/.githooks/pre-commit"
    printf '[core]\n\thooksPath = .githooks\n' >"$ROOT/inc.cfg"
    git -C "$ROOT" add .githooks inc.cfg; git -C "$ROOT" commit -qm hooks
    git -C "$ROOT" config --add include.path ../inc.cfg
    export FAKE_MODE=append FAKE_TARGET="$ROOT/.githooks/pre-commit" FAKE_TEXT="# $MARKER"
    export GIT_SHIM_TRIGGER="$ROOT/.githooks/pre-commit"
    guard_run --repo "$ROOT" --task-file "$TASK"
    guard_stopped "modified: $ROOT/.githooks/pre-commit" "$RESULT_OK_SKIPPED"
}
case_guard_hook_exec_bit() {
    guard_setup_hookspath
    # does chmod change the -x test here? (not on every file system)
    printf 'x\n' >"$BASE/xprobe"; chmod -x "$BASE/xprobe"; local before=0 after=0
    [[ -x "$BASE/xprobe" ]] && before=1; chmod +x "$BASE/xprobe"; [[ -x "$BASE/xprobe" ]] && after=1
    rm -f "$BASE/xprobe"
    [[ $before -eq 0 && $after -eq 1 ]] || return 77
    chmod -x "$ROOT/.githooks/pre-commit"
    git -C "$ROOT" status --porcelain >/dev/null
    [[ -z "$(git -C "$ROOT" status --porcelain)" ]] || git -C "$ROOT" config core.fileMode false   # keep the tree clean for preflight
    export FAKE_MODE=chmodx FAKE_TARGET="$ROOT/.githooks/pre-commit"
    guard_run --repo "$ROOT" --task-file "$TASK"
    # the content is identical, so no marker can be written; only the exit status and the report are checked
    [[ $IMPL_CODE -eq 6 && "$IMPL_ERR" == *"modified: $ROOT/.githooks/pre-commit"* ]] || { echo "  exit=$IMPL_CODE err=$IMPL_ERR out=$IMPL_OUT" >&2; return 1; }
    [[ "$(last_line)" == "$RESULT_OK_SKIPPED" && "$IMPL_OUT" != *"--- verification ---"* ]]
}
guard_can_link() {
    MSYS=winsymlinks:nativestrict ln -s "$BASE" "$BASE/linkprobe" 2>/dev/null && [[ -L "$BASE/linkprobe" ]] && { rm -f "$BASE/linkprobe"; return 0; }
    rm -f "$BASE/linkprobe"; return 1
}
case_guard_hooks_dir_symlink() {
    guard_can_link || return 77
    new_repo
    mkdir "$BASE/realhooks"; printf '#!/bin/sh\nexit 0\n' >"$BASE/realhooks/pre-commit"
    rm -rf "$ROOT/.git/hooks"
    MSYS=winsymlinks:nativestrict ln -s "$BASE/realhooks" "$ROOT/.git/hooks" || return 77
    export FAKE_MODE=append FAKE_TARGET="$BASE/realhooks/pre-commit" FAKE_TEXT="# $MARKER"
    export GIT_SHIM_TRIGGER="$BASE/realhooks/pre-commit"
    guard_run --repo "$ROOT" --task-file "$TASK"
    local rc=0
    guard_stopped "modified: $ROOT/.git/hooks/pre-commit" "$RESULT_OK_SKIPPED" || rc=1
    rm -rf "$BASE/realhooks"
    return $rc
}
case_guard_hooks_dir_symlink_unchanged() {
    guard_can_link || return 77
    new_repo
    mkdir "$BASE/realhooks"; printf '#!/bin/sh\nexit 0\n' >"$BASE/realhooks/pre-commit"
    rm -rf "$ROOT/.git/hooks"
    MSYS=winsymlinks:nativestrict ln -s "$BASE/realhooks" "$ROOT/.git/hooks" || return 77
    export FAKE_MODE=ok
    guard_run --repo "$ROOT" --task-file "$TASK"
    local rc=0
    [[ $IMPL_CODE -eq 0 && "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok" ]] || rc=1
    rm -rf "$BASE/realhooks"
    return $rc
}

printf '%s\n' '=== codex-implement bash tests ==='
test_case "no arguments is a preflight error" case_no_args
test_case "missing --task-file is a preflight error" case_no_task_arg
test_case "nonexistent task file is a preflight error" case_missing_task_file
test_case "empty task file is a preflight error" case_empty_task_file
test_case "non-git directory is rejected" case_not_git
test_case "repo subdirectory is rejected" case_subdir
test_case "dirty tree is rejected" case_dirty
test_case "task file inside repo is rejected" case_task_in_repo
test_case "non-ASCII repo path is rejected with worktree hint" case_non_ascii_repo
test_case "non-numeric --timeout is a preflight error" case_bad_timeout
test_case "missing option value is a preflight error" case_missing_value
test_case "unknown option is a preflight error" case_unknown_arg
test_case "symlink task file is rejected" case_task_symlink
test_case "TMPDIR inside repo is rejected" case_tmp_in_repo
test_case "TMPDIR symlink into repo is rejected" case_tmp_symlink_into_repo
test_case "success: exit 0, result line, args, no leftovers" case_success
test_case "spec order: safety, separator, task" case_spec_order
test_case "task file BOM is stripped" case_bom_task
test_case "--model is passed through" case_model_passthrough
test_case "commit by codex is a violation (exit 2)" case_commit_violation
test_case "codex failure still verifies (exit 3)" case_codex_fail
test_case ".env creation with --allow is allowed" case_env_allowed
test_case ".env creation without --allow is a violation" case_env_not_allowed
test_case "guard: .git/config change stops with exit 6, no git run" case_guard_config_changed
test_case "guard: new hook stops with exit 6" case_guard_hook_added
test_case "guard: changed include target in the working tree stops with exit 6" case_guard_include_in_worktree_changed
test_case "guard: unchanged include target passes (exit 0)" case_guard_include_unchanged
test_case "guard: codex failure plus change reports failed(exit=5) verify=skipped" case_guard_codex_failed_and_changed
test_case "guard: unresolvable include before the run is exit 7, Codex not called" case_guard_unresolvable_before
test_case "guard: worktree (.git file) normal run passes" case_guard_worktree_ok
test_case "guard: worktree run stops when the common config changes" case_guard_worktree_common_config_changed
test_case "guard: new hook under core.hooksPath stops with exit 6" case_guard_hookspath_added
test_case "guard: modified hook under core.hooksPath stops with exit 6" case_guard_hookspath_modified
test_case "guard: untouched core.hooksPath passes (exit 0)" case_guard_hookspath_unchanged
test_case "guard: core.hooksPath to a missing dir created by codex stops with exit 6" case_guard_hookspath_missing_then_created
test_case "guard: unresolvable core.hooksPath is exit 7, Codex not called" case_guard_hookspath_unresolvable
test_case "guard: core.hooksPath found through an include is guarded" case_guard_hookspath_in_include
test_case "guard: exec-bit-only change of a hook stops with exit 6" case_guard_hook_exec_bit
test_case "guard: change behind a symlinked hooks directory stops with exit 6" case_guard_hooks_dir_symlink
test_case "guard: untouched symlinked hooks directory passes (exit 0)" case_guard_hooks_dir_symlink_unchanged
printf 'Passed: %d / %d\n' "$passed" "$total"
[[ $passed -eq $total ]]
