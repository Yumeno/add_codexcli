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
esac
printf 'fake codex done\n' >"$out_file"
[[ "${FAKE_MODE:-ok}" == "fail" ]] && exit 3
exit 0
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
    unset FAKE_MODE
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
printf 'Passed: %d / %d\n' "$passed" "$total"
[[ $passed -eq $total ]]
