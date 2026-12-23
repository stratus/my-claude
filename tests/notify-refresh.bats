#!/usr/bin/env bats
# Tests for scripts/notify-refresh.sh. gh is stubbed on PATH and records its
# arguments, so no issue is opened.

SCRIPT="$BATS_TEST_DIRNAME/../scripts/notify-refresh.sh"

setup() {
    STUBS="$BATS_TEST_TMPDIR/bin"; mkdir -p "$STUBS"
    export OUT="$BATS_TEST_TMPDIR"
    cat > "$STUBS/gh" <<'STUB'
#!/bin/sh
for arg; do
    case "$arg" in
        title=*) printf '%s' "${arg#title=}" > "$OUT/title" ;;
        body=*) printf '%s' "${arg#body=}" > "$OUT/body" ;;
        *) printf '%s\n' "$arg" >> "$OUT/args" ;;
    esac
done
exit "${GH_RC:-0}"
STUB
    chmod +x "$STUBS/gh"
    export PATH="$STUBS:$PATH"
    export GITHUB_EVENT_NAME=push GITHUB_REPOSITORY=someone/repo GITHUB_REPOSITORY_OWNER=someone
    export GITHUB_SERVER_URL=https://github.com GITHUB_RUN_ID=42
    export COMPARE_URL=https://github.com/someone/repo/compare/a...b
    export COMMIT_MESSAGE=$'Config refresh 2027-01\n\n- one change\n\nFor the owner:\n- a question'
    export RESULTS="success success success"
}

@test "success: assigns and mentions the owner, with message and links" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$OUT/title")" = "Config refresh 2027-01: CI passed" ]
    grep -qx 'repos/someone/repo/issues' "$OUT/args"
    grep -qx 'assignees\[\]=someone' "$OUT/args"
    grep -q '^@someone ' "$OUT/body"
    grep -qF "$COMPARE_URL" "$OUT/body"
    grep -qF 'https://github.com/someone/repo/actions/runs/42' "$OUT/body"
    grep -qx '    - a question' "$OUT/body"
    grep -q 'You can close it' "$OUT/body"
}

@test "one failed job makes the title say FAILED" {
    RESULTS="success failure cancelled" run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$OUT/title")" = "Config refresh 2027-01: CI FAILED" ]
}

@test "cancelled, skipped or missing results never count as passed" {
    RESULTS="success cancelled skipped" run "$SCRIPT"
    [ "$(cat "$OUT/title")" = "Config refresh 2027-01: CI did not finish" ]
    RESULTS="" run "$SCRIPT"
    [ "$(cat "$OUT/title")" = "Config refresh 2027-01: CI result unknown" ]
}

@test "quotes, backticks and substitutions stay text inside the code block" {
    cd "$BATS_TEST_TMPDIR"
    line='"q" '\''s'\'' `touch pwned` $(touch pwned) @stranger'
    COMMIT_MESSAGE="Config refresh 2027-01 $line"$'\n\n```\n'"$line"$'\r@stranger' run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e pwned ]
    [ "$(cat "$OUT/title")" = "Config refresh 2027-01 $line: CI passed" ]
    grep -qxF "    $line@stranger" "$OUT/body"
    # Counts, because bats ignores a failing `! cmd` that is not the last line.
    [ "$(grep -v '^    ' "$OUT/body" | grep -c '@stranger')" -eq 0 ]
    [ "$(grep -c $'\r' "$OUT/body")" -eq 0 ]
}

@test "a very long message is cut to fit GitHub's limits" {
    long=$(printf 'x%.0s' $(seq 70000))
    COMMIT_MESSAGE="Config refresh $long" run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(wc -c < "$OUT/title")" -le 256 ]
    [ "$(wc -c < "$OUT/body")" -le 65536 ]
    grep -q 'You can close it' "$OUT/body"
}

@test "a manual run is labelled as a test and needs no push data" {
    unset COMMIT_MESSAGE COMPARE_URL
    GITHUB_EVENT_NAME=workflow_dispatch run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$OUT/title")" = "[TEST] Config refresh notification: CI passed" ]
    grep -q 'Nothing was pushed' "$OUT/body"
}

@test "a failed API call fails the job" {
    GH_RC=1 run "$SCRIPT"
    [ "$status" -ne 0 ]
}
