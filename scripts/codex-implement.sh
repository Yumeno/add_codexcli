#!/usr/bin/env bash
# codex-implement.sh - One-command wrapper for the /codex-implement workflow.
# Usage: bash codex-implement.sh --repo <abs path> --task-file <path>
#            [--model NAME] [--timeout SEC] [--allow PATTERN]...
#
# Flow: preflight checks -> codex-verify snapshot -> build spec (safety text +
# task) -> codex-wrapper (workspace-write) -> codex-verify check -> cleanup.
#
# Exit codes:
#   0  everything succeeded
#   1  usage / preflight / snapshot failure (Codex was not called)
#   2  verification found a violation
#   3  codex-wrapper failed (verification itself found no violation)
#   4  verification itself failed
#
# The last stdout line (when Codex was called) is:
#   [CODEX_IMPLEMENT_RESULT] codex=<ok|failed(exit=N)> verify=<ok|violation|error>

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

printf '%s\n' '--- codex response ---'
set +e
bash "$WRAPPER" "${WRAPPER_ARGS[@]}"
CODEX_EXIT=$?
set -e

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
