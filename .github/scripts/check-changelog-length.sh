#!/usr/bin/env bash
# Fail when a git range adds a CHANGELOG.md bullet longer than the limit.
# Usage: check-changelog-length.sh <base>..<head> or <base>...<head>
# Only added lines count, so old long bullets do not fail every run.
# shortcut: length is in characters only in a UTF-8 locale (bytes in the C locale), fine for a limit this loose.
set -euo pipefail

limit=400
range=${1:?usage: check-changelog-length.sh <base>..<head>}
base=${range%%.*}

# A new branch has an all-zero "before" sha: there is nothing to compare with.
case "$base" in
  *[!0]*) ;;
  *) echo "Skip: no base commit in range $range."; exit 0 ;;
esac
# A force push can drop the old commit from the clone. Warn, because a skip hides the check.
if ! git rev-parse --verify --quiet "$base^{commit}" >/dev/null; then
  echo "::warning::Skip: base commit $base is not in this clone, so the added bullets were not checked."
  exit 0
fi

# Run git diff on its own, not inside the loop: a failed diff (for example a bad head)
# must stop the check with an error, not end the loop and print OK.
diff=$(git diff --unified=0 --no-color "$range" -- CHANGELOG.md) || {
  echo "::error::git diff failed for range $range, so the added bullets were not checked."
  exit 1
}

bad=0
while IFS= read -r line; do
  [[ $line == "+- "* ]] || continue
  line=${line#+}
  line=${line%$'\r'}
  if [ "${#line}" -gt "$limit" ]; then
    bad=$((bad + 1))
    echo "::error file=CHANGELOG.md::Added bullet is ${#line} characters (limit $limit): ${line:0:80}"
  fi
done <<<"$diff"

if [ "$bad" -gt 0 ]; then
  echo "::error::$bad CHANGELOG.md bullet(s) over $limit characters. Cut each to one line. Reason: the changelog rule is one-line bullets."
  exit 1
fi
echo "OK: no added CHANGELOG.md bullet over $limit characters in $range."
