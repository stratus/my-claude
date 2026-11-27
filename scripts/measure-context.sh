#!/usr/bin/env bash
# measure-context.sh <config-dir> <cwd>
#
# Estimates always-loaded instruction bytes for a session started in <cwd> with
# <config-dir> as the config dir: the config dir's CLAUDE.md and unscoped rules
# (no `paths:` frontmatter key), plus CLAUDE.md, .claude/CLAUDE.md and unscoped
# .claude/rules/*.md in <cwd> and every ancestor. Files matched by
# claudeMdExcludes in <config-dir>/settings.json are listed as excluded.
#
# The cwd project's own files (its git toplevel's CLAUDE.md and .claude/) belong
# to that project, not to this config, so they are listed but not counted.
# Estimate only; /context in a live session is authoritative.
set -euo pipefail

cfg="${1:?usage: measure-context.sh <config-dir> <cwd>}"
cwd="${2:?usage: measure-context.sh <config-dir> <cwd>}"
cfg="$(cd "$cfg" && pwd)"
cwd="$(cd "$cwd" && pwd)"
project="$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null || echo "$cwd")"

excludes=()
if [[ -f "$cfg/settings.json" ]] && command -v jq >/dev/null; then
  while IFS= read -r g; do
    [[ -n "$g" ]] && excludes+=("${g/#\~/$HOME}")
  done < <(jq -r '.claudeMdExcludes // [] | .[]' "$cfg/settings.json")
fi

is_excluded() {
  local f="$1" g
  for g in "${excludes[@]+"${excludes[@]}"}"; do
    # shellcheck disable=SC2053  # glob match intended
    [[ "$f" == $g ]] && return 0
  done
  return 1
}

unscoped() { ! head -10 "$1" | grep -q '^paths:'; }

candidates=("$cfg/CLAUDE.md")
for f in "$cfg"/rules/*.md; do [[ -f "$f" ]] && unscoped "$f" && candidates+=("$f"); done

d="$cwd"
while :; do
  for f in "$d/CLAUDE.md" "$d/.claude/CLAUDE.md"; do candidates+=("$f"); done
  if [[ -d "$d/.claude/rules" ]]; then
    for f in "$d"/.claude/rules/*.md; do [[ -f "$f" ]] && unscoped "$f" && candidates+=("$f"); done
  fi
  [[ "$d" == "/" ]] && break
  d="$(dirname "$d")"
done

total=0
seen=$'\n'   # newline-delimited list; bash 3.2 (macOS) has no associative arrays
for f in "${candidates[@]}"; do
  [[ -f "$f" ]] || continue
  real="$(cd "$(dirname "$f")" && pwd)/$(basename "$f")"
  [[ "$seen" == *$'\n'"$real"$'\n'* ]] && continue
  seen+="$real"$'\n'
  if is_excluded "$real"; then
    printf '%8s  %s (excluded)\n' "-" "${real/#$HOME/~}"
    continue
  fi
  b=$(wc -c < "$f" | tr -d ' ')
  case "$real" in
    "$project/CLAUDE.md"|"$project/.claude/"*)
      printf '%8d  %s (project, not counted)\n' "$b" "${real/#$HOME/~}"
      continue
      ;;
  esac
  total=$((total + b))
  printf '%8d  %s\n' "$b" "${real/#$HOME/~}"
done
printf '%8d  TOTAL\n' "$total"
