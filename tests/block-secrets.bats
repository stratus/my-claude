#!/usr/bin/env bats
# Tests for hooks/block-secrets-wrapper.sh, run with the real block-secrets.py.
#
# Contract under test:
#   stdin:  {"tool_input": {"file_path": "..."}}
#   exit 0: allow    exit 2: block. Any other exit also blocks the tool call in
#   Claude Code (onFailure "block"), so valid input must never produce one.

HOOKS="$BATS_TEST_DIRNAME/../hooks"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    export CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/cfg"
    mkdir -p "$HOME" "$CLAUDE_CONFIG_DIR"
    cp -R "$HOOKS" "$CLAUDE_CONFIG_DIR/hooks"
}

wrapper() {
    printf '%s' "$1" | bash "$HOOKS/block-secrets-wrapper.sh"
}

# Replace the checker with one that reveals it was called.
stub_checker() {
    printf 'print("python ran")\n' > "$CLAUDE_CONFIG_DIR/hooks/block-secrets.py"
}

@test "ordinary path is allowed without starting Python" {
    stub_checker
    run wrapper '{"tool_input":{"file_path":"/repo/src/app.py","content":"x"}}'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "content that quotes a file_path key stays on the fast path" {
    stub_checker
    run wrapper '{"tool_input":{"file_path":"/repo/a.md","content":"{\"file_path\": \"/x/.env\"}"}}'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "sensitive path is blocked, example file is allowed" {
    run wrapper '{"tool_input":{"file_path":"/repo/.env"}}'
    [ "$status" -eq 2 ]
    run wrapper '{"tool_input":{"file_path":"/repo/.env.example"}}'
    [ "$status" -eq 0 ]
}

@test "escaped quote in file_path does not hide a secret path" {
    run wrapper '{"tool_input":{"file_path":"/x/we\"ird/.env"}}'
    [ "$status" -eq 2 ]
    run wrapper '{"tool_input":{"file_path":"/x/we\"ird/app.py"}}'
    [ "$status" -eq 0 ]
}

@test "unicode escape in file_path does not hide a secret path" {
    run wrapper '{"tool_input":{"file_path":"/x/\u002eenv"}}'
    [ "$status" -eq 2 ]
}

@test "repeated file_path key is decided by Python" {
    run wrapper '{"tool_input":{"file_path":"/x/a.py","file_path":"/x/.env"}}'
    [ "$status" -eq 2 ]
}

@test "missing file_path reaches the Python fallback" {
    run wrapper '{"tool_input":{"path":"/x/.env"}}'
    [ "$status" -eq 2 ]
    run wrapper '{"tool_input":{"path":"/x/app.py"}}'
    [ "$status" -eq 0 ]
}

@test "input without a usable path exits 0" {
    for json in '{}' '{"tool_input":{}}' '{"tool_input":{"file_path":""}}' \
        '{"tool_input":{"file_path":5}}' '{"tool_input":{"file_path":null}}'; do
        run wrapper "$json"
        echo "$json -> $status"
        [ "$status" -eq 0 ]
    done
}

@test "file_path value on its own line is still checked" {
    run wrapper '{"tool_input":{"file_path":
"/x/.env"}}'
    [ "$status" -eq 2 ]
}

@test "sensitive paths are matched regardless of case" {
    for path in /x/.SSH/config /x/.Ssh/config /x/.AWS/config /x/a.Pem /x/a.kEy /x/a.P12 /x/SeCrEtS/a.txt; do
        run wrapper '{"tool_input":{"file_path":"'"$path"'"}}'
        echo "$path -> $status"
        [ "$status" -eq 2 ]
    done
}

@test "case-insensitive match works under the system bash too" {
    [ -x /bin/bash ] || skip "no /bin/bash"
    run /bin/bash "$HOOKS/block-secrets-wrapper.sh" <<< '{"tool_input":{"file_path":"/x/.SSH/config"}}'
    [ "$status" -eq 2 ]
    run /bin/bash "$HOOKS/block-secrets-wrapper.sh" <<< '{"tool_input":{"file_path":"/x/App.PY"}}'
    [ "$status" -eq 0 ]
}

@test "very long path is decided quickly" {
    local long
    long="$(seq -s/ 100000 185000)"
    SECONDS=0
    run wrapper '{"tool_input":{"file_path":"/x/'"$long"'/app.py"}}'
    [ "$status" -eq 0 ]
    run wrapper '{"tool_input":{"file_path":"/x/'"$long"'/.env"}}'
    [ "$status" -eq 2 ]
    [ "$SECONDS" -lt 20 ] # the hook timeout is 10s per call
}
