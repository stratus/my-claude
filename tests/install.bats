#!/usr/bin/env bats
# Tests for install.sh — staging render, overlay merge, removal list, and the
# drift comparison. Every test installs into a throwaway target with a fake
# HOME, so the real ~/.claude is never touched.

REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
FIXTURE="$REPO/tests/fixtures/overlay"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME"
    # Outside $HOME on purpose: the target must render as an absolute path.
    TARGET="$BATS_TEST_TMPDIR/t-corp"
    unset OVERLAY_DIR FORCE_UPDATE CLAUDE_CONFIG_DIR || true
}

install_to() {
    # stdin is /dev/null: any drift prompt makes `read` fail and the install exit
    # non-zero, so a passing run proves no prompt was needed.
    CLAUDE_DIR="$1" bash "$REPO/install.sh" </dev/null
}

unrendered_refs() {
    # Every `~/.claude/<word>` and `$HOME/.claude/` left in the target, except
    # the shared plans dir.
    grep -rhoE '~/\.claude/[A-Za-z_-]*' "$1" | grep -v '^~/\.claude/plans$' || true
    grep -rhoF '$HOME/.claude/' "$1" || true
}

# --- Rendering -------------------------------------------------------------

@test "target outside HOME renders every config path as absolute" {
    run install_to "$TARGET"
    [ "$status" -eq 0 ]
    [ -z "$(unrendered_refs "$TARGET")" ]
    grep -qF "$TARGET/hooks/pretooluse-bash.sh" "$TARGET/settings.json"
    [ "$(jq -r .statusLine.command "$TARGET/settings.json")" = "bash $TARGET/statusline/statusline.sh" ]
}

@test "shared plans path is never rendered" {
    run install_to "$TARGET"
    [ "$status" -eq 0 ]
    grep -rqF '~/.claude/plans' "$TARGET"
}

@test "privacy rule covers every config dir" {
    run install_to "$TARGET"
    [ "$status" -eq 0 ]
    jq -r '.autoMode.hard_deny[], .autoMode.soft_deny[]' "$TARGET/settings.json" \
        | grep -qF 'Never send the contents of ~/.claude*/'
}

@test "target under HOME renders in tilde form" {
    run install_to "$HOME/.claude-corp"
    [ "$status" -eq 0 ]
    [ "$(jq -r .statusLine.command "$HOME/.claude-corp/settings.json")" = "bash ~/.claude-corp/statusline/statusline.sh" ]
    grep -qF '~/.claude-corp/hooks/mark-reviewed.sh' "$HOME/.claude-corp/settings.json"
}

@test "default target is rendered as itself" {
    run install_to "$HOME/.claude"
    [ "$status" -eq 0 ]
    cmp "$REPO/config/CLAUDE.md" "$HOME/.claude/CLAUDE.md"
    cmp "$REPO/hooks/pretooluse-bash.sh" "$HOME/.claude/hooks/pretooluse-bash.sh"
}

# --- Target hygiene --------------------------------------------------------

@test "statusline symlink is replaced and its old target untouched" {
    mkdir -p "$BATS_TEST_TMPDIR/other" "$TARGET/statusline"
    echo OLD > "$BATS_TEST_TMPDIR/other/statusline.sh"
    ln -s "$BATS_TEST_TMPDIR/other/statusline.sh" "$TARGET/statusline/statusline.sh"
    run install_to "$TARGET"
    [ "$status" -eq 0 ]
    [ ! -L "$TARGET/statusline/statusline.sh" ]
    [ -f "$TARGET/statusline/statusline.sh" ]
    [ "$(cat "$BATS_TEST_TMPDIR/other/statusline.sh")" = OLD ]
}

@test "unrelated files in commands/ survive" {
    mkdir -p "$TARGET/commands/ext-skill"
    echo keep > "$TARGET/commands/ext-skill/SKILL.md"
    run install_to "$TARGET"
    [ "$status" -eq 0 ]
    [ "$(cat "$TARGET/commands/ext-skill/SKILL.md")" = keep ]
}

@test "retired files are removed" {
    retired=(
        rules/quality-workflow.md rules/remote-and-voice.md rules/reliability.md
        rules/ecosystem-tools.md rules/definition-of-done.md hooks/end-of-turn.sh
        hooks/block-dangerous-commands.sh hooks/pre-commit-gate.sh statusline_command.py
        rules/git.md agents/python-backend.md agents/react-frontend.md agents/debug-specialist.md
        hooks/session-start-prune-markers.sh
    )
    for f in "${retired[@]}"; do
        mkdir -p "$(dirname "$TARGET/$f")"
        echo stale > "$TARGET/$f"
    done
    run install_to "$TARGET"
    [ "$status" -eq 0 ]
    for f in "${retired[@]}"; do
        [ ! -e "$TARGET/$f" ]
    done
}

@test "hooks are executable" {
    run install_to "$TARGET"
    [ "$status" -eq 0 ]
    for f in "$TARGET"/hooks/*.sh "$TARGET/statusline/statusline.sh"; do
        [ -x "$f" ]
    done
}

@test "second install with no changes prompts for nothing" {
    install_to "$TARGET"
    run install_to "$TARGET"
    [ "$status" -eq 0 ]
    [[ "$output" != *"differs from repo version"* ]]
}

@test "drifted file is reported and kept without FORCE_UPDATE" {
    install_to "$TARGET"
    echo "local edit" >> "$TARGET/CLAUDE.md"
    run bash -c "printf 'n\n' | CLAUDE_DIR='$TARGET' bash '$REPO/install.sh'"
    [ "$status" -eq 0 ]
    [[ "$output" == *"CLAUDE.md differs from repo version"* ]]
    grep -q "local edit" "$TARGET/CLAUDE.md"
}

# --- skillOverrides merge --------------------------------------------------

@test "live-only skillOverrides kept, repo-owned key takes the repo value" {
    install_to "$TARGET"
    jq '.skillOverrides = {"ext-skill": "off", "pr": "on"}' "$TARGET/settings.json" > "$TARGET/s.tmp"
    mv "$TARGET/s.tmp" "$TARGET/settings.json"
    FORCE_UPDATE=1 run install_to "$TARGET"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.skillOverrides["ext-skill"]' "$TARGET/settings.json")" = off ]
    [ "$(jq -r '.skillOverrides.pr' "$TARGET/settings.json")" = "$(jq -r '.skillOverrides.pr' "$REPO/config/settings.json")" ]
}

# --- Overlay ---------------------------------------------------------------

install_overlay() {
    OVERLAY_DIR="$FIXTURE" install_to "$TARGET"
}

@test "overlay: objects merge recursively" {
    run install_overlay
    [ "$status" -eq 0 ]
    [ "$(jq -r .env.OVERLAY_VAR "$TARGET/settings.json")" = 1 ]
    # sandbox.network was patched; sandbox.filesystem from the repo survives.
    [ "$(jq '.sandbox.filesystem.allowWrite | length' "$TARGET/settings.json")" -gt 0 ]
}

@test "overlay: permissions arrays concatenate and de-duplicate" {
    run install_overlay
    [ "$status" -eq 0 ]
    [ "$(jq '[.permissions.allow[] | select(. == "Bash(git status)")] | length' "$TARGET/settings.json")" -eq 1 ]
    jq -e '.permissions.allow | index("Bash(overlay-only)")' "$TARGET/settings.json"
    base=$(jq '.permissions.allow | length' "$REPO/config/settings.json")
    [ "$(jq '.permissions.allow | length' "$TARGET/settings.json")" -eq $((base + 1)) ]
    jq -e '.autoMode.environment | index("Overlay environment line.")' "$TARGET/settings.json"
    [ "$(jq '.autoMode.environment | length' "$TARGET/settings.json")" -gt 1 ]
}

@test "overlay: other arrays are replaced" {
    run install_overlay
    [ "$status" -eq 0 ]
    [ "$(jq -c .sandbox.network.allowedDomains "$TARGET/settings.json")" = '["overlay.example.com"]' ]
}

@test "overlay: null deletes a key" {
    run install_overlay
    [ "$status" -eq 0 ]
    [ "$(jq 'has("voiceEnabled")' "$TARGET/settings.json")" = false ]
}

@test "overlay: claudeMdExcludes is byte-identical (not rendered)" {
    run install_overlay
    [ "$status" -eq 0 ]
    [ "$(jq -c .claudeMdExcludes "$TARGET/settings.json")" = "$(jq -c .claudeMdExcludes "$FIXTURE/settings.patch.json")" ]
}

@test "overlay: skills, rules and CLAUDE.append.md land in the target" {
    run install_overlay
    [ "$status" -eq 0 ]
    cmp "$FIXTURE/skills/overlay-skill/SKILL.md" "$TARGET/commands/overlay-skill/SKILL.md"
    cmp "$FIXTURE/rules/overlay-rule.md" "$TARGET/rules/overlay-rule.md"
    grep -q OVERLAY-APPEND-MARKER "$TARGET/CLAUDE.md"
    [ "$(grep -c OVERLAY-APPEND-MARKER "$TARGET/CLAUDE.md")" -eq 1 ]
}

@test "overlay: second install with no changes prompts for nothing" {
    install_overlay
    run install_overlay
    [ "$status" -eq 0 ]
    [[ "$output" != *"differs from repo version"* ]]
    [ "$(grep -c OVERLAY-APPEND-MARKER "$TARGET/CLAUDE.md")" -eq 1 ]
}

@test "overlay: missing dir fails loudly" {
    OVERLAY_DIR="$BATS_TEST_TMPDIR/nope" run install_to "$TARGET"
    [ "$status" -ne 0 ]
    [[ "$output" == *"OVERLAY_DIR not found"* ]]
}

@test "make install passes OVERLAY_DIR through" {
    run make -C "$REPO" install CLAUDE_TARGETS="$TARGET" OVERLAY_DIR=tests/fixtures/overlay </dev/null
    [ "$status" -eq 0 ]
    [ -f "$TARGET/commands/overlay-skill/SKILL.md" ]
}

# --- Hooks resolve the config dir at runtime -------------------------------

@test "log-skill-usage writes under CLAUDE_CONFIG_DIR" {
    export CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/x"
    mkdir -p "$CLAUDE_CONFIG_DIR"
    echo '{"command_name":"plan","command_source":"user"}' | bash "$REPO/hooks/log-skill-usage.sh"
    grep -q 'plan' "$CLAUDE_CONFIG_DIR/skill-usage.log"
    [ ! -e "$HOME/.claude/skill-usage.log" ]
}

@test "pre-compact-snapshot writes under CLAUDE_CONFIG_DIR" {
    export CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/x"
    mkdir -p "$CLAUDE_CONFIG_DIR"
    echo "{\"cwd\":\"$BATS_TEST_TMPDIR\"}" | bash "$REPO/hooks/pre-compact-snapshot.sh"
    ls "$CLAUDE_CONFIG_DIR"/projects/*/last-pre-compact.md
}

@test "block-secrets-wrapper runs the checker from CLAUDE_CONFIG_DIR" {
    export CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/x"
    mkdir -p "$CLAUDE_CONFIG_DIR/hooks"
    printf 'import sys\nprint("checker-from-config-dir")\n' > "$CLAUDE_CONFIG_DIR/hooks/block-secrets.py"
    run bash "$REPO/hooks/block-secrets-wrapper.sh" <<< '{"tool_input":{"file_path":"/repo/.env"}}'
    [[ "$output" == *checker-from-config-dir* ]]
}

# --- Safety checks ---------------------------------------------------------

@test "target path with a space is rejected" {
    run install_to "$BATS_TEST_TMPDIR/bad target"
    [ "$status" -ne 0 ]
    [[ "$output" == *"unsafe in hook commands"* ]]
}

@test "overlay that drops the guard hooks fails the install" {
    mkdir -p "$BATS_TEST_TMPDIR/ov"
    echo '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"x.sh"}]}]}}' \
        > "$BATS_TEST_TMPDIR/ov/settings.patch.json"
    OVERLAY_DIR="$BATS_TEST_TMPDIR/ov" run install_to "$TARGET"
    [ "$status" -ne 0 ]
    [[ "$output" == *"no longer wire"* ]]
}

@test "symlinked target file is replaced, not written through" {
    install_to "$TARGET"
    echo PERSONAL > "$BATS_TEST_TMPDIR/personal.md"
    rm "$TARGET/CLAUDE.md"
    ln -s "$BATS_TEST_TMPDIR/personal.md" "$TARGET/CLAUDE.md"
    FORCE_UPDATE=1 run install_to "$TARGET"
    [ "$status" -eq 0 ]
    [ ! -L "$TARGET/CLAUDE.md" ]
    [ "$(cat "$BATS_TEST_TMPDIR/personal.md")" = PERSONAL ]
}

@test "settings.json with reordered keys is not drift" {
    install_to "$TARGET"
    jq '.skillOverrides = ({"zz-ext": "off", "aa-ext": "off"} + .skillOverrides)' \
        "$TARGET/settings.json" > "$TARGET/s.tmp"
    mv "$TARGET/s.tmp" "$TARGET/settings.json"
    install_to "$TARGET"          # re-sorts skillOverrides
    jq '.skillOverrides = ({"zz-ext": "off"} + .skillOverrides)' \
        "$TARGET/settings.json" > "$TARGET/s.tmp"
    mv "$TARGET/s.tmp" "$TARGET/settings.json"
    run install_to "$TARGET"
    [ "$status" -eq 0 ]
    [[ "$output" != *"differs from repo version"* ]]
}

@test "overlay: null inside a new object is dropped, not written" {
    mkdir -p "$BATS_TEST_TMPDIR/ov"
    echo '{"newObj":{"keep":1,"gone":null}}' > "$BATS_TEST_TMPDIR/ov/settings.patch.json"
    OVERLAY_DIR="$BATS_TEST_TMPDIR/ov" run install_to "$TARGET"
    [ "$status" -eq 0 ]
    [ "$(jq -c .newObj "$TARGET/settings.json")" = '{"keep":1}' ]
}

@test "identity overlay is spliced into staged settings and stays idempotent" {
    mkdir -p "$TARGET"
    echo '{"name":"Ana Núñez","email":"ana@example.com"}' > "$TARGET/identity.json"
    run install_to "$TARGET"
    [ "$status" -eq 0 ]
    jq -r '.autoMode.environment[]' "$TARGET/settings.json" | grep -qF 'Developer: Ana Núñez (ana@example.com)'
    run install_to "$TARGET"
    [ "$status" -eq 0 ]
    [[ "$output" != *"differs from repo version"* ]]
}
