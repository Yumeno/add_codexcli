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
SESSDIR="$BASE/sess"
SESS="$SESSDIR/s.session"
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
    snapclobber) for f in "$TMPDIR"/codex_verify_snap_*; do [[ -f "$f" ]] && printf 'junk\n' >>"$f"; done ;;
    dirrep) rm -rf "$FAKE_FILE"; mkdir -p "$FAKE_FILE" ;;
    relink) MSYS=winsymlinks:nativestrict ln -sfn "$FAKE_TARGET" "$FAKE_FILE" ;;
    file)   mkdir -p "$(dirname "$FAKE_FILE")"; printf 'x
' >"$FAKE_FILE" ;;
esac
[[ -n "${FAKE_RMDIR:-}" ]] && rm -rf "$FAKE_RMDIR"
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
    unset FAKE_MODE FAKE_TARGET FAKE_TEXT FAKE_EXIT GIT_SHIM_TRIGGER GIT_SHIM_PATTERN FAKE_FILE FAKE_RMDIR GIT_FAIL_HEAD
    rm -rf "$BASE/wt" "$SESSDIR"
    mkdir -p "$SESSDIR"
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
    found="$(find "$TMP_ISOLATED" -maxdepth 1 \( -name 'codex_implement_spec_*' -o -name 'codex_implement_status_*' -o -name 'codex_verify_snap_*' \) 2>/dev/null)"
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

# --- Sessions (continued delegation) ---
SESS_RESULT_OK='[CODEX_IMPLEMENT_RESULT] codex=ok verify=ok'
sess_run() { run_impl --repo "$ROOT" --task-file "$TASK" --session "$SESS" "$@"; }
reset_calls() { rm -f "$FAKE_DIR/calls.txt"; }
sess_no_lock() { [[ ! -e "$SESS.lock" ]]; }
# the session directory holds only the session file, the snapshot sidecar and (while locked) the lock: no temp files
sess_dir_clean() {
    local f
    for f in "$SESSDIR"/*; do
        [[ -e "$f" ]] || continue
        case "$f" in "$SESS"|"$SESS.snapshot"|"$SESS.lock") ;; *) echo "  stray file: $f" >&2; return 1 ;; esac
    done
    return 0
}
# the [CODEX_SESSION] line must come before the result line, and the result line must stay last
session_before_result() {
    local s r
    s="$(printf '%s\n' "$IMPL_OUT" | grep -n -F '[CODEX_SESSION] round=' | head -n 1 | cut -d: -f1)"
    r="$(printf '%s\n' "$IMPL_OUT" | grep -n -F '[CODEX_IMPLEMENT_RESULT]' | tail -n 1 | cut -d: -f1)"
    [[ -n "$s" && -n "$r" && $s -lt $r ]]
}
sess_fail() { echo "  exit=$IMPL_CODE out=$IMPL_OUT err=$IMPL_ERR" >&2; return 1; }

case_sess_new() {
    new_repo; export FAKE_MODE=ok
    sess_run
    [[ $IMPL_CODE -eq 0 ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" == *"[CODEX_SESSION] round=1 owned=1 path=$SESS"* ]] || { sess_fail; return 1; }
    [[ "$(last_line)" == "$SESS_RESULT_OK" ]] && session_before_result || return 1
    [[ -f "$SESS" && -f "$SESS.snapshot" ]] && sess_no_lock && sess_dir_clean || return 1
    [[ "$IMPL_ERR" == *"CODEX: owned=new_file.txt"* ]] || return 1
    grep -q '^round=1$' "$SESS" && grep -q '^version=1$' "$SESS" && no_leftovers
}
case_sess_continue_owned() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    reset_calls
    export FAKE_MODE=file FAKE_FILE=second.txt
    sess_run
    [[ $IMPL_CODE -eq 0 ]] || { sess_fail; return 1; }
    codex_called || return 1
    [[ "$IMPL_OUT" == *"[CODEX_SESSION] round=2 owned=2 path=$SESS"* ]] || { sess_fail; return 1; }
    [[ "$(last_line)" == "$SESS_RESULT_OK" ]] && session_before_result || return 1
    [[ "$IMPL_OUT" != *"adopted="* ]] || return 1
    sess_no_lock && sess_dir_clean && no_leftovers
}
case_sess_outside_change() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    reset_calls; printf 'mine\n' >"$ROOT/outside.txt"
    sess_run
    preflight_error && [[ "$IMPL_OUT" == *"outside this delegation session"* && "$IMPL_OUT" == *"outside.txt"* ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" != *"new_file.txt"* ]] || return 1
    sess_no_lock && sess_dir_clean
}
case_sess_adopt() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    reset_calls; printf 'mine\n' >"$ROOT/outside.txt"
    sess_run --adopt-changes
    [[ $IMPL_CODE -eq 0 ]] || { sess_fail; return 1; }
    codex_called || return 1
    [[ "$IMPL_OUT" == *"[CODEX_SESSION] adopted=1 paths=outside.txt"* ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" == *"[CODEX_SESSION] round=2 owned=2 path=$SESS"* ]] || { sess_fail; return 1; }
    [[ "$(last_line)" == "$SESS_RESULT_OK" ]] && sess_no_lock
}
case_sess_commit_in_round2() {
    # verification still compares with the snapshot of round 1: a commit made in round 2 is a violation
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    export FAKE_MODE=commit
    sess_run
    [[ $IMPL_CODE -eq 2 && "$IMPL_OUT" == *"HEAD changed"* && "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=violation" ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" == *"[CODEX_SESSION] round=2"* ]] && sess_no_lock
}
case_sess_protected_in_round2() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    export FAKE_MODE=env
    sess_run
    [[ $IMPL_CODE -eq 2 && "$IMPL_OUT" == *"protected file added: .env"* ]] || { sess_fail; return 1; }
    # --allow works in a continuation round ...
    sess_run --allow .env
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" == *"[CODEX_VERIFY_ALLOWED]"* ]] || { sess_fail; return 1; }
    # ... and, because every round is compared with the snapshot of round 1, the same --allow is needed again
    export FAKE_MODE=ok
    sess_run
    [[ $IMPL_CODE -eq 2 && "$IMPL_OUT" == *"protected file added: .env"* ]] || { sess_fail; return 1; }
    sess_run --allow .env
    [[ $IMPL_CODE -eq 0 ]]
}
case_sess_close() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    reset_calls
    run_impl --repo "$ROOT" --session "$SESS" --close-session
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" == "[CODEX_SESSION] closed path=$SESS" ]] || { sess_fail; return 1; }
    [[ ! -e "$SESS" && ! -e "$SESS.snapshot" ]] && sess_no_lock && ! codex_called
}
case_sess_close_missing() {
    new_repo
    run_impl --repo "$ROOT" --session "$SESS" --close-session
    preflight_error && [[ "$IMPL_OUT" == *"not found"* ]] && sess_no_lock
}
case_sess_close_with_task() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    reset_calls
    run_impl --repo "$ROOT" --task-file "$TASK" --session "$SESS" --close-session
    preflight_error && [[ "$IMPL_OUT" == *"cannot be combined with --task-file"* ]] && [[ -f "$SESS" && -f "$SESS.snapshot" ]]
}
case_sess_close_without_session() {
    new_repo
    run_impl --repo "$ROOT" --close-session
    preflight_error && [[ "$IMPL_OUT" == *"--close-session requires --session"* ]]
}
case_sess_adopt_without_session() {
    new_repo
    run_impl --repo "$ROOT" --task-file "$TASK" --adopt-changes
    preflight_error && [[ "$IMPL_OUT" == *"--adopt-changes"* ]]
}
case_sess_adopt_new_session() {
    new_repo
    sess_run --adopt-changes
    preflight_error && [[ "$IMPL_OUT" == *"--adopt-changes"* ]] && [[ ! -e "$SESS" && ! -e "$SESS.snapshot" ]] && sess_no_lock
}
case_sess_adopt_with_close() {
    new_repo
    run_impl --repo "$ROOT" --session "$SESS" --close-session --adopt-changes
    preflight_error && [[ "$IMPL_OUT" == *"--adopt-changes"* ]]
}
case_sess_new_needs_clean() {
    new_repo; echo x >"$ROOT/untracked.txt"
    sess_run
    preflight_error && [[ "$IMPL_OUT" == *"not clean"* ]] && [[ ! -e "$SESS" && ! -e "$SESS.snapshot" ]] && sess_no_lock
}
case_sess_empty_value() {
    new_repo
    run_impl --repo "$ROOT" --task-file "$TASK" --session ""
    preflight_error
}
case_sess_in_repo() {
    new_repo
    run_impl --repo "$ROOT" --task-file "$TASK" --session "$ROOT/s.session"
    preflight_error && [[ "$IMPL_OUT" == *"outside the repository"* ]] || return 1
    [[ -z "$(git -C "$ROOT" status --porcelain)" ]]
}
case_sess_in_repo_subdir_relative() {
    new_repo; mkdir "$ROOT/sub"
    ( cd "$ROOT/sub" && bash "$IMPL" --repo "$ROOT" --task-file "$TASK" --session "./s.session" >"$BASE/o.txt" 2>"$ERRF" )
    IMPL_CODE=$?; IMPL_OUT="$(cat "$BASE/o.txt")"; IMPL_ERR="$(cat "$ERRF")"
    preflight_error && [[ "$IMPL_OUT" == *"outside the repository"* ]] && [[ -z "$(git -C "$ROOT" status --porcelain)" ]]
}
case_sess_link_file() {
    new_repo
    printf 'x\n' >"$BASE/real.session"
    MSYS=winsymlinks:nativestrict ln -s "$BASE/real.session" "$SESS" 2>/dev/null || true
    [[ -L "$SESS" ]] || return 77
    sess_run
    preflight_error && [[ "$IMPL_OUT" == *"link"* ]] && sess_no_lock
}
case_sess_link_snapshot() {
    new_repo
    printf 'x\n' >"$BASE/real.snap"
    MSYS=winsymlinks:nativestrict ln -s "$BASE/real.snap" "$SESS.snapshot" 2>/dev/null || true
    [[ -L "$SESS.snapshot" ]] || return 77
    sess_run
    preflight_error && [[ "$IMPL_OUT" == *"link"* ]] && [[ ! -e "$SESS" ]] && sess_no_lock
}
case_sess_snapshot_leftover_kept() {
    new_repo; printf 'leftover\n' >"$SESS.snapshot"
    sess_run
    preflight_error && [[ "$IMPL_OUT" == *"without a session file"* ]] || return 1
    [[ "$(cat "$SESS.snapshot")" == "leftover" && ! -e "$SESS" ]] && sess_no_lock
}
case_sess_lock_held() {
    new_repo; export FAKE_MODE=ok
    printf 'pid=999 time=2000-01-01T00:00:00Z\n' >"$SESS.lock"
    sess_run
    preflight_error && [[ "$IMPL_OUT" == *"locked"* && "$IMPL_OUT" == *"$SESS.lock"* && "$IMPL_OUT" == *"pid=999"* ]] || { sess_fail; return 1; }
    # a lock that is not ours is left alone, and nothing was created
    [[ -f "$SESS.lock" && ! -e "$SESS" && ! -e "$SESS.snapshot" ]] || return 1
    run_impl --repo "$ROOT" --session "$SESS" --close-session
    preflight_error && [[ "$IMPL_OUT" == *"locked"* ]] && [[ -f "$SESS.lock" ]]
}
case_sess_lock_released() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] && sess_no_lock || return 1
    export FAKE_MODE=commit; sess_run
    [[ $IMPL_CODE -eq 2 ]] && sess_no_lock && sess_dir_clean
}
case_sess_lock_released_codex_failed() {
    # exit 3 (Codex failed, no violation): a new session whose first round fails
    new_repo; export FAKE_MODE=fail
    sess_run
    [[ $IMPL_CODE -eq 3 && "$IMPL_OUT" == *"[CODEX_SESSION] round=1"* ]] || { sess_fail; return 1; }
    sess_no_lock && [[ -f "$SESS" && -f "$SESS.snapshot" ]]
}
sess_corrupt() {
    # sess_corrupt DESCRIPTION EXPECTED_TEXT MUTATION...: round 1, then the session file is changed by the mutation
    # (a shell function name) and the next run must be a preflight error that names EXPECTED_TEXT
    local desc="$1" expect="$2" mut="$3"
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || { echo "  setup failed ($desc)" >&2; return 1; }
    "$mut"
    reset_calls
    sess_run
    preflight_error && [[ "$IMPL_OUT" == *"$expect"* ]] || { echo "  ($desc) expected '$expect'"; sess_fail; return 1; }
    sess_no_lock
}
mut_unknown() { printf 'extra=1\n' >>"$SESS"; }
mut_dup_round() { printf 'round=7\n' >>"$SESS"; }
mut_dup_version() { printf 'version=1\n' >>"$SESS"; }
mut_malformed() { printf 'garbage\n' >>"$SESS"; }
mut_version2() { sed -i 's/^version=1$/version=2/' "$SESS"; }
mut_other_repo() { sed -i "s|^repo=.*|repo=$(printf '%s' '/some/other/repo' | base64 | tr -d '\r\n')|" "$SESS"; }
mut_round0() { sed -i 's/^round=.*/round=0/' "$SESS"; }
mut_round_text() { sed -i 's/^round=.*/round=abc/' "$SESS"; }
mut_round_neg() { sed -i 's/^round=.*/round=-3/' "$SESS"; }
mut_owned_dotdot() { printf 'owned=%s\n' "$(printf '%s' '../x' | base64 | tr -d '\r\n')" >>"$SESS"; }
mut_owned_inner_dotdot() { printf 'owned=%s\n' "$(printf '%s' 'a/../x' | base64 | tr -d '\r\n')" >>"$SESS"; }
mut_owned_abs() { printf 'owned=%s\n' "$(printf '%s' '/etc/passwd' | base64 | tr -d '\r\n')" >>"$SESS"; }
mut_owned_empty() { printf 'owned=\n' >>"$SESS"; }
mut_owned_undecodable() { printf 'owned=!!!\n' >>"$SESS"; }
mut_snapshot_path() { sed -i "s|^snapshot=.*|snapshot=$(printf '%s' "$BASE/elsewhere.snapshot" | base64 | tr -d '\r\n')|" "$SESS"; }
mut_no_sidecar() { rm -f "$SESS.snapshot"; }
mut_missing_round() { sed -i '/^round=/d' "$SESS"; }
case_sess_bad_unknown() { sess_corrupt "unknown field" "unknown field" mut_unknown; }
case_sess_bad_dup_round() { sess_corrupt "duplicated round" "duplicated or missing 'round'" mut_dup_round; }
case_sess_bad_dup_version() { sess_corrupt "duplicated version" "duplicated or missing 'version'" mut_dup_version; }
case_sess_bad_malformed() { sess_corrupt "malformed line" "malformed" mut_malformed; }
case_sess_bad_version() { sess_corrupt "version 2" "unsupported version" mut_version2; }
case_sess_bad_repo() { sess_corrupt "other repo" "different repository" mut_other_repo; }
case_sess_bad_round0() { sess_corrupt "round 0" "not a positive integer" mut_round0; }
case_sess_bad_round_text() { sess_corrupt "round abc" "not a positive integer" mut_round_text; }
case_sess_bad_round_neg() { sess_corrupt "round -3" "not a positive integer" mut_round_neg; }
case_sess_bad_missing_round() { sess_corrupt "missing round" "duplicated or missing 'round'" mut_missing_round; }
case_sess_bad_owned_dotdot() { sess_corrupt "owned ../x" "'..'" mut_owned_dotdot; }
case_sess_bad_owned_inner_dotdot() { sess_corrupt "owned a/../x" "'..'" mut_owned_inner_dotdot; }
case_sess_bad_owned_abs() { sess_corrupt "owned absolute" "absolute" mut_owned_abs; }
case_sess_bad_owned_empty() { sess_corrupt "owned empty" "empty owned entry" mut_owned_empty; }
case_sess_bad_owned_undecodable() { sess_corrupt "owned undecodable" "unreadable owned entry" mut_owned_undecodable; }
case_sess_bad_snapshot_path() { sess_corrupt "snapshot path" "unexpected snapshot path" mut_snapshot_path; }
case_sess_bad_no_sidecar() { sess_corrupt "sidecar missing" "snapshot not found" mut_no_sidecar; }
case_sess_other_flavour_repo_form() {
    # a session written by the other script flavour names the repository in another path form: it is refused
    # with the "different repository" error and never used
    sess_corrupt "windows-form repo" "different repository" mut_win_repo
}
mut_win_repo() { sed -i "s|^repo=.*|repo=$(printf '%s' 'C:\Users\x\repo' | base64 | tr -d '\r\n')|" "$SESS"; }
case_sess_guard_exit6() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    cp "$SESS" "$BASE/session.before"
    reset_calls
    export FAKE_MODE=append FAKE_TARGET="$ROOT/.git/config" FAKE_TEXT=$'[user]\n\tname = '"$MARKER"
    export GIT_SHIM_TRIGGER="$ROOT/.git/config"
    local old_path="$PATH"; PATH="$GITSHIM:$PATH"
    sess_run
    PATH="$old_path"
    # exit 6: no verification, no session update, the lock is still released
    [[ $IMPL_CODE -eq 6 && "$IMPL_OUT" == *"[CODEX_GIT_CONFIG_CHANGED]"* ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" != *"[CODEX_SESSION] round="* && "$(last_line)" == "$RESULT_OK_SKIPPED" ]] || { sess_fail; return 1; }
    cmp -s "$SESS" "$BASE/session.before" || { echo "  session file changed" >&2; return 1; }
    sess_no_lock && sess_dir_clean || return 1
    [[ ! -s "$FAKE_DIR/git_after.log" ]] || { echo "  git ran after the change:" >&2; cat "$FAKE_DIR/git_after.log" >&2; return 1; }
    PATH="$GITSHIM:$PATH"; git --version >/dev/null; PATH="$old_path"
    [[ -s "$FAKE_DIR/git_after.log" ]]
}
case_sess_guard_exit7_new_session() {
    new_repo; git -C "$ROOT" config core.hooksPath '%(prefix)/nonexistent-hooks'
    export FAKE_MODE=ok
    sess_run
    [[ $IMPL_CODE -eq 7 && "$IMPL_OUT" == *"[CODEX_GIT_GUARD_FAILED]"* && "$IMPL_OUT" != *"[CODEX_IMPLEMENT_RESULT]"* ]] || { sess_fail; return 1; }
    ! codex_called || return 1
    [[ ! -e "$SESS" && ! -e "$SESS.snapshot" ]] && sess_no_lock && sess_dir_clean && no_leftovers
}
case_sess_guard_exit7_continuation() {
    # exit 7 in a continuation: the existing session stays exactly as it was
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    cp "$SESS" "$BASE/session.before"; cp "$SESS.snapshot" "$BASE/snap.before"; reset_calls
    git -C "$ROOT" config core.hooksPath '%(prefix)/nonexistent-hooks'
    sess_run
    [[ $IMPL_CODE -eq 7 ]] || { sess_fail; return 1; }
    ! codex_called || return 1
    cmp -s "$SESS" "$BASE/session.before" && cmp -s "$SESS.snapshot" "$BASE/snap.before" && sess_no_lock
}
# A git shim that fails on demand: GIT_FAIL_HEAD=1 fails "git ... HEAD ..." (the snapshot reads HEAD), GIT_FAIL_Z=1
# fails "git ... -z ..." (only the session code reads the status with -z; the preflight of a NEW session and
# codex-verify do not).
make_gitfail() {
    mkdir -p "$BASE/gitfail"
    cat >"$BASE/gitfail/git" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
    if [[ "\$a" == "HEAD" && -n "\${GIT_FAIL_HEAD:-}" ]]; then echo "simulated failure" >&2; exit 128; fi
    if [[ "\$a" == "-z" && -n "\${GIT_FAIL_Z:-}" ]]; then echo "simulated failure" >&2; exit 128; fi
done
exec "$REAL_GIT" "\$@"
EOF
    chmod +x "$BASE/gitfail/git"
}
case_sess_snapshot_failure_new_session() {
    new_repo; export FAKE_MODE=ok
    make_gitfail
    export GIT_FAIL_HEAD=1
    local old_path="$PATH"; PATH="$BASE/gitfail:$PATH"
    sess_run
    PATH="$old_path"; unset GIT_FAIL_HEAD
    [[ $IMPL_CODE -eq 1 && "$IMPL_OUT" == *"snapshot failed"* ]] || { sess_fail; return 1; }
    ! codex_called || return 1
    [[ ! -e "$SESS" && ! -e "$SESS.snapshot" ]] && sess_no_lock && sess_dir_clean && no_leftovers
}
sess_run_fail_z() {
    make_gitfail
    export GIT_FAIL_Z=1
    local old_path="$PATH"; PATH="$BASE/gitfail:$PATH"
    sess_run "$@"
    PATH="$old_path"; unset GIT_FAIL_Z
}
case_sess_write_failure() {
    # the status needed for the update cannot be read after the run: exit 5, the result line is still last
    new_repo; export FAKE_MODE=ok
    sess_run_fail_z
    [[ $IMPL_CODE -eq 5 ]] || { sess_fail; return 1; }
    [[ "$(last_line)" == "$SESS_RESULT_OK" && "$IMPL_OUT" == *"[CODEX_SESSION] update_failed path=$SESS"* ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" != *"[CODEX_SESSION] round="* && "$IMPL_ERR" == *"The session was not updated"* ]] || { sess_fail; return 1; }
    sess_no_lock
}
case_sess_write_failure_precedence() {
    # a violation (2) wins over a session write failure (5); the failure is still reported on stdout
    new_repo; export FAKE_MODE=commit
    sess_run_fail_z
    [[ $IMPL_CODE -eq 2 && "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=violation" ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" == *"[CODEX_SESSION] update_failed path=$SESS"* ]] || { sess_fail; return 1; }
    sess_no_lock
}
case_sess_write_failure_dir_gone() {
    # the session directory disappears while Codex runs: the sidecar is gone too, so the verify error (4)
    # wins over the session write failure (5); the failure is still reported on stdout
    new_repo; export FAKE_MODE=ok FAKE_RMDIR="$SESSDIR"
    sess_run
    [[ $IMPL_CODE -eq 4 && "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=error" ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" == *"[CODEX_SESSION] update_failed path="* ]] || { sess_fail; return 1; }
}
case_sess_special_names() {
    new_repo
    local jp; jp="$(printf '\xe6\x97\xa5\xe6\x9c\xac')"
    export FAKE_MODE=file FAKE_FILE="dir with space/${jp} file.txt"
    sess_run
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" == *"[CODEX_SESSION] round=1 owned=1"* ]] || { sess_fail; return 1; }
    [[ "$IMPL_ERR" == *"dir with space/${jp} file.txt"* ]] || { sess_fail; return 1; }
    # round 2 starts on the dirty tree: the name must have survived the round trip through the session file
    export FAKE_FILE="plain.txt"
    sess_run
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" == *"[CODEX_SESSION] round=2 owned=2"* ]] || { sess_fail; return 1; }
}
case_sess_newline_name() {
    new_repo
    local nm=$'line1\nline2.txt'
    # (Windows-hosted shells map a newline in a name to another character, so the case cannot be built there)
    case "$(uname -s 2>/dev/null)" in MINGW*|MSYS*|CYGWIN*) return 77 ;; esac
    printf 'x\n' >"$BASE/nltest" 2>/dev/null; rm -f "$BASE/nltest"
    printf 'x\n' >"$ROOT/$nm" 2>/dev/null || return 77
    [[ -f "$ROOT/$nm" ]] || return 77
    rm -f "$ROOT/$nm"
    export FAKE_MODE=file FAKE_FILE="$nm"
    sess_run
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" == *"[CODEX_SESSION] round=1 owned=1"* ]] || { sess_fail; return 1; }
    # the log line shows the newline as the text \n, so one line cannot be split by a crafted name
    [[ "$IMPL_ERR" == *'CODEX: owned=line1\nline2.txt'* ]] || { sess_fail; return 1; }
    export FAKE_MODE=file FAKE_FILE="second.txt"
    sess_run
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" == *"[CODEX_SESSION] round=2 owned=2"* ]]
}
case_sess_rename_both_sides() {
    # Codex edits tracked.txt (round 1); the user then renames it (staged rename). Round 2 sees the new name as an
    # outside change; after adopting, the old and the new name are both owned.
    new_repo
    export FAKE_MODE=append FAKE_TARGET="$ROOT/tracked.txt" FAKE_TEXT="edited"
    sess_run; [[ $IMPL_CODE -eq 0 ]] || { sess_fail; return 1; }
    git -C "$ROOT" mv tracked.txt renamed.txt || return 1
    export FAKE_MODE=file FAKE_FILE=third.txt
    reset_calls
    sess_run
    preflight_error && [[ "$IMPL_OUT" == *"renamed.txt"* && "$IMPL_OUT" != *"tracked.txt"* ]] || { sess_fail; return 1; }
    reset_calls
    sess_run --adopt-changes
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" == *"adopted=1 paths=renamed.txt"* && "$IMPL_OUT" == *"[CODEX_SESSION] round=2 owned=3 "* ]] || { sess_fail; return 1; }
}
case_sess_no_session_unchanged() {
    new_repo; export FAKE_MODE=ok
    run_impl --repo "$ROOT" --task-file "$TASK"
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" != *"[CODEX_SESSION]"* ]] || return 1
    [[ "$(printf '%s\n' "$IMPL_OUT" | head -n 1)" == "--- codex response ---" ]] && no_leftovers
}

# --- Review round 1: tampering during the run, close, submodules, lock token, session_write ---
case_sess_snapshot_changed_plain() {
    # Codex changes the temporary snapshot of a plain run: it is not trusted, check is not run (exit 4)
    new_repo; export FAKE_MODE=snapclobber
    run_impl --repo "$ROOT" --task-file "$TASK"
    [[ $IMPL_CODE -eq 4 && "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=error" ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" == *"[CODEX_VERIFY_ERROR] The snapshot changed during the run"* ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" != *"--- git status --porcelain=v1"* ]] && no_leftovers
}
case_sess_snapshot_changed_new() {
    new_repo; export FAKE_MODE=file FAKE_FILE="$SESS.snapshot"
    sess_run
    [[ $IMPL_CODE -eq 4 && "$(last_line)" == "[CODEX_IMPLEMENT_RESULT] codex=ok verify=error" ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" == *"[CODEX_VERIFY_ERROR] The snapshot changed during the run"* && "$IMPL_OUT" == *"[CODEX_SESSION] update_failed path=$SESS"* ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" != *"--- git status --porcelain=v1"* && "$IMPL_OUT" != *"[CODEX_SESSION] round="* ]] || { sess_fail; return 1; }
    grep -q '^round=1$' "$SESS" && ! grep -q '^owned=' "$SESS" && sess_no_lock
}
case_sess_snapshot_changed_continuation() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    local before; before="$(cat "$SESS")"
    export FAKE_MODE=file FAKE_FILE="$SESS.snapshot"; reset_calls
    sess_run
    [[ $IMPL_CODE -eq 4 && "$IMPL_OUT" == *"[CODEX_SESSION] update_failed path=$SESS"* && "$IMPL_OUT" != *"[CODEX_SESSION] round="* ]] || { sess_fail; return 1; }
    [[ "$(cat "$SESS")" == "$before" ]] && sess_no_lock
}
case_sess_file_changed() {
    # Codex rewrites the session file: the helper does not write over it (exit 5, update_failed)
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    export FAKE_MODE=file FAKE_FILE="$SESS"; reset_calls
    sess_run
    [[ $IMPL_CODE -eq 5 && "$(last_line)" == "$SESS_RESULT_OK" ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" == *"[CODEX_SESSION] update_failed path=$SESS"* && "$IMPL_OUT" != *"[CODEX_SESSION] round="* ]] || { sess_fail; return 1; }
    [[ "$IMPL_ERR" == *"the session file changed during the run"* ]] || { sess_fail; return 1; }
    [[ "$(cat "$SESS")" == "x" ]] && sess_no_lock && sess_dir_clean
}
case_sess_file_replaced_by_dir() {
    # the session file becomes a directory during the run: nothing is moved into it
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    export FAKE_MODE=dirrep FAKE_FILE="$SESS"; reset_calls
    sess_run
    [[ $IMPL_CODE -eq 5 && "$IMPL_OUT" == *"[CODEX_SESSION] update_failed path=$SESS"* && "$IMPL_OUT" != *"[CODEX_SESSION] round="* ]] || { sess_fail; return 1; }
    [[ -d "$SESS" && -z "$(ls -A "$SESS")" ]] || { echo "  something was put into the directory" >&2; return 1; }
    [[ -z "$(find "$SESSDIR" -maxdepth 1 -name '*.tmp.*')" ]] && sess_no_lock
}
case_sess_lock_replaced() {
    # somebody else's lock (no token of this run) is not removed
    new_repo; export FAKE_MODE=file FAKE_FILE="$SESS.lock"
    sess_run
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" == *"[CODEX_SESSION] round=1 "* ]] || { sess_fail; return 1; }
    [[ -f "$SESS.lock" && "$(cat "$SESS.lock")" == "x" && "$IMPL_ERR" == *"session lock was changed"* ]]
}
case_sess_lock_token() {
    # the lock a run leaves while active carries pid and a token (checked through a lock that blocks a second run)
    new_repo; export FAKE_MODE=ok
    printf 'pid=1 time=t token=zzz\n' >"$SESS.lock"
    sess_run
    [[ $IMPL_CODE -eq 1 && "$IMPL_OUT" == *"token=zzz"* ]] || { sess_fail; return 1; }
    [[ "$(cat "$SESS.lock")" == "pid=1 time=t token=zzz" ]]
}
case_sess_close_non_session() {
    new_repo; printf 'hello\n' >"$SESS"; printf 'snap\n' >"$SESS.snapshot"
    run_impl --repo "$ROOT" --session "$SESS" --close-session
    preflight_error || { sess_fail; return 1; }
    [[ -f "$SESS" && -f "$SESS.snapshot" && "$(cat "$SESS")" == "hello" ]] && sess_no_lock
}
case_sess_close_other_repo() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    local r2="$BASE/repo2"; rm -rf "$r2"; mkdir -p "$r2"; git -C "$r2" init -q
    reset_calls
    run_impl --repo "$r2" --session "$SESS" --close-session
    preflight_error && [[ "$IMPL_OUT" == *"different repository"* ]] || { sess_fail; return 1; }
    [[ -f "$SESS" && -f "$SESS.snapshot" ]] && sess_no_lock
}
case_sess_close_sidecar_dir() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    rm -f "$SESS.snapshot"; mkdir "$SESS.snapshot"
    reset_calls
    run_impl --repo "$ROOT" --session "$SESS" --close-session
    preflight_error && [[ "$IMPL_OUT" == *"not a regular file"* ]] || { sess_fail; return 1; }
    [[ -f "$SESS" && -d "$SESS.snapshot" ]] && sess_no_lock
}
case_sess_close_sidecar_missing() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || return 1
    rm -f "$SESS.snapshot"
    run_impl --repo "$ROOT" --session "$SESS" --close-session
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" == *"[CODEX_SESSION] closed path=$SESS"* && "$IMPL_ERR" == *"already missing"* ]] || { sess_fail; return 1; }
    [[ ! -e "$SESS" && ! -e "$SESS.snapshot" ]] && sess_no_lock
}
# a repository with a submodule whose changes diff.ignoreSubmodules=all would hide
sub_add() {
    local src="$BASE/subsrc"
    rm -rf "$src"; mkdir -p "$src"
    git -C "$src" init -q
    git -C "$src" config user.email test@example.com; git -C "$src" config user.name Test; git -C "$src" config core.autocrlf false
    printf 'one\n' >"$src/f.txt"; git -C "$src" add f.txt; git -C "$src" commit -qm one
    git -C "$ROOT" -c protocol.file.allow=always submodule add -q "$src" sub >/dev/null 2>&1 || return 1
    git -C "$ROOT" commit -qm sub >/dev/null 2>&1 || return 1
    git -C "$ROOT" config diff.ignoreSubmodules all
}
sub_dirty() {
    printf 'two\n' >>"$ROOT/sub/f.txt"
    # as intended, the default view hides the change and the explicit option shows it
    [[ -z "$(git -C "$ROOT" status --porcelain -- sub)" && -n "$(git -C "$ROOT" status --porcelain --ignore-submodules=none -- sub)" ]]
}
case_sess_submodule_plain() {
    new_repo
    sub_add && sub_dirty || { echo "  (cannot build the submodule test repository)"; return 77; }
    run_impl --repo "$ROOT" --task-file "$TASK"
    preflight_error && [[ "$IMPL_OUT" == *"not clean"* ]]
}
case_sess_submodule_outside() {
    new_repo; export FAKE_MODE=ok
    sub_add || { echo "  (cannot build the submodule test repository)"; return 77; }
    sess_run; [[ $IMPL_CODE -eq 0 ]] || { sess_fail; return 1; }
    sub_dirty || return 77
    reset_calls
    sess_run
    preflight_error && [[ "$IMPL_OUT" == *"outside this delegation session: sub"* ]] || { sess_fail; return 1; }
    sess_no_lock
}
# session_write is tested on its own: its definition is read from the script
SHA_X="$(printf '%064d' 0 | tr '0' 'a')"
sw_load() {
    REPO_REAL="/r"
    eval "$(sed -n '/^b64e() /p' "$IMPL")"
    eval "$(sed -n '/^session_write() {/,/^}/p' "$IMPL")"
}
case_sess_write_ok() {
    new_repo; local d="$BASE/sw"; rm -rf "$d"; mkdir -p "$d"; : >"$d/dest"
    ( sw_load; session_write "$d/dest" "$d/dest.snapshot" "$SHA_X" 3 a.txt "b c.txt" ) || return 1
    grep -q '^version=1$' "$d/dest" && grep -q '^round=3$' "$d/dest" && [[ "$(grep -c '^owned=' "$d/dest")" -eq 2 ]] || return 1
    [[ "$(ls -A "$d")" == "dest" ]]
}
case_sess_write_dest_dir() {
    new_repo; local d="$BASE/sw"; rm -rf "$d"; mkdir -p "$d/dest"
    if ( sw_load; session_write "$d/dest" "$d/dest.snapshot" "$SHA_X" 1 a.txt ); then return 1; fi
    [[ -d "$d/dest" && -z "$(ls -A "$d/dest")" && "$(ls -A "$d")" == "dest" ]]
}
case_sess_write_readonly_dir() {
    new_repo; local d="$BASE/sw"; rm -rf "$d"; mkdir -p "$d"; printf 'old\n' >"$d/dest"; chmod a-w "$d"
    if ( : >"$d/probe" ) 2>/dev/null; then rm -f "$d/probe"; chmod u+w "$d"; echo "  (the directory cannot be made read-only here)"; return 77; fi
    local rc=0
    if ( sw_load; session_write "$d/dest" "$d/dest.snapshot" "$SHA_X" 1 a.txt ); then rc=1; fi
    chmod u+w "$d"
    [[ $rc -eq 0 && "$(cat "$d/dest")" == "old" && "$(ls -A "$d")" == "dest" ]]
}

# --- Review round 2: untracked files, snapshot checksum, post-run temp dir, exact lock ---
case_r2_untracked_hidden_plain() {
    new_repo; git -C "$ROOT" config status.showUntrackedFiles no
    echo x >"$ROOT/untracked.txt"
    [[ -z "$(git -C "$ROOT" status --porcelain)" ]] || return 77   # the setting must hide the file for the case to mean anything
    run_impl --repo "$ROOT" --task-file "$TASK"
    preflight_error && [[ "$IMPL_OUT" == *"not clean"* ]]
}
case_r2_untracked_hidden_session() {
    new_repo; git -C "$ROOT" config status.showUntrackedFiles no
    echo x >"$ROOT/untracked.txt"
    [[ -z "$(git -C "$ROOT" status --porcelain)" ]] || return 77
    sess_run
    preflight_error && [[ "$IMPL_OUT" == *"not clean"* ]] && [[ ! -e "$SESS" && ! -e "$SESS.snapshot" ]] && sess_no_lock
}
case_r2_sha_recorded() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || { sess_fail; return 1; }
    local want; want="$(sha256sum "$SESS.snapshot" | cut -d' ' -f1)"
    [[ "$(grep -c '^snapshot_sha256=' "$SESS")" -eq 1 && "$(grep '^snapshot_sha256=' "$SESS")" == "snapshot_sha256=$want" ]] || return 1
    export FAKE_MODE=file FAKE_FILE=second.txt
    sess_run; [[ $IMPL_CODE -eq 0 ]] || { sess_fail; return 1; }
    [[ "$(grep '^snapshot_sha256=' "$SESS")" == "snapshot_sha256=$want" ]]
}
mut_no_sha() { sed -i '/^snapshot_sha256=/d' "$SESS"; }
mut_bad_sha() { sed -i 's/^snapshot_sha256=.*/snapshot_sha256=XYZ/' "$SESS"; }
mut_sidecar_replaced() { printf 'another regular file\n' >"$SESS.snapshot"; }
case_r2_session_without_sha() { sess_corrupt "no snapshot_sha256" "duplicated or missing 'snapshot_sha256'" mut_no_sha; }
case_r2_session_bad_sha() { sess_corrupt "bad snapshot_sha256" "not a sha256 value" mut_bad_sha; }
case_r2_sidecar_replaced_continue() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || { sess_fail; return 1; }
    mut_sidecar_replaced
    cp "$SESS" "$BASE/session.before"; cp "$SESS.snapshot" "$BASE/snap.before"; reset_calls
    sess_run
    preflight_error && [[ "$IMPL_OUT" == *"does not match the checksum"* ]] || { sess_fail; return 1; }
    cmp -s "$SESS" "$BASE/session.before" && cmp -s "$SESS.snapshot" "$BASE/snap.before" && sess_no_lock
}
case_r2_sidecar_replaced_close() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || { sess_fail; return 1; }
    mut_sidecar_replaced
    cp "$SESS" "$BASE/session.before"; cp "$SESS.snapshot" "$BASE/snap.before"; reset_calls
    run_impl --repo "$ROOT" --session "$SESS" --close-session
    preflight_error && [[ "$IMPL_OUT" == *"does not match the checksum"* && "$IMPL_OUT" == *"by hand"* && "$IMPL_OUT" != *"closed path="* ]] || { sess_fail; return 1; }
    cmp -s "$SESS" "$BASE/session.before" && cmp -s "$SESS.snapshot" "$BASE/snap.before" && sess_no_lock
}
case_r2_close_ok_checksum() {
    new_repo; export FAKE_MODE=ok
    sess_run; [[ $IMPL_CODE -eq 0 ]] || { sess_fail; return 1; }
    export FAKE_MODE=file FAKE_FILE=second.txt
    sess_run; [[ $IMPL_CODE -eq 0 ]] || { sess_fail; return 1; }
    run_impl --repo "$ROOT" --session "$SESS" --close-session
    [[ $IMPL_CODE -eq 0 && "$IMPL_OUT" == "[CODEX_SESSION] closed path=$SESS" ]] || { sess_fail; return 1; }
    [[ ! -e "$SESS" && ! -e "$SESS.snapshot" ]] && sess_no_lock
}
case_r2_tmpdir_fails_after_codex() {
    # the temporary directory check fails only after Codex ran (the link TMPDIR is re-pointed into the repository):
    # update_failed, the result line stays last, exit 5
    new_repo
    mkdir "$ROOT/emptydir"
    MSYS=winsymlinks:nativestrict ln -s "$TMP_ISOLATED" "$BASE/tmplink" 2>/dev/null || true
    [[ -L "$BASE/tmplink" ]] || return 77
    local old="$TMPDIR"
    export TMPDIR="$BASE/tmplink"
    export FAKE_MODE=relink FAKE_FILE="$BASE/tmplink" FAKE_TARGET="$ROOT/emptydir"
    sess_run
    export TMPDIR="$old"
    rm -f "$BASE/tmplink"
    [[ $IMPL_CODE -eq 5 ]] || { sess_fail; return 1; }
    [[ "$(last_line)" == "$SESS_RESULT_OK" && "$IMPL_OUT" == *"[CODEX_SESSION] update_failed path=$SESS"* ]] || { sess_fail; return 1; }
    [[ "$IMPL_OUT" != *"[CODEX_SESSION] round="* && "$IMPL_ERR" == *"Temporary directory must be outside the repository"* ]] || { sess_fail; return 1; }
    sess_no_lock
}
case_r2_lock_extra_content() {
    # a lock that still carries this run's line but was changed (extra content) is not removed
    new_repo; export FAKE_MODE=append FAKE_TARGET="$SESS.lock" FAKE_TEXT="extra"
    sess_run
    [[ $IMPL_CODE -eq 0 && "$IMPL_ERR" == *"session lock was changed"* ]] || { sess_fail; return 1; }
    [[ -f "$SESS.lock" && "$(grep -c . "$SESS.lock")" -eq 2 ]]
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
test_case "session: new session creates session file and sidecar, round=1 before the result line" case_sess_new
test_case "session: continuation on a dirty tree with only owned paths runs (round=2, owned grows)" case_sess_continue_owned
test_case "session: change outside the session stops with exit 1, Codex not called" case_sess_outside_change
test_case "session: --adopt-changes takes outside paths over and runs" case_sess_adopt
test_case "session: a commit in round 2 is a violation (compared with the round 1 snapshot)" case_sess_commit_in_round2
test_case "session: protected file in round 2 is a violation; --allow works and is needed in each round" case_sess_protected_in_round2
test_case "session: --close-session removes session file and sidecar, no Codex" case_sess_close
test_case "session: --close-session without a session file is an error" case_sess_close_missing
test_case "session: --close-session with --task-file is an error" case_sess_close_with_task
test_case "session: --close-session without --session is an error" case_sess_close_without_session
test_case "session: --adopt-changes without --session is an error" case_sess_adopt_without_session
test_case "session: --adopt-changes on a new session is an error" case_sess_adopt_new_session
test_case "session: --adopt-changes with --close-session is an error" case_sess_adopt_with_close
test_case "session: a new session needs a clean tree" case_sess_new_needs_clean
test_case "session: empty --session value is an error" case_sess_empty_value
test_case "session: session path inside the repository is an error" case_sess_in_repo
test_case "session: relative session path resolving into the repository is an error" case_sess_in_repo_subdir_relative
test_case "session: session file that is a link is an error" case_sess_link_file
test_case "session: snapshot sidecar that is a link is an error" case_sess_link_snapshot
test_case "session: a leftover sidecar without a session file is an error and is kept" case_sess_snapshot_leftover_kept
test_case "session: existing lock is an error naming the lock, Codex not called, lock kept" case_sess_lock_held
test_case "session: lock released after exit 0 and exit 2" case_sess_lock_released
test_case "session: lock released after exit 3, session still created" case_sess_lock_released_codex_failed
test_case "session: corrupt session file (unknown field)" case_sess_bad_unknown
test_case "session: corrupt session file (duplicated round)" case_sess_bad_dup_round
test_case "session: corrupt session file (duplicated version)" case_sess_bad_dup_version
test_case "session: corrupt session file (malformed line)" case_sess_bad_malformed
test_case "session: corrupt session file (unsupported version)" case_sess_bad_version
test_case "session: session file of another repository" case_sess_bad_repo
test_case "session: corrupt session file (round 0)" case_sess_bad_round0
test_case "session: corrupt session file (round not a number)" case_sess_bad_round_text
test_case "session: corrupt session file (negative round)" case_sess_bad_round_neg
test_case "session: corrupt session file (missing round)" case_sess_bad_missing_round
test_case "session: corrupt session file (owned ..)" case_sess_bad_owned_dotdot
test_case "session: corrupt session file (owned a/../x)" case_sess_bad_owned_inner_dotdot
test_case "session: corrupt session file (owned absolute)" case_sess_bad_owned_abs
test_case "session: corrupt session file (owned empty)" case_sess_bad_owned_empty
test_case "session: corrupt session file (owned undecodable)" case_sess_bad_owned_undecodable
test_case "session: corrupt session file (snapshot path is not the sidecar)" case_sess_bad_snapshot_path
test_case "session: missing sidecar snapshot" case_sess_bad_no_sidecar
test_case "session: guard exit 6 leaves the session file untouched, no git run, lock released" case_sess_guard_exit6
test_case "session: guard exit 7 on a new session leaves no session, sidecar or lock" case_sess_guard_exit7_new_session
test_case "session: guard exit 7 on a continuation leaves the session untouched" case_sess_guard_exit7_continuation
test_case "session: snapshot failure on a new session leaves nothing behind" case_sess_snapshot_failure_new_session
test_case "session: update failure is exit 5 with the result line last" case_sess_write_failure
test_case "session: a violation (exit 2) wins over an update failure" case_sess_write_failure_precedence
test_case "session: session directory removed during the run is exit 4 (verify error wins)" case_sess_write_failure_dir_gone
test_case "session: spaces and a non-ASCII name round-trip through the session file" case_sess_special_names
test_case "session: a newline in a file name round-trips and is shown as backslash-n" case_sess_newline_name
test_case "session: both sides of a rename are read from the status" case_sess_rename_both_sides
test_case "session: a run without --session is unchanged" case_sess_no_session_unchanged
test_case "review: a snapshot changed during a plain run is not trusted (exit 4, check not run)" case_sess_snapshot_changed_plain
test_case "review: a snapshot changed during a new session round is exit 4 and the session is not updated" case_sess_snapshot_changed_new
test_case "review: a snapshot changed during a continuation is exit 4 and the session is untouched" case_sess_snapshot_changed_continuation
test_case "review: a session file changed during the run is not overwritten (exit 5)" case_sess_file_changed
test_case "review: a session file replaced by a directory during the run gets nothing moved into it" case_sess_file_replaced_by_dir
test_case "review: a lock replaced during the run is not removed" case_sess_lock_replaced
test_case "review: a lock of another run is reported with its content and kept" case_sess_lock_token
test_case "review: --close-session on a file that is not a session deletes nothing" case_sess_close_non_session
test_case "review: --close-session on a session of another repository deletes nothing" case_sess_close_other_repo
test_case "review: --close-session with a directory as sidecar is an error, session kept" case_sess_close_sidecar_dir
test_case "review: --close-session with a missing sidecar closes" case_sess_close_sidecar_missing
test_case "review: a dirty submodule hidden by diff.ignoreSubmodules stops a plain run" case_sess_submodule_plain
test_case "review: a dirty submodule hidden by diff.ignoreSubmodules is outside the session" case_sess_submodule_outside
test_case "review: session_write writes the file and leaves nothing behind" case_sess_write_ok
test_case "review: session_write refuses a directory as destination" case_sess_write_dest_dir
test_case "review: session_write failing leaves the existing file and removes nothing else" case_sess_write_readonly_dir
test_case "review2: status.showUntrackedFiles=no does not hide an untracked file from a plain run" case_r2_untracked_hidden_plain
test_case "review2: status.showUntrackedFiles=no does not hide an untracked file from a new session" case_r2_untracked_hidden_session
test_case "review2: the snapshot sha256 is recorded in round 1 and kept by later rounds" case_r2_sha_recorded
test_case "review2: a session file without snapshot_sha256 is invalid" case_r2_session_without_sha
test_case "review2: a session file with a malformed snapshot_sha256 is invalid" case_r2_session_bad_sha
test_case "review2: a replaced sidecar refuses the continuation and nothing is modified" case_r2_sidecar_replaced_continue
test_case "review2: a replaced sidecar refuses --close-session and nothing is deleted" case_r2_sidecar_replaced_close
test_case "review2: --close-session with a matching sidecar still closes" case_r2_close_ok_checksum
test_case "review2: a temporary directory check failing after Codex is update_failed, exit 5, result line last" case_r2_tmpdir_fails_after_codex
test_case "review2: a lock changed during the run (extra content) is not removed" case_r2_lock_extra_content
printf 'Passed: %d / %d\n' "$passed" "$total"
[[ $passed -eq $total ]]
