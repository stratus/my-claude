#!/usr/bin/env bash
# =============================================================================
# change-hash.sh — sourced by pretooluse-bash.sh (commit gate) and
# mark-reviewed.sh. One definition of "the change set that was reviewed".
#
# A review marker lives in <git-dir>/claude-review/<gate> and holds H, a hash of
# HEAD plus the whole uncommitted change set. A gate passes only while the
# repo's current H equals the marker's H:
#   - per repo and per worktree (the git dir is), so a review of repo A never
#     satisfies repo B, and corp and personal sessions never share markers;
#   - no timer: an unchanged change set stays approved however long it waits;
#   - any edit after marking, and any commit (HEAD moves), invalidates it.
#
# H is independent of the index: every path that differs from HEAD in the
# working tree (tracked or untracked) contributes "path NUL content-sha", so
# `git add` before or after marking gives the same H. Untracked test artifacts
# are skipped so running tests after review does not invalidate it.
#
# Known limit: because H reads the working tree, staging content that differs
# from the reviewed working tree and then restoring the working tree is not
# detected. Hashing the index too would make every `git add -p` partial commit
# fail the gate.
# =============================================================================

CHANGE_HASH_EMPTY_TREE=4b825dc642cb6eb9a060e54bf8d69288fbee4904

# Untracked test artifacts that do not count as changes. Report/coverage
# outputs only at the repo root (so `src/coverage/x.py` still counts); caches
# anywhere.
CHANGE_HASH_ARTIFACTS='^(coverage\.xml|\.coverage|\.coverage\..*|htmlcov|coverage|\.nyc_output|test-results|playwright-report)(/|$)|(^|/)(__pycache__|\.pytest_cache)(/|$)'

# git with repo-configured programs disabled: the hash runs inside the commit
# gate hook, outside the Bash sandbox, so a planted core.fsmonitor or external
# diff must not execute.
_ch_git() {
    command git -c core.fsmonitor=false -c core.untrackedCache=false "$@"
}

_change_hash_sha() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | cut -d' ' -f1
    else
        shasum -a 256 | cut -d' ' -f1
    fi
}

# change_hash_toplevel <dir> — print the repo toplevel for <dir>, or fail.
change_hash_toplevel() {
    _ch_git -C "$1" rev-parse --show-toplevel 2>/dev/null
}

# change_hash_marker_dir <repo> — print <absolute git dir>/claude-review.
change_hash_marker_dir() {
    local gd
    gd="$(_ch_git -C "$1" rev-parse --absolute-git-dir 2>/dev/null)" || return 1
    printf '%s/claude-review\n' "$gd"
}

# change_hash <repo> — print H for the repo's current state.
change_hash() {
    local repo="$1" base path
    base="$(_ch_git -C "$repo" rev-parse --verify -q HEAD 2>/dev/null)" || base="$CHANGE_HASH_EMPTY_TREE"
    {
        printf 'head:%s\n' "$base"
        {
            _ch_git -C "$repo" diff "$base" --no-ext-diff --no-textconv --name-only --no-renames -z 2>/dev/null || true
            # `|| true`: callers run with pipefail, and grep exits 1 when every
            # untracked path is an artifact.
            _ch_git -C "$repo" ls-files -o --exclude-standard -z 2>/dev/null \
                | tr '\0' '\n' | { grep -Ev "$CHANGE_HASH_ARTIFACTS" || true; } | tr '\n' '\0'
        } | LC_ALL=C sort -zu | while IFS= read -r -d '' path; do
            if [ -L "$repo/$path" ]; then
                printf '%s\0link:%s\n' "$path" "$(readlink "$repo/$path")"
            elif [ -d "$repo/$path" ]; then
                # Submodule (gitlink): its checked-out commit is the content.
                printf '%s\0sub:%s\n' "$path" \
                    "$(_ch_git -C "$repo/$path" rev-parse -q --verify HEAD 2>/dev/null || echo none)"
            elif [ -f "$repo/$path" ]; then
                printf '%s\0%s%s\n' "$path" "$([ -x "$repo/$path" ] && echo x)" \
                    "$(_change_hash_sha < "$repo/$path")"
            else
                printf '%s\0deleted\n' "$path"
            fi
        done
    } | _change_hash_sha
}
