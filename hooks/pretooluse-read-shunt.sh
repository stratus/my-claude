#!/usr/bin/env bash
# =============================================================================
# PreToolUse Hook: Read shunt (bulk-read delegation nudge)
# =============================================================================
#
# Spotify-pattern token saver (engineering.atspotify.com, "Portal cut my
# Claude Code token usage by 90%"): unranged Read calls on large files pull
# thousands of lines into the main model's context, where they are re-sent
# with every subsequent request. This hook blocks an unranged Read of a file
# larger than SHUNT_MIN_LINES and tells Claude to either read a targeted
# range or delegate to a haiku subagent via the /bulk-read skill.
#
# Allowed through untouched:
#   - ranged reads (any `limit` or `offset` in the tool input)
#   - files at or under the threshold
#   - missing paths (let Read produce its own error)
#   - binary/media formats (images, PDFs, archives — line counts are
#     meaningless and Read handles them specially)
#   - kill-switch: CLAUDE_READ_SHUNT=0
#
# Exit codes:
#   0 = Allow read
#   2 = Block read (stderr fed back to Claude with delegation guidance)
# =============================================================================

set -euo pipefail

if [[ "${CLAUDE_READ_SHUNT:-1}" == "0" ]]; then
    exit 0
fi

INPUT=$(cat)

# One jq pass: "R<tab>path" when the read is ranged (limit or offset present,
# offset 0 included — 0 is truthy in jq), "U<tab>path" when unranged. The
# split below takes everything after the FIRST tab, so tabs later in a path
# survive; an absent or wrong-typed path yields an empty string. On any jq
# failure (non-JSON stdin) fail OPEN deliberately — this is a token saver,
# not a security gate, and other exit codes surface as raw errors.
PARSED=$(echo "$INPUT" | jq -r '(if ((.tool_input.limit? // null) != null or (.tool_input.offset? // null) != null) then "R" else "U" end) + "\t" + ((.tool_input.file_path // "") | if type == "string" then . else "" end)' 2>/dev/null) || exit 0
RANGE_FLAG="${PARSED%%$'\t'*}"
FILE_PATH="${PARSED#*$'\t'}"

# Ranged read → already targeted, allow.
if [[ "$RANGE_FLAG" == "R" ]]; then
    exit 0
fi

# No path, or not a regular file → let Read handle it.
if [[ -z "$FILE_PATH" || ! -f "$FILE_PATH" ]]; then
    exit 0
fi

# Binary/media formats: line counts are meaningless and Read renders them
# specially (images, PDFs, notebooks). Never shunt these. Extension is
# lowercased so BIG.PNG is exempt like big.png.
FILE_EXT=$(printf '%s' "${FILE_PATH##*.}" | tr '[:upper:]' '[:lower:]')
case "$FILE_EXT" in
    png|jpg|jpeg|gif|webp|bmp|ico|svg|pdf|ipynb|zip|gz|tar|tgz|bz2|xz|7z|jar|war|so|dylib|bin|exe|woff|woff2|ttf|otf|mp3|mp4|mov|avi|webm)
        exit 0
        ;;
esac

SHUNT_MIN_LINES="${SHUNT_MIN_LINES:-350}"

LINE_COUNT=$(wc -l < "$FILE_PATH" 2>/dev/null | tr -d '[:space:]' || echo 0)
[[ "$LINE_COUNT" =~ ^[0-9]+$ ]] || LINE_COUNT=0

if [[ "$LINE_COUNT" -le "$SHUNT_MIN_LINES" ]]; then
    exit 0
fi

# Strip control chars and truncate before reflecting the path into
# model-visible stderr — a hostile filename must not smuggle text.
SAFE_PATH=$(printf '%s' "$FILE_PATH" | tr -d '[:cntrl:]' | cut -c1-200)
echo "📏 Large read intercepted: $SAFE_PATH is $LINE_COUNT lines (threshold: $SHUNT_MIN_LINES)." >&2
echo "An unranged read would pin all $LINE_COUNT lines in context for the rest of the session. Instead:" >&2
echo "  1. If you need a specific section: re-run Read with offset/limit for just that range (Grep first to locate it)." >&2
echo "  2. If you need an overview or are scanning several files: use the /bulk-read skill — a haiku subagent reads them and returns structured bullets with exact line numbers." >&2
echo "  3. If you genuinely need the full file in context (e.g. you are about to rewrite it wholesale): re-run Read with an explicit offset of 1." >&2
echo "(Kill-switch for this session: CLAUDE_READ_SHUNT=0)" >&2
exit 2
