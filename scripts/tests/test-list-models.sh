#!/usr/bin/env bash
# test-list-models.sh - Tests for list-codex-models.sh
# Usage: bash scripts/tests/test-list-models.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HELPER="$SCRIPT_DIR/scripts/list-codex-models.sh"

PASSED=0
FAILED=0
TOTAL=0

test_case() {
    TOTAL=$((TOTAL + 1))
    printf "  TEST: %s ... " "$1"
}
pass() { echo "PASS"; PASSED=$((PASSED + 1)); }
fail() { echo "FAIL: $1"; FAILED=$((FAILED + 1)); }

echo ""
echo "=== list-codex-models.sh Tests ==="
echo ""

test_case "Rejects unknown options"
OUTPUT=$(bash "$HELPER" --no-such-flag 2>&1)
CODE=$?
if [[ $CODE -eq 1 ]]; then pass; else fail "Expected exit 1, got $CODE"; fi

test_case "Prints help with -h"
OUTPUT=$(bash "$HELPER" -h 2>&1)
CODE=$?
if [[ $CODE -eq 0 ]] && echo "$OUTPUT" | grep -qi "usage"; then
    pass
else
    fail "Expected exit 0 with usage text, got exit=$CODE output='$OUTPUT'"
fi

test_case "Lists at least one model name (default mode)"
OUTPUT=$(bash "$HELPER" 2>&1)
CODE=$?
if [[ $CODE -eq 0 ]] && [[ -n "$OUTPUT" ]]; then
    pass
else
    fail "Expected exit 0 with non-empty output, got exit=$CODE output='$OUTPUT'"
fi

test_case "--json mode emits JSON (starts with { or [)"
OUTPUT=$(bash "$HELPER" --json 2>&1)
CODE=$?
FIRST_CHAR=$(printf '%s' "$OUTPUT" | sed -e 's/^[[:space:]]*//' | cut -c1)
if [[ $CODE -eq 0 ]] && [[ "$FIRST_CHAR" == "{" || "$FIRST_CHAR" == "[" ]]; then
    pass
else
    fail "Expected JSON output, got exit=$CODE first='$FIRST_CHAR' output='$OUTPUT'"
fi

test_case "--bundled mode also produces output"
OUTPUT=$(bash "$HELPER" --bundled 2>&1)
CODE=$?
if [[ $CODE -eq 0 ]] && [[ -n "$OUTPUT" ]]; then
    pass
else
    fail "Expected exit 0 with non-empty output, got exit=$CODE output='$OUTPUT'"
fi

# --------------------------------------------------
# Name extraction against a fake codex (fixed JSON catalogs, issue #51)
FAKE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/codex_listfake_XXXXXX")
trap 'rm -rf "$FAKE_DIR"' EXIT
cat > "$FAKE_DIR/codex" <<'FAKEEOF'
#!/usr/bin/env bash
cat "$FAKE_MODELS_JSON"
FAKEEOF
chmod +x "$FAKE_DIR/codex"
export FAKE_MODELS_JSON="$FAKE_DIR/models.json"

test_case "slug wins over service-tier id/name (no Fast / priority in list)"
cat > "$FAKE_MODELS_JSON" <<'JSONEOF'
{"models":[
 {"slug":"gpt-9-test","display_name":"GPT 9","service_tiers":[{"id":"priority","name":"Fast"}]},
 {"slug":"gpt-8-mini","service_tiers":[{"id":"priority","name":"Fast"}]}
]}
JSONEOF
OUTPUT=$(PATH="$FAKE_DIR:$PATH" bash "$HELPER" 2>/dev/null)
EXPECTED=$'gpt-8-mini
gpt-9-test'
if [[ "$OUTPUT" == "$EXPECTED" ]]; then pass; else fail "got: '$OUTPUT'"; fi

test_case "no slug anywhere: falls back to id/name extraction"
cat > "$FAKE_MODELS_JSON" <<'JSONEOF'
[{"id":"old-model-a","name":"Old A"},{"id":"old-model-b"}]
JSONEOF
OUTPUT=$(PATH="$FAKE_DIR:$PATH" bash "$HELPER" 2>/dev/null)
EXPECTED=$'Old A
old-model-a
old-model-b'
if [[ "$OUTPUT" == "$EXPECTED" ]]; then pass; else fail "got: '$OUTPUT'"; fi

test_case "no names at all: prints raw JSON"
printf '{"unrelated": 1}
' > "$FAKE_MODELS_JSON"
OUTPUT=$(PATH="$FAKE_DIR:$PATH" bash "$HELPER" 2>/dev/null)
CODE=$?
if [[ $CODE -eq 0 && "$OUTPUT" == *'"unrelated"'* ]]; then pass; else fail "exit=$CODE got: '$OUTPUT'"; fi

echo ""
echo "=== Results ==="
echo "Passed: $PASSED / $TOTAL"
if [[ $FAILED -gt 0 ]]; then
    echo "Failed: $FAILED"
    exit 1
fi
exit 0
