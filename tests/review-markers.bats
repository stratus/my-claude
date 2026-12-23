#!/usr/bin/env bats
# Review markers keyed to the change set (hooks/lib/change-hash.sh):
# mark-reviewed.sh writes <git-dir>/claude-review/<gate> = H, and the commit
# gate in pretooluse-bash.sh passes a gate only while the repo's H still
# matches. Cases (a)-(m) mirror Phase 5 of the config-modernization plan.

HOOK="$BATS_TEST_DIRNAME/../hooks/pretooluse-bash.sh"
MARK="$BATS_TEST_DIRNAME/../hooks/mark-reviewed.sh"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME"
    unset CLAUDE_AUTOPILOT CLAUDE_CONFIG_DIR || true
    export GIT_CONFIG_NOSYSTEM=1
    git config --global user.email "test@example.com"
    git config --global user.name "Test"
    git config --global init.defaultBranch main
}

run_hook() {
    printf '{"tool_input": {"command": %s}}' \
        "$(printf '%s' "$1" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')" \
        | bash "$HOOK"
}

# new_repo <dir> — repo with one commit, cwd left inside it.
new_repo() {
    mkdir -p "$1" && cd "$1"
    git init -q
    git commit -q --allow-empty -m root
}

# change <file> <lines> — write and stage a low-risk change.
change() {
    mkdir -p "$(dirname "$1")"
    seq "$2" > "$1"
    git add "$1"
}

mark() { bash "$MARK" "$@" >/dev/null; }

# Every gate a 30-line non-sensitive change needs.
mark_all_needed() { mark --code --tests --coverage 90 "$@"; }

@test "(a) marked change still passes long after marking (no timer)" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark_all_needed
    touch -t 202001010000 .git/claude-review/*
    run run_hook "git commit -m x"
    [ "$status" -eq 0 ]
}

@test "(b) editing after marking blocks the commit" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark_all_needed
    echo extra >> notes.txt
    run run_hook "git commit -am x"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Code review required"* ]]
}

@test "(c) marker in repo A does not satisfy repo B" {
    new_repo "$BATS_TEST_TMPDIR/a"
    change notes.txt 30
    mark_all_needed
    new_repo "$BATS_TEST_TMPDIR/b"
    change notes.txt 30
    run run_hook "git commit -m x"
    [ "$status" -eq 2 ]
}

@test "(d) 30-line low-risk change needs code review, tests and coverage >= 80" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark --code
    run run_hook "git commit -m x"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Tests must pass"* ]]
    [[ "$output" == *"Coverage check required"* ]]
    mark --tests --coverage 79
    run run_hook "git commit -m x"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Coverage too low: 79%"* ]]
    mark --coverage 80
    run run_hook "git commit -m x"
    [ "$status" -eq 0 ]
}

@test "(e) change under src/auth also needs security review" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change src/auth/x.py 30
    mark_all_needed
    run run_hook "git commit -m x"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Security review required"* ]]
    mark --security
    run run_hook "git commit -m x"
    [ "$status" -eq 0 ]
}

@test "(f) marking before git add still passes after git add -A" {
    new_repo "$BATS_TEST_TMPDIR/r"
    seq 30 > new-file.txt          # untracked at marking time
    mark_all_needed
    git add -A
    run run_hook "git commit -m x"
    [ "$status" -eq 0 ]
}

@test "(g) git -C <other repo> commit is blocked; committing from that repo uses its markers" {
    new_repo "$BATS_TEST_TMPDIR/b"
    change notes.txt 30
    mark_all_needed                 # B is fully reviewed
    new_repo "$BATS_TEST_TMPDIR/a"  # cwd is A
    run run_hook "git -C $BATS_TEST_TMPDIR/b commit -m x"
    [ "$status" -eq 2 ]
    [[ "$output" == *"outside the current repo"* ]]
    cd "$BATS_TEST_TMPDIR/b"
    run run_hook "git commit -m x"
    [ "$status" -eq 0 ]
}

@test "(h) cd subdir && git commit in the same repo is gated and passes when marked" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change sub/notes.txt 30
    run run_hook "cd sub && git commit -m x"
    [ "$status" -eq 2 ]             # reaches the gate (not the read-only fast path)
    mark_all_needed
    run run_hook "cd sub && git commit -m x"
    [ "$status" -eq 0 ]
}

@test "(i) unwritable marker dir makes mark-reviewed fail" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    touch .git/claude-review          # a file where the dir should be
    run bash "$MARK" --code
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot write review markers"* ]]
}

@test "(j) creating coverage.xml after marking does not block" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark_all_needed
    echo '<coverage/>' > coverage.xml
    mkdir -p htmlcov && echo x > htmlcov/index.txt
    run run_hook "git commit -m x"
    [ "$status" -eq 0 ]
}

@test "(k) repo with no commits hashes without error" {
    mkdir -p "$BATS_TEST_TMPDIR/r" && cd "$BATS_TEST_TMPDIR/r"
    git init -q
    change notes.txt 30
    run bash "$MARK" --code --tests --coverage 90
    [ "$status" -eq 0 ]
    run run_hook "git commit -m x"
    [ "$status" -eq 0 ]
}

@test "(l) after a commit, an old marker no longer passes" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark_all_needed
    git commit -q -m first
    change more.txt 30
    run run_hook "git commit -m second"
    [ "$status" -eq 2 ]
}

@test "(l2) an empty-diff marker cannot approve a later change" {
    new_repo "$BATS_TEST_TMPDIR/r"
    mark_all_needed                 # nothing changed yet
    change notes.txt 30
    run run_hook "git commit -m x"
    [ "$status" -eq 2 ]
}

@test "(m) --all passes every gate, including security and docs" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change src/auth/login.tsx 30
    mark --all
    run run_hook "git commit -m x"
    [ "$status" -eq 0 ]
    [ "$(cut -d: -f2 .git/claude-review/coverage-checked)" = override ]
}

@test "mark-reviewed outside a git repo fails with a message" {
    cd "$BATS_TEST_TMPDIR"
    run bash "$MARK" --code
    [ "$status" -ne 0 ]
    [[ "$output" == *"not a git repository"* ]]
}

@test "mark-reviewed --repo marks a repo other than the cwd" {
    new_repo "$BATS_TEST_TMPDIR/b"
    change notes.txt 30
    cd "$BATS_TEST_TMPDIR"
    run bash "$MARK" --repo "$BATS_TEST_TMPDIR/b" --code
    [ "$status" -eq 0 ]
    [ -s "$BATS_TEST_TMPDIR/b/.git/claude-review/code-reviewed" ]
}

@test "gate hint names mark-reviewed with --repo" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    run run_hook "git commit -m x"
    [ "$status" -eq 2 ]
    [[ "$output" == *"mark-reviewed.sh --repo \"$(pwd -P)\""* || "$output" == *"mark-reviewed.sh --repo \"$PWD\""* ]]
}

@test "linked worktree keeps its own markers" {
    new_repo "$BATS_TEST_TMPDIR/r"
    git worktree add -q "$BATS_TEST_TMPDIR/wt" -b wt
    change notes.txt 30
    mark_all_needed
    cd "$BATS_TEST_TMPDIR/wt"
    change notes.txt 30
    run run_hook "git commit -m x"
    [ "$status" -eq 2 ]
}

# --- Bypass regressions (from the phase 5 reviews) -------------------------

@test "cd to another repo && git commit is blocked" {
    new_repo "$BATS_TEST_TMPDIR/b"
    change notes.txt 30
    new_repo "$BATS_TEST_TMPDIR/a"
    run run_hook "cd $BATS_TEST_TMPDIR/b && git commit -m x"
    [ "$status" -eq 2 ]
}

@test "git -C mentioned in the message does not redirect the gate" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    run run_hook "git commit -m 'see git -C /tmp for details'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Code review required"* ]]
}

@test "an earlier git -C on a clean repo does not redirect the gate" {
    new_repo "$BATS_TEST_TMPDIR/clean"
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    run run_hook "git -C $BATS_TEST_TMPDIR/clean log -1 && git commit -m x"
    [ "$status" -eq 2 ]
}

@test "commit forms with global options are all gated" {
    new_repo "$BATS_TEST_TMPDIR/dir with space"
    change notes.txt 30
    for cmd in \
        "git -C \"$PWD\" commit -m x" \
        "git -c commit.gpgsign=false commit -m x" \
        "git --no-pager commit -m x" \
        "true && git commit -m x" \
        "echo hi; git commit -m x" \
        "/usr/bin/git commit -m x" \
        "git --git-dir .git commit -m x" \
        "git --work-tree . commit -m x" \
        "git --namespace foo commit -m x"
    do
        run run_hook "$cmd"
        [ "$status" -eq 2 ] || { echo "not gated: $cmd"; false; }
    done
}

@test "repeated -C or --git-dir is blocked" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark_all_needed
    run run_hook "git -C . -C . commit -m x"
    [ "$status" -eq 2 ]
    run run_hook "git --git-dir=.git commit -m x"
    [ "$status" -eq 2 ]
}

@test "every form of repeated -C, --git-dir and --work-tree git accepts is blocked" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark_all_needed
    for opts in '-C . -C .' '"-C" . -C .' "-C . '-C' ." '-C . -"C" .' '-C . \-C .' \
        '-C . -c a.b=c -C .' '-C . --no-pager -C .' '-C "." -C "."' '-C . --namespace x -C .' \
        '--git-dir=.git' '--git-dir .git' '--git-dir="$PWD/.git"' '--git-dir=./".git"' \
        '"--git-dir=.git"' "'--git-dir' .git" '-c a.b=c --git-dir=.git' '-c -C --git-dir=.git' \
        '--work-tree=.' '--work-tree .' '"--work-tree=."' '--work-tree="a b"' "--work-tree 'a b'"; do
        run run_hook "git $opts commit -m x"
        echo "$opts -> $status $output"
        [ "$status" -eq 2 ]
        [[ "$output" == *"run a plain"* ]]
    done
}

@test "-C inside a path or a config value is not a repeated -C" {
    new_repo "$BATS_TEST_TMPDIR/run-Cx/a-C b"
    change notes.txt 30
    mark_all_needed
    for opts in "-C \"$PWD\"" "-C '$PWD'" "-C ${PWD// /\\ }" "-c a.b=-C -C ." \
        "-C . -c 'a.b=x -C y'" "-c 'a.b=--git-dir' -C ." "-c a.b=\"$PWD\""; do
        run run_hook "git $opts commit -m x"
        echo "$opts -> $status $output"
        [ "$status" -eq 0 ] || [[ "$opts" == *'\ '* && "$output" == *"outside the current repo"* ]]
    done
    new_repo "$BATS_TEST_TMPDIR/run-Cx/other"
    run run_hook "git -C $BATS_TEST_TMPDIR/run-Cx commit -m x"
    [ "$status" -eq 2 ]
    [[ "$output" == *"outside the current repo"* ]]
}

@test "commit's own -C and options in the message are not global options" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark_all_needed
    run run_hook "git -C . commit -C HEAD"
    [ "$status" -eq 0 ]
    run run_hook "git commit -m 'explain git -C a -C b --git-dir'"
    [ "$status" -eq 0 ]
}

@test "cd followed by git -C is blocked: -C is relative to the cd target" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark_all_needed
    run run_hook "cd $BATS_TEST_TMPDIR && git -C . commit -m x"
    [ "$status" -eq 2 ]
    [[ "$output" == *"run a plain"* ]]
    run run_hook "cd . && git commit -m x"
    [ "$status" -eq 0 ]
}

@test "unresolvable -C target is blocked, not checked against cwd" {
    new_repo "$BATS_TEST_TMPDIR/r"
    run run_hook 'git -C "$P" commit -m x'
    [ "$status" -eq 2 ]
}

@test "planted core.fsmonitor never runs from the gate" {
    canary="$BATS_TEST_TMPDIR/canary"
    printf '#!/bin/sh\ntouch %s\n' "$canary" > "$BATS_TEST_TMPDIR/payload.sh"
    chmod +x "$BATS_TEST_TMPDIR/payload.sh"
    new_repo "$BATS_TEST_TMPDIR/evil"
    git config core.fsmonitor "$BATS_TEST_TMPDIR/payload.sh"
    change notes.txt 30
    rm -f "$canary"
    run run_hook "git commit -m x"                       # gate runs in this repo
    run bash "$MARK" --code
    new_repo "$BATS_TEST_TMPDIR/r"
    run run_hook "git -C $BATS_TEST_TMPDIR/evil commit -m x"
    [ ! -e "$canary" ]
}

@test "missing change-hash lib fails closed" {
    mkdir -p "$BATS_TEST_TMPDIR/h"
    cp "$HOOK" "$BATS_TEST_TMPDIR/h/"
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    run bash -c "printf '%s' '{\"tool_input\":{\"command\":\"git commit -m x\"}}' | bash '$BATS_TEST_TMPDIR/h/pretooluse-bash.sh'"
    [ "$status" -eq 2 ]
    [[ "$output" == *"missing"* ]]
}

@test "hook invoked by a relative path still finds its lib" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark_all_needed
    rel="$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1]))' "$HOOK")"
    run bash -c "printf '%s' '{\"tool_input\":{\"command\":\"git commit -m x\"}}' | bash '$rel'"
    [ "$status" -eq 0 ]
}

@test "coverage with a leading zero is compared as decimal" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark --code --tests --coverage 09
    run run_hook "git commit -m x"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Coverage too low"* ]]
}

@test "untracked source under a nested coverage/ dir still counts" {
    new_repo "$BATS_TEST_TMPDIR/r"
    change notes.txt 30
    mark_all_needed
    mkdir -p src/coverage && echo 'print(1)' > src/coverage/x.py
    run run_hook "git commit -m x"
    [ "$status" -eq 2 ]
}

@test "moving a submodule to another commit invalidates the marker" {
    new_repo "$BATS_TEST_TMPDIR/sub"
    git commit -q --allow-empty -m one
    new_repo "$BATS_TEST_TMPDIR/r"
    git -c protocol.file.allow=always submodule -q add "$BATS_TEST_TMPDIR/sub" sm
    change notes.txt 30
    mark_all_needed
    git -C sm checkout -q HEAD~1
    run run_hook "git commit -m x"
    [ "$status" -eq 2 ]
}
