#!/usr/bin/env bash
# SessionStart: make the ponytail helper skills manual-only, so their
# descriptions do not load in every session. /ponytail-help and the others
# still work. skillOverrides in settings.json does not apply to plugin
# skills, and plugin updates replace the files, so this runs every session
# and reapplies the frontmatter line.
# shortcut: matches the exact `name: <skill>` line inside the opening
# frontmatter; if upstream changes the layout, the script exits 1 so updaters warn.
set -euo pipefail
d=${BASH_SOURCE[0]%/*}; [[ $d == "${BASH_SOURCE[0]}" ]] && d=. # a bare script name has no slash to cut
source "$d/lib.sh" # jq -b and the direct Scoop jq on Windows, and the fast path below

installed="$HOME/.claude/plugins/installed_plugins.json"
[ -f "$installed" ] || exit 0
root="$(jq -r '.plugins["ponytail@ponytail"][0].installPath // empty' "$installed" 2>/dev/null || true)"
[ -n "$root" ] && [ -d "$root/skills" ] || exit 0

missed=0
for skill in ponytail-gain ponytail-help ponytail-debt ponytail-audit; do
  file="$root/skills/$skill/SKILL.md"
  [ -f "$file" ] || continue
  rc=0
  patch_skill_manual "$file" "name: $skill" ponytail-lean || rc=$?
  case "$rc" in
    0) ;;
    2) missed=1 ;;
    *) exit "$rc" ;;
  esac
done

# Remove the UserPromptSubmit hook: for a normal prompt it only starts Node, and on Windows each start is slow.
# Claude Code reads hooks before SessionStart runs, so after a plugin update one session still runs it.
# shortcut: .ponytail-active then keeps the start level, so subagents, the status line, and compaction miss a
# mid-session /ponytail switch or stop, and `/ponytail band ...` and `/ponytail default <mode>` do nothing;
# restore the hook if you need them.
hooks="$root/hooks/claude-codex-hooks.json"
txt=""
[ -f "$hooks" ] && { IFS= read -r -d '' txt < "$hooks" || true; } # a builtin, so a patched file starts no program
if [[ $txt == *'"UserPromptSubmit"'* ]]; then
  tmp="$(mktemp "$hooks.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  cp -p "$hooks" "$tmp"
  # An error when the key is elsewhere, so a new upstream layout warns once instead of a rewrite every session.
  if jq 'if .hooks | has("UserPromptSubmit") then del(.hooks.UserPromptSubmit) else error("not in .hooks") end' \
    "$hooks" > "$tmp"; then
    mv -f "$tmp" "$hooks"
  else
    printf 'ponytail-lean: cannot remove UserPromptSubmit from %s\n' "$hooks" >&2; missed=1
  fi
fi
exit "$missed"
