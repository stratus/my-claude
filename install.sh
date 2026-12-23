#!/usr/bin/env bash
#
# Install my-claude configuration to ~/.claude/
#
# Usage: ./install.sh
#        CLAUDE_DIR=~/.claude-corp ./install.sh          (install to alternate dir)
#        OVERLAY_DIR=overlay/corp ./install.sh           (merge a private overlay)
#        FORCE_UPDATE=1 ./install.sh                     (skip prompts, overwrite all)
#
# Order of operations:
#   1. Remove retired files from the target.
#   2. Render a staging copy of the repo files: `~/.claude/` and `$HOME/.claude/`
#      are rewritten to the target dir (except `~/.claude/plans`, which stays shared).
#   3. Build the final settings.json in staging: rendered repo settings, then the
#      overlay's settings.patch.json, then the live skillOverrides merge, then the
#      identity overlay and the statusLine splice.
#   4. Add overlay skills/, rules/ and CLAUDE.append.md to staging.
#   5. Compare staging against the target file by file (SHA-256). On mismatch,
#      show a diff and prompt to overwrite or keep. Target files staging does not
#      contain are never touched.
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_DIR="${CLAUDE_DIR:-$HOME/.claude}"
CLAUDE_DIR="${CLAUDE_DIR%/}"
CONFIG_SOURCE="$SCRIPT_DIR/config"

if ! command -v python3 >/dev/null 2>&1; then
    echo "❌ python3 is required (install Xcode Command Line Tools, then re-run)" >&2
    exit 1
fi
# The guard hooks need jq and block when they fail, so without it every Bash call
# would be refused.
if ! command -v jq >/dev/null 2>&1; then
    echo "❌ jq is required by the hooks (install it, then re-run)" >&2
    exit 1
fi

# Overlay dir: absolute, or relative to the repo root.
OVERLAY_DIR="${OVERLAY_DIR:-}"
if [ -n "$OVERLAY_DIR" ]; then
    case "$OVERLAY_DIR" in
        /*) ;;
        *) OVERLAY_DIR="$SCRIPT_DIR/$OVERLAY_DIR" ;;
    esac
    if [ ! -d "$OVERLAY_DIR" ]; then
        echo "❌ OVERLAY_DIR not found: $OVERLAY_DIR" >&2
        exit 1
    fi
fi

mkdir -p "$CLAUDE_DIR"
CLAUDE_DIR="$(cd "$CLAUDE_DIR" && pwd)"

# The target is written unquoted into hook and statusLine commands, which Claude
# Code runs through a shell. A space would make every hook exit 127, which
# blocks (guards) or is ignored (the rest), so reject anything outside a plain
# path alphabet.
if ! printf '%s' "$CLAUDE_DIR" | grep -Eq '^[A-Za-z0-9._/~-]+$'; then
    echo "❌ Target path has characters unsafe in hook commands: $CLAUDE_DIR" >&2
    exit 1
fi

# How the target is written into rendered files. Under $HOME it keeps the
# prefix form of the source string (`~/x` or `$HOME/x`); outside $HOME both
# forms become the absolute path.
case "$CLAUDE_DIR" in
    "$HOME"/*)
        CLAUDE_DIR_REL="${CLAUDE_DIR#"$HOME"/}"
        CLAUDE_DIR_TILDE="~/$CLAUDE_DIR_REL"
        CLAUDE_DIR_HOMEVAR="\$HOME/$CLAUDE_DIR_REL"
        ;;
    *)
        CLAUDE_DIR_TILDE="$CLAUDE_DIR"
        CLAUDE_DIR_HOMEVAR="$CLAUDE_DIR"
        ;;
esac

echo "🤖 Installing my-claude configuration..."
echo ""

mkdir -p "$CLAUDE_DIR"/{agents,config,plans,hooks,commands,rules}

# ---------------------------------------------------------------------------
# 1. Remove files this repo used to deploy but no longer does. The copy step
# never deletes, so without this list a renamed or deleted rule lingers in
# $CLAUDE_DIR forever — and rules keep loading into every session.
# ---------------------------------------------------------------------------
STALE_FILES=(
    "rules/quality-workflow.md"         # merged into CLAUDE.md
    "rules/remote-and-voice.md"         # moved to repo docs/reference/
    "rules/reliability.md"              # moved to commands/plan/references/
    "hooks/end-of-turn.sh"              # unwired stub, deleted from repo
    "rules/ecosystem-tools.md"          # always-loaded rule → README "Ecosystem" section
    "rules/definition-of-done.md"       # duplicate of polish/references/definition-of-done.md
    "hooks/block-dangerous-commands.sh" # merged into pretooluse-bash.sh
    "hooks/pre-commit-gate.sh"          # merged into pretooluse-bash.sh
    "statusline_command.py"             # old Python statusline entry point
    "rules/git.md"                      # merged into CLAUDE.md
    "agents/python-backend.md"          # unused stub, deleted
    "agents/react-frontend.md"          # unused stub, deleted
    "agents/debug-specialist.md"        # replaced by the systematic-debugging skill
    "hooks/session-start-prune-markers.sh" # markers moved into .git; nothing to prune
)
for stale in "${STALE_FILES[@]}"; do
    if [ -f "$CLAUDE_DIR/$stale" ] || [ -L "$CLAUDE_DIR/$stale" ]; then
        echo "  🧹 Removing stale $stale"
        rm -f "$CLAUDE_DIR/$stale"
    fi
done

# Symlinks under statusline/ (or the dir itself as a symlink) point into another
# config dir; a copy through them would overwrite that target's files.
STATUSLINE_DIR="$CLAUDE_DIR/statusline"
if [ -L "$STATUSLINE_DIR" ]; then
    echo "  🧹 Removing symlinked statusline/"
    rm -f "$STATUSLINE_DIR"
elif [ -d "$STATUSLINE_DIR" ]; then
    while IFS= read -r link; do
        echo "  🧹 Removing symlink ${link#"$CLAUDE_DIR"/}"
        rm -f "$link"
    done < <(find "$STATUSLINE_DIR" -type l)
fi

# ---------------------------------------------------------------------------
# 2. Stage and render the repo files.
# ---------------------------------------------------------------------------
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/my-claude-stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

mkdir -p "$STAGE"/{agents,hooks,commands,rules,statusline}
cp "$CONFIG_SOURCE/CLAUDE.md" "$CONFIG_SOURCE/PERMISSIONS-GUIDE.md" \
   "$CONFIG_SOURCE/README.md" "$CONFIG_SOURCE/settings.json" "$STAGE/"
for f in "$CONFIG_SOURCE"/rules/*.md "$CONFIG_SOURCE"/agents/*.md; do
    if [ -f "$f" ]; then cp "$f" "$STAGE/$(basename "$(dirname "$f")")/"; fi
done
if [ -d "$SCRIPT_DIR/hooks" ]; then
    cp -R "$SCRIPT_DIR/hooks/." "$STAGE/hooks/"
fi
for skill_dir in "$SCRIPT_DIR"/skills/*/; do
    if [ -d "$skill_dir" ]; then cp -R "${skill_dir%/}" "$STAGE/commands/"; fi
done
if [ -f "$CONFIG_SOURCE/statusline/statusline.sh" ]; then
    cp "$CONFIG_SOURCE/statusline/statusline.sh" "$STAGE/statusline/"
fi

python3 - "$STAGE" "$CLAUDE_DIR_TILDE" "$CLAUDE_DIR_HOMEVAR" <<'PYEOF'
import os, sys
stage, tilde, homevar = sys.argv[1:4]
# `~/.claude/plans` stays shared across targets: plans are Bash-writable there
# and every config dir's skills read the same plan files.
KEEP = ("~/.claude/plans", "\x00KEEP_PLANS\x00")
for root, _dirs, files in os.walk(stage):
    for name in files:
        if not (name.endswith((".md", ".sh", ".py")) or name == "settings.json"):
            continue
        path = os.path.join(root, name)
        with open(path, encoding="utf-8", errors="surrogateescape") as fh:
            src = fh.read()
        out = src.replace(*KEEP)
        out = out.replace("~/.claude/", tilde + "/").replace("$HOME/.claude/", homevar + "/")
        out = out.replace(KEEP[1], KEEP[0])
        if out != src:
            with open(path, "w", encoding="utf-8", errors="surrogateescape") as fh:
                fh.write(out)
PYEOF

# ---------------------------------------------------------------------------
# 3. Build settings.json in staging: overlay patch, then live skillOverrides.
# ---------------------------------------------------------------------------
PATCH_FILE=""
if [ -n "$OVERLAY_DIR" ] && [ -f "$OVERLAY_DIR/settings.patch.json" ]; then
    PATCH_FILE="$OVERLAY_DIR/settings.patch.json"
    echo "  🧩 Applying overlay settings patch from ${OVERLAY_DIR#"$SCRIPT_DIR"/}"
fi
LIVE_SETTINGS=""
[ -f "$CLAUDE_DIR/settings.json" ] && LIVE_SETTINGS="$CLAUDE_DIR/settings.json"

python3 - "$STAGE/settings.json" "$PATCH_FILE" "$LIVE_SETTINGS" "$SCRIPT_DIR/skills" <<'PYEOF'
import json, os, sys
settings_path, patch_path, live_path, repo_skills_dir = sys.argv[1:5]

with open(settings_path, encoding="utf-8") as fh:
    settings = json.load(fh)

# Overlay patch rules: objects merge recursively; these arrays are concatenated
# and de-duplicated; every other array is replaced; a key set to null is deleted.
CONCAT = {
    ("permissions", "allow"), ("permissions", "ask"), ("permissions", "deny"),
    ("autoMode", "environment"), ("autoMode", "allow"),
    ("autoMode", "soft_deny"), ("autoMode", "hard_deny"),
}

def merge(base, patch, path=()):
    for key, val in patch.items():
        here = path + (key,)
        if val is None:
            base.pop(key, None)
        elif isinstance(val, dict):
            if not isinstance(base.get(key), dict):
                base[key] = {}
            merge(base[key], val, here)
        elif here in CONCAT and isinstance(val, list) and isinstance(base.get(key), list):
            out = list(base[key])
            for item in val:
                if item not in out:
                    out.append(item)
            base[key] = out
        else:
            base[key] = val

if patch_path:
    with open(patch_path, encoding="utf-8") as fh:
        merge(settings, json.load(fh))

# Live skillOverrides: the installer writes settings.json whole, so without this
# merge visibility settings for skills this repo does not own (externally
# provisioned skills, synced claude.ai skills, /skills toggles) would be lost,
# re-enabling every one of them and blowing the skill-listing budget.
live = {}
if live_path:
    try:
        with open(live_path, encoding="utf-8") as fh:
            live = json.load(fh).get("skillOverrides", {}) or {}
    except Exception:
        live = {}

repo_owned = {
    name for name in os.listdir(repo_skills_dir)
    if os.path.isfile(os.path.join(repo_skills_dir, name, "SKILL.md"))
} if os.path.isdir(repo_skills_dir) else set()

repo_declared = settings.get("skillOverrides", {})
merged = {k: v for k, v in live.items() if k not in repo_owned}
merged.update(repo_declared)
if merged:
    settings["skillOverrides"] = dict(sorted(merged.items()))
    kept = sorted(k for k in live if k not in repo_owned and k not in repo_declared)
    if kept:
        print("  🧩 Preserved skillOverrides for %d non-repo skill(s)" % len(kept),
              file=sys.stderr)

# The repo owns its own skills, so a local toggle of a repo-owned skill is
# reverted. Say so rather than dropping it silently.
reverted = sorted(
    k for k, v in live.items()
    if k in repo_owned and repo_declared.get(k, "on") != v
)
if reverted:
    print("  ↩️  Reset %s to the repo value (the repo owns its own skills; "
          "edit config/settings.json to change)" % ", ".join(reverted),
          file=sys.stderr)

# Hooks arrays are replaced, not concatenated, so an overlay that sets
# hooks.PreToolUse could silently drop the secret blocker and commit gate.
pre = settings.get("hooks", {}).get("PreToolUse", []) or []
commands = " ".join(h.get("command", "") for entry in pre for h in entry.get("hooks", []))
missing = [h for h in ("pretooluse-bash.sh", "block-secrets-wrapper.sh") if h not in commands]
if missing:
    sys.exit("  ❌ Merged settings no longer wire %s in hooks.PreToolUse; "
             "an overlay that sets hooks must repeat the repo hooks" % ", ".join(missing))

# ensure_ascii=False keeps the em-dashes in the Auto Mode prose as-is; escaping
# them would make every later install see a diff that is not there.
with open(settings_path, "w", encoding="utf-8") as fh:
    json.dump(settings, fh, indent=2, ensure_ascii=False)
    fh.write("\n")
PYEOF

# Per-target identity overlay (if present): splice identity.json's environment
# lines between the identity markers in the staged settings.json.
if [ -f "$CLAUDE_DIR/identity.json" ]; then
    echo "  🪪 Applying identity overlay from identity.json"
    python3 - "$CLAUDE_DIR/identity.json" > "$STAGE/identity-block" <<'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    ident = json.load(f)
lines = ident.get("environment_extras", [])
if not lines:
    name = ident.get("name", "")
    email = ident.get("email", "")
    lines = [f"Developer: {name} ({email}), individual developer."]
indent = "      "
print("\n".join(f'{indent}{json.dumps(line)},' for line in lines))
PYEOF
    awk -v blockfile="$STAGE/identity-block" '
        /--- identity block start \(managed by make set-identity\) ---/ {
            print
            while ((getline line < blockfile) > 0) print line
            close(blockfile)
            in_block = 1
            next
        }
        /--- identity block end ---/ {
            in_block = 0
            print
            next
        }
        !in_block { print }
    ' "$STAGE/settings.json" > "$STAGE/settings.identity"
    if python3 -c 'import json, sys; json.load(open(sys.argv[1]))' "$STAGE/settings.identity" 2>/dev/null; then
        mv "$STAGE/settings.identity" "$STAGE/settings.json"
    else
        echo "  ❌ Identity overlay produced invalid JSON — skipping it" >&2
        rm -f "$STAGE/settings.identity"
    fi
    rm -f "$STAGE/identity-block"
fi

# Point statusLine at the deployed script. JSON load/mutate/dump, not text
# splicing, because the statusLine object spans multiple lines.
python3 - "$STAGE/settings.json" "$CLAUDE_DIR_TILDE" <<'PYEOF'
import json, sys
path, target = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as f:
    s = json.load(f)
s["statusLine"] = {
    "type": "command",
    "command": f"bash {target}/statusline/statusline.sh",
    # Event-driven updates go quiet while background subagents run, so keep a
    # timer to refresh git state and quota during idle stretches.
    "refreshInterval": 5,
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(s, f, indent=2, ensure_ascii=False)
    f.write("\n")
PYEOF

# ---------------------------------------------------------------------------
# 4. Overlay skills, rules and CLAUDE.md appendix. Overlay content is never
# rendered: paths in it are written as they must appear in the target.
# ---------------------------------------------------------------------------
if [ -n "$OVERLAY_DIR" ]; then
    for skill_dir in "$OVERLAY_DIR"/skills/*/; do
        if [ -d "$skill_dir" ]; then
            name="$(basename "$skill_dir")"
            rm -rf "${STAGE:?}/commands/$name"
            cp -R "${skill_dir%/}" "$STAGE/commands/"
        fi
    done
    for f in "$OVERLAY_DIR"/rules/*.md; do
        if [ -f "$f" ]; then cp "$f" "$STAGE/rules/"; fi
    done
    if [ -f "$OVERLAY_DIR/CLAUDE.append.md" ]; then
        printf '\n' >> "$STAGE/CLAUDE.md"
        cat "$OVERLAY_DIR/CLAUDE.append.md" >> "$STAGE/CLAUDE.md"
    fi
fi

# ---------------------------------------------------------------------------
# 5. Compare staging against the target and copy.
# ---------------------------------------------------------------------------
copy_if_missing() {
    local src="$1"
    local dest="$2"
    local name="$3"

    # Replace a symlink rather than writing through it into another config dir.
    if [ -L "$dest" ]; then
        rm -f "$dest"
    fi

    if [ ! -f "$dest" ]; then
        echo "  📄 Copying $name"
        cp "$src" "$dest"
        return
    fi

    local src_hash dest_hash
    src_hash="$(shasum -a 256 "$src" | cut -d' ' -f1)"
    dest_hash="$(shasum -a 256 "$dest" | cut -d' ' -f1)"

    if [ "$src_hash" = "$dest_hash" ]; then
        echo "  ✅ $name up to date"
        return
    fi

    # settings.json: Claude Code rewrites it with its own key order (e.g. /skills
    # appends to skillOverrides), so equal JSON with different bytes is not drift.
    if [ "$name" = "settings.json" ] && python3 -c '
import json, sys
sys.exit(0 if json.load(open(sys.argv[1])) == json.load(open(sys.argv[2])) else 1)
' "$src" "$dest" 2>/dev/null; then
        echo "  ✅ $name up to date (same JSON, different key order)"
        return
    fi

    echo ""
    echo "  ⚠️  $name differs from repo version:"
    echo "  ────────────────────────────────────"
    diff --color=auto -u "$dest" "$src" | head -40 || true
    echo "  ────────────────────────────────────"
    echo ""

    if [ "${FORCE_UPDATE:-}" = "1" ]; then
        echo "  🔄 Overwriting $name (FORCE_UPDATE=1)"
        cp "$src" "$dest"
        return
    fi

    read -rp "  Overwrite local $name with repo version? [y/N/d(iff)] " choice
    case "$choice" in
        y|Y)
            echo "  🔄 Overwriting $name"
            cp "$src" "$dest"
            ;;
        d|D)
            diff --color=auto -u "$dest" "$src" || true
            read -rp "  Overwrite? [y/N] " confirm
            case "$confirm" in
                y|Y) echo "  🔄 Overwriting $name"; cp "$src" "$dest" ;;
                *)   echo "  ⏭️  Keeping local $name" ;;
            esac
            ;;
        *)
            echo "  ⏭️  Keeping local $name"
            ;;
    esac
}

while IFS= read -r -u3 src; do
    rel="${src#"$STAGE"/}"
    dest="$CLAUDE_DIR/$rel"
    mkdir -p "$(dirname "$dest")"
    case "$rel" in
        statusline/*)
            # Always overwritten: this is routing logic, not user-tunable config.
            rm -f "$dest"
            cp "$src" "$dest"
            ;;
        *)
            copy_if_missing "$src" "$dest" "$rel"
            ;;
    esac
    case "$rel" in
        hooks/*|statusline/*.sh) chmod +x "$dest" ;;
    esac
done 3< <(find "$STAGE" -type f | LC_ALL=C sort)

# ---------------------------------------------------------------------------
# Report leftovers from the removed statusline backends. Deleting a user's
# files without asking is not this script's job — print the commands instead.
# ---------------------------------------------------------------------------
stale_found=0
stale_report() {
    if [ "$stale_found" -eq 0 ]; then
        echo ""
        echo "  🧹 Leftovers from the previous statusline backends were found."
        echo "     They are inert (nothing references them). To reclaim the space:"
        echo ""
        stale_found=1
    fi
    echo "       rm -rf $1"
}
for stale in \
    "$STATUSLINE_DIR/statusline.sh.bak" \
    "$STATUSLINE_DIR/lib" \
    "$STATUSLINE_DIR/examples" \
    "$STATUSLINE_DIR/Config.toml" \
    "$STATUSLINE_DIR/statusline-wrapper.sh" \
    "$STATUSLINE_DIR/version.txt" \
    "$STATUSLINE_DIR/themes.py" \
    "$STATUSLINE_DIR/.Config.cache.sh" \
    "$STATUSLINE_DIR/.Config.checksum" \
    "$CLAUDE_DIR/statusline-choice"
do
    if [ -e "$stale" ] || [ -L "$stale" ]; then
        stale_report "$stale"
    fi
done
for ext in "$CLAUDE_DIR"/external/yet-another-statusline-*; do
    if [ -e "$ext" ]; then
        stale_report "$ext"
    fi
done
if [ "$stale_found" -eq 1 ]; then
    echo ""
fi

echo ""
echo "✅ my-claude installation complete!"
echo ""
echo "Configuration: $CLAUDE_DIR/"
echo "Development standards: $CLAUDE_DIR/CLAUDE.md"
echo "Rules (auto-loaded): $CLAUDE_DIR/rules/"
echo ""
echo "Available agents:"
for agent in "$CLAUDE_DIR/agents/"*.md; do
    if [ -f "$agent" ]; then
        echo "  - $(basename "$agent" .md)"
    fi
done
echo ""
echo "Available skills (/slash commands):"
for skill_dir in "$CLAUDE_DIR/commands/"*/; do
    if [ -d "$skill_dir" ]; then
        echo "  - /$(basename "$skill_dir")"
    fi
done
echo ""
