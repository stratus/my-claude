#!/usr/bin/env bats
# Tests for hooks/notify.sh. The notifier is stubbed on PATH, so no real
# notification fires; the stub records the message it was given.

HOOK="$BATS_TEST_DIRNAME/../hooks/notify.sh"

setup() {
    STUBS="$BATS_TEST_TMPDIR/bin"; mkdir -p "$STUBS"
    export OUT="$BATS_TEST_TMPDIR/message"
    # macOS passes the message as $MSG; notify-send gets it as the 2nd argument.
    printf '#!/bin/sh\nprintf "%%s" "$MSG" > "$OUT"\n' > "$STUBS/osascript"
    printf '#!/bin/sh\nprintf "%%s" "$2" > "$OUT"\n' > "$STUBS/notify-send"
    chmod +x "$STUBS/osascript" "$STUBS/notify-send"
    export PATH="$STUBS:$PATH"
}

notify() { printf '%s' "$1" | "$HOOK"; }

@test "sends the payload's message field" {
    run notify '{"hook_event_name":"Notification","message":"Claude needs your permission","notification_type":"permission_prompt"}'
    [ "$status" -eq 0 ]
    [ "$(cat "$OUT")" = "Claude needs your permission" ]
}

@test "falls back to a default when message is absent" {
    run notify '{"hook_event_name":"Notification"}'
    [ "$status" -eq 0 ]
    [ "$(cat "$OUT")" = "Claude needs your attention" ]
}

@test "truncates long messages to 100 characters" {
    long=$(printf 'a%.0s' $(seq 150))
    run notify "{\"message\":\"$long\"}"
    [ "$status" -eq 0 ]
    [ "$(cat "$OUT")" = "${long:0:100}..." ]
}

@test "treats shell syntax in the message as text" {
    run notify '{"message":"$(touch pwned) `id`"}'
    [ "$status" -eq 0 ]
    [ "$(cat "$OUT")" = '$(touch pwned) `id`' ]
}
