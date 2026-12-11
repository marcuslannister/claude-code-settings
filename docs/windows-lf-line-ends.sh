#!/bin/bash
# Gives the .sh files of this checkout and of ~/.claude/hooks and ~/.claude/status-line LF line ends, then checks them.
# Runbook: docs/windows-lf-line-ends.md. Changes only line ends; stops before any change if the checkout has tracked changes.
set -u
repo=$(cd "$(dirname "$0")/.." && pwd) || exit 1
backup=/tmp/claude-hooks-backup
live=("$HOME"/.claude/hooks/*.sh "$HOME"/.claude/status-line/*.sh)

# Lists the files that hold a CR byte. Git Bash grep cannot find CRs, so count bytes.
with_cr() { local f; for f in "$@"; do [ "$(tr -cd '\r' < "$f" | wc -c)" -gt 0 ] && echo "$f"; done; return 0; }
# `cat >` writes into the same file, so its mode stays.
to_lf() { local f; for f in "$@"; do tr -d '\r' < "$f" > "$f.lf" && cat "$f.lf" > "$f" && rm -f "$f.lf" || return 1; done; }

cd "$repo" || exit 1
grep -qx '\*\.sh text eol=lf' .gitattributes 2> /dev/null || { echo "STOP: .gitattributes has no '*.sh text eol=lf'; run git pull first"; exit 1; }
changes=$(git status --porcelain --untracked-files=no)
[ -z "$changes" ] || { printf 'STOP: tracked changes in %s:\n%s\n' "$repo" "$changes"; exit 1; }
repo_sh=()
while IFS= read -r f; do repo_sh+=("$repo/$f"); done < <(git ls-files '*.sh')

echo "HEAD $(git rev-parse --short HEAD)"
echo "before: $(with_cr "${repo_sh[@]}" | wc -l) repository and $(with_cr "${live[@]}" | wc -l) live .sh files with CR"

to_lf "${repo_sh[@]}" || { echo "FAIL: converting the repository files"; exit 1; }
# The blobs stay the same, but Git reads a new size as a change; `git add` only records the new stat data.
git add -- "${repo_sh[@]}" || { echo "FAIL: git add of the converted files"; exit 1; }
mkdir -p "$backup" && cp -rp "$HOME/.claude/hooks" "$HOME/.claude/status-line" "$backup/" || { echo "FAIL: backup"; exit 1; }
echo "backup: $backup"
to_lf "${live[@]}" || { echo "FAIL: converting the live files; restore: cp -rp $backup/. ~/.claude/"; exit 1; }

fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; else echo "FAIL $1: $2"; fail=1; fi; }
left=$(with_cr "${repo_sh[@]}" "${live[@]}")
check "no CR left" "${left:-ok}"
changes=$(git status --porcelain --untracked-files=no)
check "checkout still clean" "${changes:-ok}"
bad=$(for f in "${live[@]}"; do bash -n "$f" 2>&1 || echo "$f"; done)
check "bash -n on live files" "${bad:-ok}"
out=$(printf '%s' '{"tool_name":"Edit","tool_input":{"file_path":"/tmp/plain.md"}}' | bash "$HOME/.claude/hooks/block-skill-copy-edit.sh")
case $out in *allow*) check "block-skill-copy-edit hook runs" ok ;; *) check "block-skill-copy-edit hook runs" "output: ${out:-none}" ;; esac

# Information, not a failure: a live file that is older or newer than the checkout differs in content, not only in line ends.
differ=$(for d in hooks status-line; do diff -rq "$HOME/.claude/$d" "$repo/$d"; done | grep '\.sh differ')
echo "INFO live .sh files whose content differs from the checkout: ${differ:-none}"

[ "$fail" = 0 ] || echo "restore the live copy: cp -rp $backup/. ~/.claude/"
exit "$fail"
