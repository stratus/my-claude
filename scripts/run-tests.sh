#!/usr/bin/env bash
# Run every test in tests/*.bats in parallel, without GNU parallel.
#
# Files are cut into shards of SHARD_SIZE tests, selected with an anchored
# `bats -f` name filter, and run at most one per CPU. The number of results is
# checked against the number of @test lines, per shard, so a filter that
# matches too little fails the run instead of dropping tests.
#
# Must work with bash 3.2 (macOS /bin/bash): no mapfile, no `wait -n`.
set -u

SHARD_SIZE=6
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../tests" && pwd)" || exit 1
# The second form (`function x { #@test`) cannot be sharded by name. It is
# matched so that using it fails the count check rather than being ignored.
TEST_LINE='^[[:blank:]]*@test[[:blank:]]|#[[:blank:]]*@test[[:blank:]]*$'

command -v bats >/dev/null || { echo "run-tests: bats is not installed" >&2; exit 1; }
cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null)
case "$cpus" in ''|*[!0-9]*|0) cpus=2 ;; esac

work=$(mktemp -d "${TMPDIR:-/tmp}/run-tests.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Each shard is $work/NNN.{file,want,filter}; running it adds .out and .rc.
shards=0
total=0
for file in "$TESTS_DIR"/*.bats; do
    [ -f "$file" ] || continue
    # Test names, with regex metacharacters escaped.
    grep -E "$TEST_LINE" "$file" \
        | sed -E -e "s/^[[:blank:]]*@test[[:blank:]]+[\"'](.*)[\"'][[:blank:]]+\{.*\$/\1/" \
                 -e 's/[][().*+?^$|\\{}]/\\&/g' > "$work/names"
    count=$(wc -l < "$work/names")
    total=$((total + count))
    start=1
    while [ "$start" -le "$count" ]; do
        shard="$work/$(printf '%03d' "$shards")"
        sed -n "${start},$((start + SHARD_SIZE - 1))p" "$work/names" > "$shard.names"
        echo "$file" > "$shard.file"
        echo $(($(wc -l < "$shard.names"))) > "$shard.want"
        echo "^($(paste -sd'|' "$shard.names"))\$" > "$shard.filter"
        printf '%s\0' "$shard" >> "$work/queue"
        shards=$((shards + 1))
        start=$((start + SHARD_SIZE))
    done
done
[ "$total" -gt 0 ] || { echo "run-tests: no tests found in $TESTS_DIR" >&2; exit 1; }

echo "Running $total tests in $shards shards, $cpus at a time"
# shellcheck disable=SC2016  # expanded by the child shell
xargs -0 -n 1 -P "$cpus" bash -c '
    bats --tap -f "$(cat "$1.filter")" "$(cat "$1.file")" > "$1.out" 2>&1
    echo $? > "$1.rc"' _ < "$work/queue"
xargs_rc=$?

failed=0
[ "$xargs_rc" -eq 0 ] || { echo "run-tests: xargs exited $xargs_rc" >&2; failed=1; }
ran=0
for file in "$work"/*.file; do
    shard="${file%.file}"
    want=$(cat "$shard.want")
    rc=$(cat "$shard.rc" 2>/dev/null || echo missing)
    got=$(grep -cE '^(not )?ok [0-9]+' "$shard.out" 2>/dev/null)
    got=${got:-0}
    ran=$((ran + got))
    grep -E '^ok [0-9]+ .* # skip' "$shard.out" 2>/dev/null
    [ "$rc" = 0 ] && [ "$got" -eq "$want" ] && ! grep -q '^not ok' "$shard.out" && continue

    failed=1
    echo ""
    echo "FAILED: $(basename "$(cat "$file")") (bats exit $rc, $got of $want results)"
    # Everything but the passing tests: failure details and stray stderr.
    grep -v '^ok ' "$shard.out" 2>/dev/null
    if [ "$got" -ne "$want" ]; then
        echo "Expected these tests (as regexes):"
        sed 's/^/  /' "$shard.names"
    fi
done

echo ""
echo "$ran of $total tests ran in ${SECONDS}s"
[ "$ran" -eq "$total" ] || failed=1
[ "$failed" -eq 0 ] && echo "PASS" || echo "FAIL"
exit "$failed"
