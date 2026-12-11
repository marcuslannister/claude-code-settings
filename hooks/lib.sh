#!/bin/bash
# Shared helpers for Claude Code hooks and the status line.

# Windows: a native jq.exe writes CRLF for every newline, which breaks line
# parsing and shell arithmetic. -b keeps LF.
# A Scoop shim (scoop/shims/jq.exe) starts the real jq.exe as a second process, and every hook runs jq.
# The app folder goes first on PATH, so one call starts one process.
# shortcut: only jq, and only the user's Scoop root ($SCOOP, else $HOME/scoop); add python3, or a global install, when a hook needs it.
# Sets SCOOP_ROOT. A Windows path (D:\Scoop, D:/Scoop) becomes the Git Bash form (/d/Scoop) in pure bash: no cygpath,
# because a process start is the cost that this saves. The drive letter is lower-cased without bash 4 `${c,,}` (macOS has 3.2).
scoop_root() {
  local re='^([A-Za-z]):[\\/](.*)$' lo=abcdefghijklmnopqrstuvwxyz up=ABCDEFGHIJKLMNOPQRSTUVWXYZ c pre
  SCOOP_ROOT=${SCOOP:-$HOME/scoop}
  if [[ $SCOOP_ROOT =~ $re ]]; then
    c=${BASH_REMATCH[1]} SCOOP_ROOT=${BASH_REMATCH[2]//\\//}
    if [[ $up == *"$c"* ]]; then pre=${up%%"$c"*}; c=${lo:${#pre}:1}; fi
    SCOOP_ROOT=/$c/$SCOOP_ROOT
  fi
}
case $OSTYPE in msys* | cygwin*)
  jq() { command jq -b "$@"; }
  scoop_root
  [[ -x $SCOOP_ROOT/apps/jq/current/jq.exe ]] && PATH=$SCOOP_ROOT/apps/jq/current:$PATH
  ;;
esac

# True when the opening frontmatter of FILE (line 1 `---` up to the next `---`) has the exact line NAME
# and the line `disable-model-invocation: true`: the lean hooks already patched it, so they skip mktemp,
# cp, and awk. It takes the same facts as their awk pass (exit 3), so a file that pass rejects is not
# skipped. A file it cannot decide on (no closing `---`, or a last line with no newline) returns 1,
# and the awk pass decides.
frontmatter_already_manual() {
  local line n=0 name=0 flag=0
  while IFS= read -r line; do
    n=$((n + 1))
    if ((n == 1)); then [[ $line == --- ]] || return 1; continue; fi
    case $line in
      ---) ((name && flag)); return ;;
      "$2") name=1 ;;
      'disable-model-invocation: true') flag=1 ;;
    esac
  done < "$1"
  return 1
}

# Adds `disable-model-invocation: true` right after NAME_LINE in the opening frontmatter of FILE.
# Returns 0 when already manual or patched, 2 when NAME_LINE/frontmatter is missing (warns on stderr),
# and non-zero on any other error. Cleans up its temp file on every path.
patch_skill_manual() {
  local file=$1 name_line=$2 caller=$3 tmp rc=0
  frontmatter_already_manual "$file" "$name_line" && return 0
  tmp=$(mktemp "$file.XXXXXX") || return 1
  cp -p "$file" "$tmp" || { rm -f "$tmp"; return 1; }
  awk -v n="$name_line" '
    { l[NR] = $0 }
    NR == 1 && $0 != "---" { bad = 1 }
    NR > 1 && !end && $0 == "---" { end = NR }
    !end && $0 == n { name = NR }
    !end && $0 == "disable-model-invocation: true" { flag = 1 }
    END {
      if (bad || !end || !name) exit 2
      if (flag) exit 3
      for (i = 1; i <= NR; i++) { print l[i]; if (i == name) print "disable-model-invocation: true" }
    }
  ' "$file" > "$tmp" || rc=$?
  case $rc in
    0) mv -f "$tmp" "$file" ;;
    3) rm -f "$tmp"; rc=0 ;;
    2) rm -f "$tmp"; printf '%s: no name line in the frontmatter of %s; patch skipped\n' "$caller" "$file" >&2 ;;
    *) rm -f "$tmp" ;;
  esac
  return "$rc"
}

# Constant payload, so an allow decision spawns no jq.
guard_allow() {
  echo '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}'
  exit 0
}
