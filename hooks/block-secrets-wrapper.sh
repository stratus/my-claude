#!/usr/bin/env bash
# =============================================================================
# PreToolUse Hook: Block-Secrets Fast-Path Wrapper
# =============================================================================
#
# Wraps block-secrets.py so the Python interpreter (~30-80ms cold start) is
# only invoked when the target file path looks plausibly sensitive. Most
# Edit/Write operations target ordinary code files in non-sensitive
# directories — those exit immediately with no Python startup cost.
#
# Detection rule: extract file_path with a cheap grep (avoiding `jq`),
# match it against a coarse OR-of-suspicious-patterns. Any match hands off
# to block-secrets.py for the authoritative decision (which still applies
# the SAFE_FILENAMES allowlist for .env.example, .env.template, etc.).
#
# Behavior is preserved exactly: every file Python would have blocked is
# still blocked, every file Python would have allowed is still allowed.
# Only the latency of the "obviously safe" path changes.
#
# Exit codes:
#   0 = Allow operation
#   2 = Block operation (Python emits the error message)
# =============================================================================

set -euo pipefail

# Config dir resolved at runtime so a copy under another CLAUDE_CONFIG_DIR works.
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"

INPUT=$(cat)

# Cheap JSON extract — one output line per "file_path" key, with its value when
# that is a string on the same line. The value is trusted only if there is
# exactly one key and no backslash (an escape such as \" or \u002e means the raw
# text is not the real path). Everything else leaves FILE_PATH empty.
# `|| true`: grep exits 1 on no match, which must reach the fallback below.
MATCH=$(printf '%s' "$INPUT" \
    | grep -oE '"file_path"([[:space:]]*:[[:space:]]*"[^"]*")?' || true)
FILE_PATH=""
case "$MATCH" in
    *$'\n'*|*\\*) ;;
    '"file_path"'*:*'"')  # shortest-match strips only: `##*` is quadratic on a huge path
        FILE_PATH="${MATCH#*:}"; FILE_PATH="${FILE_PATH#*\"}"; FILE_PATH="${FILE_PATH%\"}" ;;
esac

# No path parsed with certainty — let Python handle whatever this is (it has its
# own fail-open error handling and may fall back on tool_input.path / .filename).
if [[ -z "$FILE_PATH" ]]; then
    exec python3 "$CLAUDE_DIR/hooks/block-secrets.py" <<< "$INPUT"
fi

# Match without regard to case, as macOS file systems do (.SSH is .ssh).
shopt -s nocasematch

# Sensitive-extension shortlist — any of these need Python's full check.
case "$FILE_PATH" in
    *.pem|*.key|*.p12|*.pfx|*.jks|*.keystore|*.crt|*.cer)
        exec python3 "$CLAUDE_DIR/hooks/block-secrets.py" <<< "$INPUT"
        ;;
esac

# Sensitive-name / sensitive-directory patterns. Anything that hints at
# secrets or credentials hands off — Python decides definitively, including
# allow-listing .env.example, .env.template, .env.sample, .env.schema.
case "$FILE_PATH" in
    *.env|*.env.*|*/.env|*/.env.*|\
    *secret*|*credential*|\
    *id_rsa*|*id_ed25519*|*id_ecdsa*|*id_dsa*|\
    *known_hosts*|*authorized_keys*|\
    *.npmrc|*.pypirc|*.yarnrc|\
    */.aws/*|*/.ssh/*|*/.azure/*|*/.docker/config.json|\
    *.gitconfig|*/.git/config|*.git-credentials|\
    *.pgpass|*.my.cnf|*.mongorc.js|\
    */service-account.json|*/service_account.json|*/gcloud/credentials.db)
        exec python3 "$CLAUDE_DIR/hooks/block-secrets.py" <<< "$INPUT"
        ;;
esac

# Obviously safe — exit fast, no Python startup.
exit 0
