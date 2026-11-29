#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

input="$(cat)"
tool_name="$(jq -r '.tool_name // empty' <<<"$input")"

# Gate: only act on shell-running tools. Catches future tool names
# (Shell, Exec, mcp__*-shell-*, mcp__*-exec-*) without needing matcher updates.
case "$tool_name" in
  Bash|Shell|Exec) ;;
  *[Ss]hell*|*[Ee]xec*) ;;
  *) guard_allow ;;
esac

command="$(jq -r '.tool_input.command // empty' <<<"$input")"

[ -z "$command" ] && guard_allow
read_command "$input"

# A modern tool that is not installed gets no rewrite and no deny: the classic
# command runs. Without this check the agent gets `sd: command not found`.
have() { command -v "$1" >/dev/null 2>&1; }

rewrite_known_command() {
  local find_re='^find[[:space:]]+([^[:space:];|&]+)[[:space:]]+-name[[:space:]]+([^[:space:];|&]+)$'
  local sed_re="^sed[[:space:]]+-i[[:space:]]+'?s/([^/[:space:]]+)/([^/[:space:]]+)/'?[[:space:]]+([^[:space:];|&]+)$"

  # A plain `ls` with only l/a/A/1/h flags and one simple path maps to eza.
  # -h is dropped (eza -h means --header); any other ls form runs as typed.
  local ls_re='^ls([[:space:]]+-[lahA1]+)?([[:space:]]+[A-Za-z0-9_./~][A-Za-z0-9_./~-]*)?$'
  if have eza && [[ "$command" =~ $ls_re ]]; then
    local ls_flags=${BASH_REMATCH[1]//[[:space:]]/} ls_path=${BASH_REMATCH[2]//[[:space:]]/}
    ls_flags=${ls_flags//h/}
    ls_flags=${ls_flags//A/a}
    [[ $ls_flags == - ]] && ls_flags=""
    guard_rewrite "eza${ls_flags:+ $ls_flags}${ls_path:+ $ls_path}"
  fi
  if have fd && [[ "$command" =~ $find_re ]]; then
    guard_rewrite "fd --glob ${BASH_REMATCH[2]} ${BASH_REMATCH[1]}"
  fi
  if have sd && [[ "$command" =~ $sed_re ]]; then
    guard_rewrite "sd '${BASH_REMATCH[1]}' '${BASH_REMATCH[2]}' ${BASH_REMATCH[3]}"
  fi

  # GNU `stat -f` prints file system status; the BSD stat in /usr/bin on macOS reads the format as meant.
  # A rewrite answers allow and skips the permission prompt, so only one simple command qualifies:
  # no separator, substitution, redirect, or newline. Any other form reaches the deny below.
  # HOOK_BSD_STAT lets the tests choose the BSD binary.
  local bsd_stat=${HOOK_BSD_STAT:-/usr/bin/stat}
  local stat_re='^stat([[:blank:]]+-[A-Za-z]*f[[:blank:]][^;&|()`$<>'$'\n'']*)$'
  if [[ "$command" =~ $stat_re ]] && stat --version >/dev/null 2>&1 \
    && [ -x "$bsd_stat" ] && ! "$bsd_stat" --version >/dev/null 2>&1; then
    guard_rewrite "$bsd_stat${BASH_REMATCH[1]}"
  fi
}

rewrite_known_command

# True when a command whose first word is sd has a newline inside quotes.
# read_command strips quoted spans, so this walks the raw command instead.
# A multi-line sd pattern can replace nothing and still exit 0.
has_multiline_sd() {
  local raw=$1 ch q="" word="" first="" i
  for ((i = 0; i < ${#raw}; i++)); do
    ch=${raw:i:1}
    if [[ -n $q ]]; then
      if [[ $ch == "$q" ]]; then q=""
      elif [[ $ch == $'\n' && $first == sd ]]; then return 0
      fi
      continue
    fi
    case $ch in
      "'"|'"') q=$ch ;;
      ';'|'&'|'|'|'('|')'|$'\n') first="" word="" ;;
      [[:space:]]) [[ -z $first && -n $word ]] && first=$word; word="" ;;
      *) word+=$ch ;;
    esac
  done
  return 1
}

if has_multiline_sd "$(strip_heredocs "$command")"; then # a heredoc body is data, so `sd '` in it is not a command
  guard_deny "Multi-line sd can replace nothing and still exit 0. Use Edit or mcp__anvil-emacs-eval__file-replace-string for multi-line text."
fi

for i in "${!SEGMENTS[@]}"; do
  # A downstream pipeline command can use grep for filtering. Commands after
  # `||` are separate decisions and remain guarded.
  [[ ${SEGMENT_SEPARATORS[$i]} == '|' || ${SEGMENT_SEPARATORS[$i]} == '|&' ]] && continue
  first=${SEGMENTS[$i]%%[[:space:]]*}
  case "$first" in
    grep)
      have rg && guard_deny "Use rg instead of grep. Example: rg -n \"pattern\" path"
      ;;
    stat)
      # GNU `stat -f` prints file system status and fails on a BSD format. BSD stat has no --version.
      # Segments drop the path, so the raw command must also name a bare stat: /usr/bin/stat on macOS is BSD.
      # shortcut: one bare `stat` anywhere keeps a /usr/bin/stat -f segment denied, refine if that blocks real work.
      bare_stat='(^|[^/[:alnum:]_.-])stat[[:space:]]'
      [[ ${SEGMENTS[$i]} =~ ^stat([[:space:]].*)?[[:space:]]-[A-Za-z]*f([[:space:]]|$) && $command =~ $bare_stat ]] && stat --version >/dev/null 2>&1 \
        && guard_deny "stat is GNU coreutils here, so \`stat -f\` prints file system status. For the modification time use \`stat -c %Y FILE\` (or \`/usr/bin/stat -f %m FILE\` on macOS). For file system status, use \`stat --file-system\`."
      ;;
  esac
done

guard_allow
