#!/usr/bin/env bash
# =============================================================================
# PreToolUse Hook: Combined Bash gate
# =============================================================================
#
# Single-process replacement for the formerly separate
#   block-dangerous-commands.sh + pre-commit-gate.sh
# pair. Both scripts ran on every Bash invocation and each independently
# paid bash startup + cat-stdin + jq-parse. Merging into one hook saves
# ~30-80ms per Bash call.
#
# Behavior is preserved exactly:
#   Phase A — block dangerous Bash patterns (rm -rf /, force push to main,
#             curl|sh, dd to disk device, etc.).
#   Phase B — when the command is `git commit`, enforce the 5 quality gates
#             (code review, security review, tests, coverage, docs) plus
#             stale CUJ/AD detection.
#
# Phase A ignores the arguments and message of a leading `git commit`: they
# are text being stored in a commit object, not code being executed. Whatever
# is chained after it is scanned, and so is the whole command when the end of
# the commit cannot be told for sure.
#
# Exit codes:
#   0 = Allow command
#   2 = Block command (stderr fed back to Claude)
# =============================================================================

set -euo pipefail

# Config dir resolved at runtime so a copy under another CLAUDE_CONFIG_DIR works.
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
# Resolved before anything changes directory, so a relative invocation works.
HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# -----------------------------------------------------------------------------
# Shared parse — done once for both phases.
# -----------------------------------------------------------------------------
INPUT=$(cat)
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // empty')

if [[ -z "$COMMAND" ]]; then
    exit 0
fi

# cmd_matches <grep options> <pattern> — does any line of MATCH_TEXT match?
# MATCH_TEXT is COMMAND, except during Phase A of a leading `git commit`.
# Only grep's own status counts: `grep -q` exits at the first match, and on a
# large command the writer then dies of SIGPIPE, which `pipefail` would report
# as "no match". Not a here-string: if its temp file cannot be written, bash
# returns 1, which is also "no match". A grep error blocks the command.
MATCH_TEXT="$COMMAND"
cmd_matches() {
    local rc=0
    printf '%s\n' "$MATCH_TEXT" 2>/dev/null | grep -q "$@" || rc=${PIPESTATUS[1]}
    if [[ "$rc" -gt 1 ]]; then
        echo "🛑 BLOCKED: Bash guard could not scan the command (grep exit $rc)" >&2
        exit 2
    fi
    return "$rc"
}

# True when the command is one line with no separator, redirect, substitution or
# subshell, so its first word tells what runs. Quotes are not parsed: a quoted
# `;` also says no, which only costs the full scan.
SIMPLE_COMMAND=true
case "$COMMAND" in
    *[$'\n\r;&|<>()`']*|*'${'*) SIMPLE_COMMAND=false ;;
esac

# Commit detection. git global options may sit between `git` and `commit`
# (`git -C "dir with space" commit`, `git -c k=v commit`, `git --no-pager
# commit`), quoted or not; missing any of them would skip the gate entirely.
GIT_PIECE="([^[:space:]\"';&|\\\\]|\\\\.|\"([^\"\\\\]|\\\\.)*\"|'[^']*')"
GIT_ARG="(${GIT_PIECE}+)"  # one shell word
GIT_Q="[\"'\\\\]*"
GIT_LONG_OPT="(--|\"--([^\"\\\\]|\\\\.)*\"|'--[^']*')${GIT_PIECE}*"
GIT_GLOBAL_OPTS="([[:space:]]+(${GIT_Q}-${GIT_Q}[Cc]${GIT_Q}[[:space:]]+${GIT_ARG}|${GIT_LONG_OPT}([[:space:]]+${GIT_ARG})?|${GIT_Q}-${GIT_Q}[pP]${GIT_Q}))*"
RE_COMMIT="(^|[^A-Za-z0-9_.-])git(${GIT_GLOBAL_OPTS})[[:space:]]+commit([[:space:]]|$)"
RE_PRIMARY_COMMIT="^[[:space:]]*(sudo[[:space:]]+)?git${GIT_GLOBAL_OPTS}[[:space:]]+commit([[:space:]]|$)"

# Does the command contain a git commit anywhere (gate trigger for Phase B)?
IS_GIT_COMMIT=false
GIT_COMMIT_OPTS=""
if [[ "$COMMAND" =~ $RE_COMMIT ]]; then
    IS_GIT_COMMIT=true
    GIT_COMMIT_OPTS="${BASH_REMATCH[2]}"
fi

# -----------------------------------------------------------------------------
# Read-shunt nudge — an un-piped `cat`/`bat`/`more`/`less` of a large file
# dumps every line into context, the same cost as an unranged Read (see
# pretooluse-read-shunt.sh). Piped or redirected invocations pass untouched:
# they are targeted reads or writes. This MUST run before the fast-path
# below, which would otherwise exit 0 on any `cat ...`.
# -----------------------------------------------------------------------------
if [[ "${CLAUDE_READ_SHUNT:-1}" != "0" ]] \
   && cmd_matches -E '^[[:space:]]*(cat|bat|more|less)[[:space:]]' \
   && ! cmd_matches -E '[|<>&;]' \
   && ! cmd_matches -E '(cat|less|head|tail|more|bat)\s+.*\.env(rc)?([^a-zA-Z0-9]|$)'; then
    # (The .env exclusion lets Phase A's secret-read block fire with its
    # security message instead of a misleading "too many lines" nudge.)
    SHUNT_MIN_LINES="${SHUNT_MIN_LINES:-350}"
    SHUNT_TOTAL_LINES=0
    set -f  # no pathname expansion while word-splitting the command
    for shunt_arg in $COMMAND; do
        case "$shunt_arg" in
            cat|bat|more|less|-*) continue ;;
        esac
        shunt_arg="${shunt_arg%\"}"; shunt_arg="${shunt_arg#\"}"
        shunt_arg="${shunt_arg%\'}"; shunt_arg="${shunt_arg#\'}"
        if [[ -f "$shunt_arg" ]]; then
            shunt_n=$(wc -l < "$shunt_arg" 2>/dev/null | tr -d '[:space:]') || shunt_n=0
            [[ "$shunt_n" =~ ^[0-9]+$ ]] && SHUNT_TOTAL_LINES=$((SHUNT_TOTAL_LINES + shunt_n))
        fi
    done
    set +f
    if [[ "$SHUNT_TOTAL_LINES" -gt "$SHUNT_MIN_LINES" ]]; then
        echo "📏 Large read intercepted: this command would dump $SHUNT_TOTAL_LINES lines into context (threshold: $SHUNT_MIN_LINES)." >&2
        echo "  1. Need a specific section? Pipe through grep/sed for the range you need — filtered invocations pass this check." >&2
        echo "  2. Need an overview or several files? Use the /bulk-read skill — a haiku subagent reads them and returns structured bullets." >&2
        echo "(Kill-switch for this session: CLAUDE_READ_SHUNT=0)" >&2
        exit 2
    fi
fi

# -----------------------------------------------------------------------------
# Fast-path — a single simple read-only command exits immediately without
# paying the cost of Phase A's regex sweep. Compound and multi-line commands
# never qualify: only their first word is known to be read-only. Neither do
# listed commands that can run or delete things themselves (`env <command>`,
# `find -exec`/`-delete`/`-fprint`). Saves ~10-30ms per qualifying call.
# Read-only git subcommands are enumerated explicitly — never blacklist,
# because adding a new write subcommand to git in the future must NOT be
# silently auto-allowed by this hook.
#
# SAFETY GATE: skip the fast-path if the command text references a sensitive
# path/extension. Phase A blocks `cat .env`, `find . -name *.pem`, etc., and
# the fast-path must NOT silently bypass those checks. Pattern intentionally
# kept tight so it only triggers on actual secret-shaped strings — false
# positives just mean we pay Phase A's ~10-30ms, which is harmless.
# -----------------------------------------------------------------------------
RE_SELF_ACTING='^[[:space:]]*(env[[:space:]]+[^[:space:]]|find[[:space:]].*-(exec|ok|delete|fprint|fls))'
if [[ "$IS_GIT_COMMIT" == "false" && "$SIMPLE_COMMAND" == "true" && ! "$COMMAND" =~ $RE_SELF_ACTING ]] \
   && ! cmd_matches -iE '(\.env([^a-zA-Z0-9]|$)|\.pem([^a-zA-Z0-9]|$)|\.key([^a-zA-Z0-9]|$)|secrets?[^a-zA-Z0-9]|credential|token|password|\.ssh[/[:space:]]|id_rsa|id_ed25519)'; then
    if cmd_matches -E '^[[:space:]]*(ls|cat|echo|pwd|head|tail|grep|find|wc|which|diff|stat|du|cd|tree|file|env|whoami|date|hostname|uptime|uname|printenv|true|false)([[:space:]]|$)'; then
        exit 0
    fi
    if cmd_matches -E '^[[:space:]]*git[[:space:]]+(status|diff|log|show|blame|branch|rev-parse|ls-files|worktree[[:space:]]+list|stash[[:space:]]+list|stash[[:space:]]+show|remote([[:space:]]+-v)?|tag([[:space:]]+-l)?|config[[:space:]]+--get|config[[:space:]]+--list)([[:space:]]|$)'; then
        exit 0
    fi
fi

# When the command starts with `git commit`, Phase A must not read the commit's
# arguments and message. This awk program gets the text after the word `commit`
# and prints what follows the commit's own arguments: the rest of that line from
# the first unquoted separator, then whatever comes after a heredoc message. It
# exits non-zero on anything that could run code or that it does not understand
# (substitutions, subshells, comments, unbalanced quotes, a second heredoc); the
# caller then scans the whole command. Keep it that strict. In particular do not
# accept "$(cat <<'EOF' ... EOF)": bash 3.2 ends that substitution at the first
# unbalanced `)` in the message and runs backticks after it.
# In the regexes \047 is a single quote. RS is a byte no real command contains,
# so the text is one record.
# shellcheck disable=SC2016
AFTER_COMMIT_AWK='
function after_dquote(t) {   # t starts after the opening quote
    if (match(t, /^([^"\\$`]|\\(.|\n)|\$[A-Za-z0-9_ .,;:)\047\n])+/)) t = substr(t, RLENGTH + 1)
    if (!match(t, /^\$?"/)) exit 1
    return substr(t, RLENGTH + 1)
}
function after_heredoc(t, op,   dash, delim, end) {   # t starts at the first body line
    dash = (op ~ /^<<-/)
    delim = op
    gsub(/[^A-Za-z0-9_]/, "", delim)
    t = "\n" t
    if (!match(t, "\n" (dash ? "\t*" : "") delim)) exit 1
    end = RSTART + RLENGTH
    # The shell may end the body on a longer line too, such as `EOF)`.
    if (end <= length(t) && substr(t, end, 1) != "\n") exit 1
    # Without quotes around the delimiter, the shell expands the body.
    if (op !~ /[\047"]/ && substr(t, 1, RSTART) ~ /`|\$[({[]|\\\n/) exit 1
    return substr(t, end)
}
BEGIN { RS = "\001" }
NR > 1 { exit 1 }
{
    s = $0
    op = ""
    while (s != "") {
        if (++steps > 2000) exit 1
        if (match(s, /^([^\n;&|()<#"`$\\\047]|\\(.|\n)|>&[0-9])+/)) { s = substr(s, RLENGTH + 1); continue }
        if (s ~ /^[\n;&|]/) break
        if (s ~ /^"/) { s = after_dquote(substr(s, 2)); continue }
        if (match(s, /^\047[^\047]*\047/) || match(s, /^\$\047([^\047\\]|\\(.|\n))*\047/) ||
            match(s, /^\$[A-Za-z0-9_]/) || match(s, /^<<</)) { s = substr(s, RLENGTH + 1); continue }
        if (match(s, /^<<-?[ \t]*(\047[A-Za-z0-9_]+\047|"[A-Za-z0-9_]+"|[A-Za-z0-9_]+)/)) {
            if (op != "") exit 1
            op = substr(s, 1, RLENGTH)
            s = substr(s, RLENGTH + 1)
            if (s !~ /^[ \t\n;&|]/) exit 1
            continue
        }
        # Not `<` and a digit or dash: `<->` is a glob in zsh, so `&` ends it.
        if (s ~ /^<[^<(\\0-9-]/) { s = substr(s, 2); continue }
        exit 1
    }
    if (op != "") {
        # The body starts on the next line only if nothing is left open on this
        # one. Balanced quotes are fine; `@` keeps a `$` before them suspicious.
        if (!(nl = index(s, "\n"))) exit 1
        line = rest = substr(s, 1, nl - 1)
        gsub(/\047[^\047]*\047|"([^"\\$`]|\$[?A-Za-z0-9_])*"/, "@", rest)
        if (rest ~ /["\047\\`(<#{[]|\$([^?A-Za-z0-9_]|$)/) exit 1
        s = line after_heredoc(substr(s, nl + 1), op)
    }
    printf "%s", s
}'

# The options before `commit` stay in the scanned text, and must be plain words
# or simple quoted ones: otherwise the awk program could start inside a quote,
# a comment or a substitution that the shell opened earlier.
PLAIN_ARG='([A-Za-z0-9_./=:,@%+~-]|"[^"\\`$]*"|'"'[^']*'"')+'
RE_PLAIN_PREFIX="^[[:space:]]*(sudo +)?git( +(-[cC] +${PLAIN_ARG}|-[pP]|--[a-z-]+(=${PLAIN_ARG})?( +${PLAIN_ARG})?))* +commit$"

PHASE_A_TEXT="$COMMAND"
COMMIT_SCANNED_WHOLE=false
if [[ "$COMMAND" =~ $RE_PRIMARY_COMMIT ]]; then
    # Keep the character after `commit` out of the prefix: a newline there ends
    # the commit.
    COMMIT_PREFIX="${BASH_REMATCH[0]}"
    [[ "$COMMIT_PREFIX" != *[[:space:]] ]] || COMMIT_PREFIX="${COMMIT_PREFIX%?}"
    if [[ "$COMMIT_PREFIX" =~ $RE_PLAIN_PREFIX ]] \
       && AFTER_COMMIT="$(printf '%s' "${COMMAND:${#COMMIT_PREFIX}}" 2>/dev/null | LC_ALL=C awk "$AFTER_COMMIT_AWK" 2>/dev/null)"; then
        PHASE_A_TEXT="$COMMIT_PREFIX $AFTER_COMMIT"
    else
        COMMIT_SCANNED_WHOLE=true
    fi
fi

# Autopilot bypass eligibility — set when CLAUDE_AUTOPILOT=1 and the whole
# command is one simple `git *` invocation other than `git commit`; the allow
# covers everything in the call, so compound commands go through the normal
# permission flow. Resolved AFTER Phase A so dangerous patterns (force push to
# protected branches, etc.) still block.
AUTOPILOT_GIT_ALLOW=false
if [[ "${CLAUDE_AUTOPILOT:-0}" == "1" ]] \
   && [[ "$IS_GIT_COMMIT" == "false" && "$SIMPLE_COMMAND" == "true" ]] \
   && cmd_matches -E '^[[:space:]]*git([[:space:]]|$)'; then
    AUTOPILOT_GIT_ALLOW=true
fi

# =============================================================================
# Phase A — dangerous-command scan
# =============================================================================
MATCH_TEXT="$PHASE_A_TEXT"
if [[ "$COMMIT_SCANNED_WHOLE" == "true" ]]; then
    trap '[[ $? -ne 2 ]] || echo "Tip: if only the commit message mentions this, pass it with: git commit -F - <<'"'EOF'"'" >&2' EXIT
fi

# rm -rf with dangerous paths
if cmd_matches -E 'rm\s+(-[a-zA-Z]*r[a-zA-Z]*f|--recursive\s+--force|-rf|-fr)\s+(/|~|\.\.|\$HOME|\$\{HOME\})'; then
    echo "🛑 BLOCKED: Destructive rm command targeting root, home, or parent directory" >&2
    echo "Command: $COMMAND" >&2
    exit 2
fi

# rm -rf /* or rm -rf ~/*
if cmd_matches -E 'rm\s+(-[a-zA-Z]*r[a-zA-Z]*f|--recursive\s+--force|-rf|-fr)\s+(/\*|~/\*|/home)'; then
    echo "🛑 BLOCKED: Destructive rm command with wildcard on sensitive path" >&2
    echo "Command: $COMMAND" >&2
    exit 2
fi

# Force push to main/master
if cmd_matches -E 'git\s+push\s+.*(-f|--force)\s+.*(main|master|production|release)'; then
    echo "🛑 BLOCKED: Force push to protected branch" >&2
    echo "Command: $COMMAND" >&2
    echo "Tip: Create a PR instead of force pushing to main/master" >&2
    exit 2
fi

# chmod 777 (world-writable)
if cmd_matches -E 'chmod\s+(777|a\+rwx)'; then
    echo "⚠️ BLOCKED: Setting world-writable permissions (777)" >&2
    echo "Command: $COMMAND" >&2
    echo "Tip: Use 755 for directories, 644 for files" >&2
    exit 2
fi

# curl piped to shell — \b anchors the (ba)?sh end so we don't match shasum, shellcheck, etc.
if cmd_matches -E 'curl\s+.*\|\s*(ba)?sh\b'; then
    echo "⚠️ BLOCKED: Piping curl output directly to shell" >&2
    echo "Command: $COMMAND" >&2
    echo "Tip: Download script first, review it, then execute" >&2
    exit 2
fi

# wget piped to shell
if cmd_matches -E 'wget\s+.*\|\s*(ba)?sh\b'; then
    echo "⚠️ BLOCKED: Piping wget output directly to shell" >&2
    echo "Command: $COMMAND" >&2
    exit 2
fi

# dd writing to disk devices
if cmd_matches -E 'dd\s+.*of=/dev/(sd|hd|nvme|disk)'; then
    echo "🛑 BLOCKED: dd command writing directly to disk device" >&2
    echo "Command: $COMMAND" >&2
    exit 2
fi

# mkfs (format disk)
if cmd_matches -E 'mkfs'; then
    echo "🛑 BLOCKED: mkfs command (disk formatting)" >&2
    echo "Command: $COMMAND" >&2
    exit 2
fi

# Commands that could exfiltrate data
if cmd_matches -E '(^|[^a-zA-Z0-9_])(curl|wget|nc|netcat)\s+.*\.(env(rc)?|pem|key(store)?|secrets?)([^a-zA-Z0-9]|$)'; then
    echo "⚠️ BLOCKED: Command appears to exfiltrate sensitive files" >&2
    echo "Command: $COMMAND" >&2
    exit 2
fi

# Reading .env files via cat/less/head/tail
if cmd_matches -E '(cat|less|head|tail|more|bat)\s+.*\.env(rc)?([^a-zA-Z0-9]|$)'; then
    echo "⚠️ BLOCKED: Reading .env file via $COMMAND" >&2
    echo "Tip: Use environment variables instead of reading .env directly" >&2
    exit 2
fi

MATCH_TEXT="$COMMAND"
trap - EXIT

# Autopilot bypass — emit explicit allow decision for safe `git *` commands
# (Phase A's dangerous patterns above already vetoed force-push-to-main, etc.).
# `git commit` deliberately falls through to Phase B so the 5-gate still runs.
if [[ "$AUTOPILOT_GIT_ALLOW" == "true" ]]; then
    echo '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}'
    exit 0
fi

# =============================================================================
# Phase B — pre-commit quality gate
# =============================================================================
if [[ "$IS_GIT_COMMIT" == "false" ]]; then
    exit 0
fi

# From here on the command is a commit: any unexpected error blocks it rather
# than letting it through (a non-2 exit is a non-blocking error to Claude Code).
set -E
trap 'echo "🚧 Pre-commit gate error on line $LINENO — blocking the commit (fail closed)" >&2; exit 2' ERR

# Never let the gate run repo-configured programs: a .git/config written by the
# model could otherwise execute (fsmonitor, external diff, textconv) in this
# hook, which runs outside the Bash sandbox.
git() { command git -c core.fsmonitor=false -c core.untrackedCache=false "$@"; }

# The gate checks the repo of the hook's cwd. A commit aimed at another
# directory (`git -C <dir> commit`, or a leading `cd <dir> &&`) passes only if
# <dir> is inside that same repo; otherwise it is blocked with instructions to
# commit from the target repo, so the gate never runs git in a directory named
# by the command text.
TARGET_DIR=""
block_redirected_commit() {
    echo "🚧 Pre-commit gate: run a plain \`git commit\` from inside the repo (no --git-dir," >&2
    echo "   --work-tree or repeated -C), so the gate checks the right repo." >&2
    exit 2
}
# Walk the global options word by word, so a `-C` inside a path or a config
# value is not taken for the option. More options than anyone types: block.
RE_WORD="^[[:space:]]+${GIT_ARG}"
OPTS_LEFT="$GIT_COMMIT_OPTS"
OPT_PENDING=""  # option whose value is the next word
OPT_COUNT=0
while [[ "$OPTS_LEFT" =~ $RE_WORD ]]; do
    OPT_WORD="${BASH_REMATCH[1]}"
    OPTS_LEFT="${OPTS_LEFT:${#BASH_REMATCH[0]}}"
    OPT_COUNT=$((OPT_COUNT + 1))
    [[ "$OPT_COUNT" -le 40 ]] || block_redirected_commit
    if [[ -n "$OPT_PENDING" ]]; then
        if [[ "$OPT_PENDING" == "-C" ]]; then
            [[ -z "$TARGET_DIR" ]] || block_redirected_commit
            TARGET_DIR="$OPT_WORD"
        fi
        OPT_PENDING=""
        continue
    fi
    # Only an option-sized prefix is unquoted: `//` is slow on a huge word.
    OPT_WORD="${OPT_WORD:0:64}"
    OPT_WORD="${OPT_WORD//[\"\'\\]/}"
    case "$OPT_WORD" in
        --git-dir*|--work-tree*) block_redirected_commit ;;
        # The options that take their value as a separate word.
        -C|-c|--namespace|--config-env|--attr-source|--super-prefix) OPT_PENDING="$OPT_WORD" ;;
    esac
done
[[ -z "$OPTS_LEFT" && -z "$OPT_PENDING" ]] || block_redirected_commit
RE_CD="^[[:space:]]*cd[[:space:]]+${GIT_ARG}[[:space:]]*(&&|;)"
if [[ "$COMMAND" =~ $RE_CD ]]; then
    # With both, -C is relative to the cd target, which is not resolved here.
    [[ -z "$TARGET_DIR" ]] || block_redirected_commit
    TARGET_DIR="${BASH_REMATCH[1]}"
fi
if [[ -n "$TARGET_DIR" ]]; then
    TARGET_DIR="${TARGET_DIR#[\"\']}"; TARGET_DIR="${TARGET_DIR%[\"\']}"
    case "$TARGET_DIR" in "~"|"~/"*) TARGET_DIR="$HOME${TARGET_DIR#\~}" ;; esac
    HERE_TOP="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    HERE_REAL="$([[ -n "$HERE_TOP" ]] && cd "$HERE_TOP" 2>/dev/null && pwd -P || true)"
    TARGET_REAL="$(cd "$TARGET_DIR" 2>/dev/null && pwd -P || true)"
    if [[ -z "$HERE_REAL" || -z "$TARGET_REAL" ]] \
       || [[ "$TARGET_REAL" != "$HERE_REAL" && "$TARGET_REAL" != "$HERE_REAL"/* ]]; then
        echo "🚧 Pre-commit gate: this commit targets $TARGET_DIR, outside the current repo." >&2
        echo "   → cd to that repo first (as its own command), then run git commit there," >&2
        echo "     so the gate checks that repo's review markers." >&2
        exit 2
    fi
fi

# Don't gate --amend (rewriting an already-gated commit).
if cmd_matches -E '\-\-amend'; then
    exit 0
fi

# --allow-empty only bypasses when the commit is genuinely empty.
if cmd_matches -E '\-\-allow-empty'; then
    STAGED_LINES=$(git diff --cached --no-ext-diff --no-textconv --numstat 2>/dev/null | awk '{s+=$1+$2} END {print s+0}')
    if [[ "$STAGED_LINES" -eq 0 ]]; then
        exit 0
    fi
fi

# Bail early if not inside a git repo
if ! git rev-parse --is-inside-work-tree &>/dev/null; then
    exit 0
fi
REPO="$(git rev-parse --show-toplevel)"
cd "$REPO"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
# shellcheck source=lib/change-hash.sh
CHANGE_HASH_LIB="$HOOK_DIR/lib/change-hash.sh"
if [[ ! -r "$CHANGE_HASH_LIB" ]]; then
    echo "🚧 Pre-commit gate: $CHANGE_HASH_LIB is missing — blocking (reinstall with make install)" >&2
    exit 2
fi
# shellcheck source=lib/change-hash.sh
. "$CHANGE_HASH_LIB"
MARKER_DIR="$(change_hash_marker_dir "$REPO")"
case "$CLAUDE_DIR" in
    "$HOME"/*) MARK_BIN="~/${CLAUDE_DIR#"$HOME"/}/hooks/mark-reviewed.sh" ;;
    *)         MARK_BIN="$CLAUDE_DIR/hooks/mark-reviewed.sh" ;;
esac
MARK="$MARK_BIN --repo \"$REPO\""

SECURITY_PATTERNS='(auth|login|session|token|password|credential|crypto|encrypt|decrypt|hash|permission|role|access|middleware|security|cors|csrf|sanitiz|validat|secret|oauth|jwt|cookie|firewall)'
USER_FACING_PATTERNS='\.(tsx?|jsx?|vue|svelte|html)$|route|endpoint|controller|handler|/pages/|/views/|/components/'
DOC_PATTERNS='(readme|changelog|doc/|docs/|\.md$)'

# ---------------------------------------------------------------------------
# Determine what's being committed
# ---------------------------------------------------------------------------
if cmd_matches -E ' -[a-zA-Z]*a| --all'; then
    DIFF_REF="HEAD"
else
    DIFF_REF="--cached"
fi

LINES_CHANGED=$(git diff "$DIFF_REF" --no-ext-diff --no-textconv --numstat 2>/dev/null | awk '{s+=$1+$2} END {print s+0}')

if [[ "$LINES_CHANGED" -eq 0 ]]; then
    exit 0
fi

# Hash of HEAD + the whole uncommitted change set; a marker passes only while
# it still holds this value (see lib/change-hash.sh).
CURRENT_HASH="$(change_hash "$REPO")"

CHANGED_FILES=$(git diff "$DIFF_REF" --no-ext-diff --no-textconv --name-only 2>/dev/null || true)
SECURITY_FILES=$(echo "$CHANGED_FILES" | grep -iE "$SECURITY_PATTERNS" || true)
USER_FACING=$(echo "$CHANGED_FILES" | grep -iE "$USER_FACING_PATTERNS" || true)
DOC_CHANGES=$(echo "$CHANGED_FILES" | grep -iE "$DOC_PATTERNS" || true)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
parse_date_to_epoch() {
    local date_str="$1"
    if date -j -f "%Y-%m-%d" "$date_str" "+%s" 2>/dev/null; then
        return
    fi
    date -d "$date_str" "+%s" 2>/dev/null || echo "0"
}

# A marker matches when it records the current change hash. Not for
# coverage-checked (format HASH:PERCENT — parsed inline in Gate 4).
marker_matches() {
    [[ -f "$1" ]] && [[ "$(cat "$1" 2>/dev/null)" == "$CURRENT_HASH" ]]
}

# ---------------------------------------------------------------------------
# Evaluate gates
# ---------------------------------------------------------------------------
BLOCKING_ISSUES=""
WARNINGS=""

# Trivial-change carve-out: when ≤20 lines change AND no file is security-
# sensitive AND no file is user-facing, the commit gets a pass on Gate 3
# (tests-passed) and Gate 4 (coverage-checked). This mirrors the existing
# Gate 1 threshold: small, low-risk changes (typo fixes, comment tweaks,
# config nudges) shouldn't require running the full test+coverage harness.
# Gates 1, 2, 5 already self-gate on their triggers and remain active.
TRIVIAL_CHANGE=false
if [[ "$LINES_CHANGED" -le 20 && -z "$SECURITY_FILES" && -z "$USER_FACING" ]]; then
    TRIVIAL_CHANGE=true
fi

# Gate 1: Large changes require code review
if [[ "$LINES_CHANGED" -gt 20 ]]; then
    if ! marker_matches "$MARKER_DIR/code-reviewed"; then
        BLOCKING_ISSUES="${BLOCKING_ISSUES}📋 Code review required (${LINES_CHANGED} lines changed, threshold: 20)\n"
        BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Run the code-reviewer agent to review changes\n"
        BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Then run: $MARK\n\n"
    fi
fi

# Gate 2: Security-sensitive files require security review
if [[ -n "$SECURITY_FILES" ]]; then
    if ! marker_matches "$MARKER_DIR/security-reviewed"; then
        BLOCKING_ISSUES="${BLOCKING_ISSUES}🔒 Security review required for sensitive files:\n"
        while IFS= read -r f; do
            [[ -n "$f" ]] && BLOCKING_ISSUES="${BLOCKING_ISSUES}   - $f\n"
        done <<< "$SECURITY_FILES"
        BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Run the security-analyst agent or /security-audit\n"
        BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Then run: $MARK --security\n\n"
    fi
fi

# Gate 3: Tests must pass (skipped for trivial changes)
if [[ "$TRIVIAL_CHANGE" == "false" ]] && ! marker_matches "$MARKER_DIR/tests-passed"; then
    BLOCKING_ISSUES="${BLOCKING_ISSUES}🧪 Tests must pass before commit\n"
    BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Run tests for your project, then: $MARK --tests\n"
    BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Or run the code-reviewer agent (it sets this marker automatically)\n\n"
fi

# Gate 4: Coverage must meet threshold (80%) (skipped for trivial changes)
if [[ "$TRIVIAL_CHANGE" == "false" ]]; then
    COVERAGE_MARKER="$MARKER_DIR/coverage-checked"
    if [[ -f "$COVERAGE_MARKER" ]]; then
        COVERAGE_CONTENT=$(cat "$COVERAGE_MARKER" 2>/dev/null || echo ":")
        COVERAGE_HASH="${COVERAGE_CONTENT%%:*}"
        COVERAGE_PCT="${COVERAGE_CONTENT#*:}"
        if [[ "$COVERAGE_HASH" != "$CURRENT_HASH" ]]; then
            BLOCKING_ISSUES="${BLOCKING_ISSUES}📊 Coverage was measured for a different change set — re-run tests with coverage\n"
            BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Then: $MARK --coverage <pct>\n\n"
        elif [[ "$COVERAGE_PCT" != "override" ]] && { [[ ! "$COVERAGE_PCT" =~ ^[0-9]+$ ]] || [[ $((10#$COVERAGE_PCT)) -lt 80 ]]; }; then
            BLOCKING_ISSUES="${BLOCKING_ISSUES}📊 Coverage too low: ${COVERAGE_PCT}% (minimum: 80%)\n"
            BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Increase test coverage, then: $MARK --coverage <pct>\n\n"
        fi
    else
        BLOCKING_ISSUES="${BLOCKING_ISSUES}📊 Coverage check required before commit\n"
        BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Run tests with coverage, then: $MARK --coverage <pct>\n"
        BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Or run the code-reviewer agent (it sets this marker automatically)\n\n"
    fi
fi

# Gate 5: User-facing changes require docs review
if [[ -n "$USER_FACING" && -z "$DOC_CHANGES" ]]; then
    if ! marker_matches "$MARKER_DIR/docs-reviewed"; then
        BLOCKING_ISSUES="${BLOCKING_ISSUES}📝 Documentation review required for user-facing changes\n"
        BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Run the docs-updater agent, then: $MARK --docs\n"
        BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Changed user-facing files:\n"
        while IFS= read -r f; do
            [[ -n "$f" ]] && BLOCKING_ISSUES="${BLOCKING_ISSUES}     - $f\n"
        done <<< "$USER_FACING"
        BLOCKING_ISSUES="${BLOCKING_ISSUES}\n"
    fi
fi

# CUJ/AD staleness check
# - Pure staleness (no code relationship): WARNING (non-blocking)
# - Changed code touches a stale CUJ/AD: BLOCKING
STALENESS_THRESHOLD=$((90 * 86400))
CURRENT_EPOCH=$(date +%s)

STALE_CUJ_FILES=""
STALE_AD_FILES=""

if [[ -d "docs/cujs" && ! -f "docs/cujs/.opted-out" ]]; then
    for cuj_file in docs/cujs/*.md; do
        [[ -f "$cuj_file" ]] || continue
        verified_date=$(sed -n '/^---$/,/^---$/{ s/^last-verified:[[:space:]]*//p; }' "$cuj_file" | head -1)
        if [[ -n "$verified_date" && "$verified_date" != "YYYY-MM-DD" ]]; then
            verified_epoch=$(parse_date_to_epoch "$verified_date")
            age=$((CURRENT_EPOCH - verified_epoch))
            if [[ $age -gt $STALENESS_THRESHOLD ]]; then
                cuj_name=$(basename "$cuj_file")
                STALE_CUJ_FILES="${STALE_CUJ_FILES}${cuj_file}|${verified_date}\n"
                WARNINGS="${WARNINGS}📋 CUJ docs/cujs/$cuj_name may be stale (last verified: $verified_date)\n"
            fi
        fi
    done

    while IFS= read -r changed; do
        [[ -n "$changed" ]] || continue
        module=$(basename "$changed" | sed 's/\.[^.]*$//')
        [[ ${#module} -lt 4 ]] && continue
        match=$(grep -rwl "$module" docs/cujs/*.md 2>/dev/null | head -1 || true)
        if [[ -n "$match" ]]; then
            cuj_name=$(basename "$match")
            stale_entry=$(printf "%b" "$STALE_CUJ_FILES" | grep "^${match}|" || true)
            if [[ -n "$stale_entry" ]]; then
                stale_date="${stale_entry##*|}"
                BLOCKING_ISSUES="${BLOCKING_ISSUES}📋 Changed file $changed affects STALE CUJ docs/cujs/$cuj_name (last verified: $stale_date)\n"
                BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Update and re-verify the CUJ before committing\n\n"
            else
                WARNINGS="${WARNINGS}📋 Changed file $changed may affect CUJ docs/cujs/$cuj_name — consider reviewing.\n"
            fi
        fi
    done <<< "$CHANGED_FILES"
fi

if [[ -d "docs/decisions" && ! -f "docs/decisions/.opted-out" ]]; then
    for ad_file in docs/decisions/*.md; do
        [[ -f "$ad_file" ]] || continue
        ad_date=$(sed -n '/^---$/,/^---$/{ s/^date:[[:space:]]*//p; }' "$ad_file" | head -1)
        if [[ -n "$ad_date" && "$ad_date" != "YYYY-MM-DD" ]]; then
            ad_epoch=$(parse_date_to_epoch "$ad_date")
            age=$((CURRENT_EPOCH - ad_epoch))
            if [[ $age -gt $STALENESS_THRESHOLD ]]; then
                ad_name=$(basename "$ad_file")
                STALE_AD_FILES="${STALE_AD_FILES}${ad_file}|${ad_date}\n"
                WARNINGS="${WARNINGS}📐 AD docs/decisions/$ad_name may be stale (date: $ad_date)\n"
            fi
        fi
    done

    while IFS= read -r changed; do
        [[ -n "$changed" ]] || continue
        module=$(basename "$changed" | sed 's/\.[^.]*$//')
        [[ ${#module} -lt 4 ]] && continue
        match=$(grep -rwl "$module" docs/decisions/*.md 2>/dev/null | head -1 || true)
        if [[ -n "$match" ]]; then
            ad_name=$(basename "$match")
            stale_entry=$(printf "%b" "$STALE_AD_FILES" | grep "^${match}|" || true)
            if [[ -n "$stale_entry" ]]; then
                stale_date="${stale_entry##*|}"
                BLOCKING_ISSUES="${BLOCKING_ISSUES}📐 Changed file $changed affects STALE AD docs/decisions/$ad_name (date: $stale_date)\n"
                BLOCKING_ISSUES="${BLOCKING_ISSUES}   → Update and re-verify the AD before committing\n\n"
            else
                WARNINGS="${WARNINGS}📐 Changed file $changed may affect AD docs/decisions/$ad_name — consider reviewing.\n"
            fi
        fi
    done <<< "$CHANGED_FILES"
fi

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
if [[ -n "$WARNINGS" ]]; then
    echo "" >&2
    printf "%b" "$WARNINGS" >&2
fi

if [[ -n "$BLOCKING_ISSUES" ]]; then
    echo "🚧 Pre-commit quality gate — review required before committing:" >&2
    echo "" >&2
    printf "%b" "$BLOCKING_ISSUES" >&2
    exit 2
fi

exit 0
