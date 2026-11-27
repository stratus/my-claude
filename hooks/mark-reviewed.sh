#!/usr/bin/env bash
# =============================================================================
# Mark Review Complete
# =============================================================================
#
# Records that a gate was satisfied for a repo's current change set. The
# commit gate in pretooluse-bash.sh passes a gate only while the repo's change
# hash (HEAD + every uncommitted change; see lib/change-hash.sh) still equals
# the value recorded here. There is no timer: edit after marking, or commit,
# and the marker stops matching.
#
# Usage:
#   mark-reviewed.sh [--repo <path>] [--code] [--security] [--docs] [--tests]
#                    [--coverage <N>] [--both] [--all]
#
#   --repo <path>  Repo to mark (default: the current directory's repo). Agents
#                  and skills pass an absolute path: a subagent's Bash cwd may
#                  differ from the caller's.
#   --code         Code review done (default when no gate flag is given)
#   --security     Security review done
#   --docs         Docs review done
#   --tests        Tests passed
#   --coverage N   Coverage measured at N percent (gate requires >= 80)
#   --both         --code --security
#   --all          Escape hatch: every gate, coverage recorded as `override`
#
# Markers: <git-dir>/claude-review/<gate>, content = change hash
# (coverage-checked: <hash>:<percent> or <hash>:override).
# =============================================================================

set -euo pipefail

# shellcheck source=lib/change-hash.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/change-hash.sh"

usage() {
    echo "Usage: mark-reviewed.sh [--repo <path>] [--code] [--security] [--docs] [--tests] [--coverage <N>] [--both] [--all]" >&2
    exit 1
}

REPO_ARG="."
GATES=()
COVERAGE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --repo)
            [ -n "${2:-}" ] || usage
            REPO_ARG="$2"; shift 2; continue ;;
        --code)     GATES+=(code-reviewed) ;;
        --security) GATES+=(security-reviewed) ;;
        --docs)     GATES+=(docs-reviewed) ;;
        --tests)    GATES+=(tests-passed) ;;
        --both)     GATES+=(code-reviewed security-reviewed) ;;
        --coverage)
            if [[ -z "${2:-}" || ! "${2:-}" =~ ^[0-9]+$ ]]; then
                echo "Error: --coverage requires an integer percentage argument" >&2
                usage
            fi
            COVERAGE="$2"; shift 2; continue ;;
        --all)
            GATES+=(code-reviewed security-reviewed docs-reviewed tests-passed)
            COVERAGE="override" ;;
        *)
            echo "Unknown argument: $1" >&2
            usage ;;
    esac
    shift
done

if [ "${#GATES[@]}" -eq 0 ] && [ -z "$COVERAGE" ]; then
    GATES=(code-reviewed)
fi

if ! REPO="$(change_hash_toplevel "$REPO_ARG")"; then
    echo "Error: not a git repository: $REPO_ARG" >&2
    exit 1
fi

MARKER_DIR="$(change_hash_marker_dir "$REPO")"
if ! mkdir -p "$MARKER_DIR" 2>/dev/null || [ ! -w "$MARKER_DIR" ]; then
    echo "Error: cannot write review markers to $MARKER_DIR" >&2
    exit 1
fi

H="$(change_hash "$REPO")"

write_marker() {
    if ! printf '%s\n' "$2" > "$MARKER_DIR/$1" 2>/dev/null; then
        echo "Error: cannot write $MARKER_DIR/$1" >&2
        exit 1
    fi
}

for gate in ${GATES[@]+"${GATES[@]}"}; do
    write_marker "$gate" "$H"
    echo "Marked $gate for $REPO (valid until the change set changes)"
done
if [ -n "$COVERAGE" ]; then
    write_marker coverage-checked "$H:$COVERAGE"
    echo "Marked coverage-checked ($COVERAGE) for $REPO"
fi
