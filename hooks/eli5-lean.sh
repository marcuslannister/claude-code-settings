#!/usr/bin/env bash
# SessionStart: make the eli5 plugin skill manual-only, so its description does
# not load in every session. /eli5 still works. skillOverrides in settings.json
# does not apply to plugin skills, and plugin updates replace the file, so this
# runs every session and reapplies the frontmatter line.
# shortcut: matches the exact `name: eli5` line inside the opening frontmatter;
# if upstream changes the layout, the script exits 1 so updaters warn.
set -euo pipefail
d=${BASH_SOURCE[0]%/*}; [[ $d == "${BASH_SOURCE[0]}" ]] && d=. # a bare script name has no slash to cut
source "$d/lib.sh" # jq -b and the direct Scoop jq on Windows, and the fast path below

installed="$HOME/.claude/plugins/installed_plugins.json"
[ -f "$installed" ] || exit 0
root="$(jq -r '.plugins["eli5@claude-community"][0].installPath // empty' "$installed" 2>/dev/null || true)"
file="$root/skills/eli5/SKILL.md"
[ -n "$root" ] && [ -f "$file" ] || exit 0
rc=0
patch_skill_manual "$file" "name: eli5" eli5-lean || rc=$?
case "$rc" in
  0) ;;
  2) exit 1 ;;
  *) exit "$rc" ;;
esac
