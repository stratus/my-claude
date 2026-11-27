#!/usr/bin/env bats
# Tests for the read-shunt layer:
#   hooks/pretooluse-read-shunt.sh  — PreToolUse/Read: blocks unranged reads of
#                                     files larger than SHUNT_MIN_LINES (350)
#   hooks/pretooluse-bash.sh        — the un-piped cat/bat/more/less nudge that
#                                     runs before the read-only fast-path
#
# Contract under test:
#   Read hook stdin:  {"tool_input": {"file_path": "...", "limit": N, "offset": N}}
#   Bash hook stdin:  {"tool_input": {"command": "<bash command>"}}
#   exit 0: allow    exit 2: block (guidance on stderr)
#   CLAUDE_READ_SHUNT=0 disables both; SHUNT_MIN_LINES overrides the threshold.

READ_HOOK="$BATS_TEST_DIRNAME/../hooks/pretooluse-read-shunt.sh"
BASH_HOOK="$BATS_TEST_DIRNAME/../hooks/pretooluse-bash.sh"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME/.claude/review-markers"
    unset CLAUDE_READ_SHUNT || true
    unset SHUNT_MIN_LINES || true
    unset CLAUDE_CONFIG_DIR || true
    BIG="$BATS_TEST_TMPDIR/big.txt"
    SMALL="$BATS_TEST_TMPDIR/small.txt"
    seq 500 > "$BIG"
    seq 20 > "$SMALL"
}

run_read_hook() {
    printf '%s' "$1" | bash "$READ_HOOK"
}

run_bash_hook() {
    printf '{"tool_input": {"command": %s}}' \
        "$(printf '%s' "$1" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')" \
        | bash "$BASH_HOOK"
}

# --- Read hook -------------------------------------------------------------

@test "read hook blocks unranged read of a big file" {
    run run_read_hook "{\"tool_input\": {\"file_path\": \"$BIG\"}}"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Large read intercepted"* ]]
    [[ "$output" == *"/bulk-read"* ]]
}

@test "read hook allows read with limit" {
    run run_read_hook "{\"tool_input\": {\"file_path\": \"$BIG\", \"limit\": 50}}"
    [ "$status" -eq 0 ]
}

@test "read hook allows read with offset 0 (falsy-value trap)" {
    run run_read_hook "{\"tool_input\": {\"file_path\": \"$BIG\", \"offset\": 0}}"
    [ "$status" -eq 0 ]
}

@test "read hook allows small file" {
    run run_read_hook "{\"tool_input\": {\"file_path\": \"$SMALL\"}}"
    [ "$status" -eq 0 ]
}

@test "read hook allows missing file (Read reports its own error)" {
    run run_read_hook "{\"tool_input\": {\"file_path\": \"$BATS_TEST_TMPDIR/nope.txt\"}}"
    [ "$status" -eq 0 ]
}

@test "read hook allows binary extensions regardless of size" {
    cp "$BIG" "$BATS_TEST_TMPDIR/image.png"
    run run_read_hook "{\"tool_input\": {\"file_path\": \"$BATS_TEST_TMPDIR/image.png\"}}"
    [ "$status" -eq 0 ]
}

@test "read hook kill-switch CLAUDE_READ_SHUNT=0" {
    CLAUDE_READ_SHUNT=0 run run_read_hook "{\"tool_input\": {\"file_path\": \"$BIG\"}}"
    [ "$status" -eq 0 ]
}

@test "read hook honors SHUNT_MIN_LINES override" {
    SHUNT_MIN_LINES=10 run run_read_hook "{\"tool_input\": {\"file_path\": \"$SMALL\"}}"
    [ "$status" -eq 2 ]
    SHUNT_MIN_LINES=1000 run run_read_hook "{\"tool_input\": {\"file_path\": \"$BIG\"}}"
    [ "$status" -eq 0 ]
}

@test "read hook allows empty tool_input" {
    run run_read_hook '{"tool_input": {}}'
    [ "$status" -eq 0 ]
}

@test "read hook fails open on non-JSON stdin (no raw jq error)" {
    run run_read_hook 'not json at all'
    [ "$status" -eq 0 ]
    [[ "$output" != *"jq: error"* ]]
}

@test "read hook fails open on wrong-typed file_path" {
    run run_read_hook '{"tool_input": {"file_path": 123}}'
    [ "$status" -eq 0 ]
    run run_read_hook '{"tool_input": {"file_path": {"a": 1}}}'
    [ "$status" -eq 0 ]
}

@test "read hook exempts uppercase binary extensions" {
    cp "$BIG" "$BATS_TEST_TMPDIR/IMAGE.PNG"
    run run_read_hook "{\"tool_input\": {\"file_path\": \"$BATS_TEST_TMPDIR/IMAGE.PNG\"}}"
    [ "$status" -eq 0 ]
}

# --- Bash hook cat nudge ---------------------------------------------------

@test "bash hook blocks un-piped cat of a big file" {
    run run_bash_hook "cat $BIG"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Large read intercepted"* ]]
}

@test "bash hook allows piped cat of a big file" {
    run run_bash_hook "cat $BIG | grep -c 42"
    [ "$status" -eq 0 ]
}

@test "bash hook allows un-piped cat of a small file" {
    run run_bash_hook "cat $SMALL"
    [ "$status" -eq 0 ]
}

@test "bash hook sums multiple cat args over the threshold" {
    seq 200 > "$BATS_TEST_TMPDIR/a.txt"
    seq 200 > "$BATS_TEST_TMPDIR/b.txt"
    run run_bash_hook "cat $BATS_TEST_TMPDIR/a.txt $BATS_TEST_TMPDIR/b.txt"
    [ "$status" -eq 2 ]
}

@test "bash hook cat nudge kill-switch CLAUDE_READ_SHUNT=0" {
    CLAUDE_READ_SHUNT=0 run run_bash_hook "cat $BIG"
    [ "$status" -eq 0 ]
}

@test "bash hook still blocks dangerous patterns with shunt disabled" {
    CLAUDE_READ_SHUNT=0 run run_bash_hook "rm -rf /"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Destructive rm"* ]]
}

@test "bash hook big .env read gets Phase A's security message, not the nudge" {
    seq 500 > "$BATS_TEST_TMPDIR/big.env"
    run run_bash_hook "cat $BATS_TEST_TMPDIR/big.env"
    [ "$status" -eq 2 ]
    [[ "$output" == *".env"* ]]
    [[ "$output" != *"Large read intercepted"* ]]
}
