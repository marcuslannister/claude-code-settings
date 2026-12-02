#!/bin/bash
set -euo pipefail
# PreToolUse, matcher Bash: the six Bash guards in one shell with one jq call. Each guard was its
# own process that sourced lib.sh and ran jq again, and a process start is slow on Windows.
# The order is the order the guards had in settings.json: block-git-destructive, block-env-dump,
# block-secret-file-read, enforce-modern-cli, gh-json, redirect-to-anvil. The first guard that
# denies or rewrites ends the run (guard_deny and guard_rewrite exit). A guard that allows returns,
# so the next one runs. A rewrite ends the run too, so it must not hide a deny of a later guard. No
# command is known that both match, and test-hooks.sh compares every answer with all six guards.
# Each function is the body of the script of the same name. Those scripts stay as the reference,
# and test-hooks.sh checks that this script answers as they do: change both together.
# Every guard ends with `return 0`, because a status 1 from its last test would stop `set -e`.
# The guards are written for case-sensitive `=~`, `==`, and `case`; an exported BASHOPTS (bash 4.1 and later) or `bash -O` can turn nocasematch on.
shopt -u nocasematch
d=${BASH_SOURCE[0]%/*}; [[ $d == "${BASH_SOURCE[0]}" ]] && d=.
source "$d/lib.sh"

IFS= read -r -d '' input || : # no cat; read hits end of input and returns 1
# Line 1 of out is the tool name. Line 2 is "1" and the command when .tool_input.command is a string, else "0".
# An empty command counts only for the Bash tool.
out=$(jq -r '(.tool_name // "") as $t | $t, (.tool_input.command | if type != "string" or (. == "" and $t != "Bash") then "0" else "1" + . end)' <<<"$input") || exit 0 # bad JSON, no jq
# No event (empty, blank, or null input), or no command in it: no decision, so the normal permission flow runs.
# Only a Bash event with a command that is present and empty is an allow.
[[ $out == *$'\n'* ]] || exit 0
tool=${out%%$'\n'*} command=${out#*$'\n'}
[[ $command == 1* ]] || exit 0
command=${command:1}
[[ -n $command ]] || guard_allow
read_command_text "$command"

# Pattern tests run in this shell: a `grep` was one program for each test, 36 for a chain of three git commands, and a
# program start is slow on Windows. A pattern matches as the `grep -E` of the script did, with three points:
#  - macOS regcomp has no `\b`, and an ERE has no look-ahead, so each `\b` of the script is written out. All of them follow a word
#    character. $eow ends a pattern or a branch: the end, or a non-word character. $sep is for `\b.*` before a text that starts
#    with a non-word character: what is between starts with a non-word character, or is empty. `^config\b.*core` needs a
#    non-word character before `.*`, because `core` starts with a word character.
#  - `grep` reads one line at a time, and `^` and `$` of `[[ =~ ]]` are the ends of the string. A segment holds no newline
#    (read_command_text splits there), so they agree. The raw command can hold one, so a pattern on it excludes it by hand.
#  - A pattern that is a variable and not quoted is a regex for `[[ =~ ]]`, and `--paginate` needs no `--` as for grep.
# `rxi` ignores case (a git config key is case-insensitive) and switches `nocasematch` off at once: it also changes `case` and `==`.
# `args` is the local of the guard that calls arg and argi.
eow='($|[^[:alnum:]_])'
sep='([^[:alnum:]_].*)?'
arg() { [[ $args =~ $1 ]]; }
rxi() { # rxi <text> <pattern>
  local rc=1
  shopt -s nocasematch
  [[ $1 =~ $2 ]] && rc=0
  shopt -u nocasematch
  return $rc
}
argi() { rxi "$args" "$1"; }

# --- block-git-destructive.sh: Git operations that need an explicit user request -------------------
git_deny() {
  guard_deny "Blocked: $1
This needs an explicit user request in the current task. Leave the work in the tree and report that it is ready."
}

git_guard() {
  local seg args tok force skip
  for seg in ${SEGMENTS[@]+"${SEGMENTS[@]}"}; do
    # `git` plus any global flags, including the ones that take a value token.
    [[ $seg =~ ^git([[:space:]]+(-[cC][[:space:]]+[^[:space:]]+|-[^[:space:]]+))*[[:space:]]+(.*)$ ]] || continue
    args=${BASH_REMATCH[3]}

    # A plain `git push` is not blocked: a hook cannot tell an authorised ship from an unprompted
    # one. A force push rewrites published history, so it is. Checked token by token, so
    # `--force-if-includes` and `push origin feature-f` pass, and `-fu` and `+branch` do not.
    if arg "^push$eow"; then
      force=
      for tok in ${args#push}; do
        case $tok in
          --force | --force-with-lease | --force-with-lease=*) force=1 ;;
          --*) ;;
          -*) [[ $tok == *f* ]] && force=1 ;;
          +*) force=1 ;;
        esac
      done
      [[ $force ]] && git_deny "\`git push\` with a force flag or a forced refspec (\`+ref\`) rewrites published history."
    fi
    arg "^reset${sep}--hard"        && git_deny "\`git reset --hard\`."
    arg "^restore$eow"              && git_deny "\`git restore\`."
    arg "^filter-(branch|repo)$eow" && git_deny "\`git filter-branch\`/\`filter-repo\` rewrites published history."
    arg "^commit${sep}--amend"      && git_deny "\`git commit --amend\`. No amend unless asked."
    # The privacy guard runs from the global core.hooksPath (agent-scripts ADR-0011). Skipping or
    # repointing hooks bypasses it. A token after -m/-F is the message or file, so `-m -n` passes.
    if arg "^commit$eow"; then
      skip=
      for tok in ${args#commit}; do
        if [[ $skip ]]; then skip=; continue; fi
        case $tok in
          --no-verify) git_deny "\`git commit --no-verify\` bypasses the privacy guard. Fix the flagged line or ask the user." ;;
          -m | -F | -c | -C) skip=1 ;;
          --*) ;;
          -*) [[ ${tok%%[mFcC]*} == *n* ]] && git_deny "\`git commit -n\` bypasses the privacy guard. Fix the flagged line or ask the user." ;;
        esac
      done
    fi
    rxi "$seg" '^git[[:space:]].*-c[[:space:]]*core\.hookspath' \
      && git_deny "\`git -c core.hooksPath\` replaces the global hooks and bypasses the privacy guard."
    # A read is `config`, only scope/display flags, the key, and nothing after it. A value, `--unset`,
    # `--add`, or `set`/`unset` leaves a token that fails it. Quote removal erases an empty or spaced
    # value (`core.hooksPath ""`), so a quote after the key, before the next command, keeps the deny.
    # The first test of the braces is the old `grep -o ... | grep -q`: a quote after the key, on its line, before `;&|)`.
    argi '^config[^[:alnum:]_].*core\.hookspath' && ! arg "^config${sep}(--get|--list|[[:space:]]get[[:space:]])" \
      && { rxi "$command" $'core\\.hookspath[^;&|)\n]*["\']' || ! argi '^config([[:space:]]+--(global|local|system|worktree|show-origin|show-scope|includes))*[[:space:]]+core\.hookspath[[:space:]]*$'; } \
      && git_deny "Changing \`core.hooksPath\` bypasses the privacy guard."
    # One exemption: removing a harness worktree (Agent isolation makes them under
    # .claude/worktrees/) is cleanup. Without --force, Git refuses to remove one with changes.
    if arg "^worktree$eow"; then
      { arg '^worktree[[:space:]]+remove[[:space:]]+([^-[:space:]][^[:space:]]*/)?\.claude/worktrees/[^/[:space:]]+/?[[:space:]]*$' \
        && ! arg '\.\.'; } \
        || git_deny "\`git worktree\`. No CLI worktree unless asked; only \`git worktree remove .claude/worktrees/<name>\` without --force is exempt."
    fi
    # `git checkout -- <path>` and `git checkout -f` discard working-tree changes, as `git restore` does.
    arg "^checkout${sep}( -- |-f$eow|--force$eow)" \
      && git_deny "\`git checkout\` with \`--\` or \`--force\` discards working-tree changes."
    # Read inside this segment only: `rebase --continue` finishes an authorised rebase, `clean -n` previews.
    arg "^rebase$eow" && ! arg "^rebase${sep}--(continue|abort|skip|quit|edit-todo)" \
      && git_deny "\`git rebase\` can rewrite published history."
    arg "^clean$eow" && ! arg "^clean${sep}(-n$eow|--dry-run)" \
      && git_deny "\`git clean\`."
  done
  return 0
}

# --- block-env-dump.sh: environment dumps and printed secret values ---------------------------------
env_deny() {
  guard_deny "Blocked: $1
$2"
}

env_guard() {
  local seg cmd args w secret_re='\$\{?[A-Za-z_]*(TOKEN|SECRET|PASSWD|PASSWORD|API_?KEY|CREDENTIAL)'
  for seg in ${SEGMENTS[@]+"${SEGMENTS[@]}"}; do
    read -r cmd args <<<"$seg"

    [[ $cmd =~ ^(echo|printf|print|cat|tee)$ && $args =~ $secret_re ]] \
      && env_deny "printing a secret variable." \
        "Never reveal a secret value, not even an internal one. Use the approved secret tools and redact the output."

    case $cmd in
      env|printenv|export|declare|typeset)
        # An option is not a target: `-0`, `-p`, and `-x` all still dump.
        for w in $args; do [[ $w == -* ]] || continue 2; done ;;
      # `set -euo pipefail` configures the shell. Bare `set` prints everything.
      set) [[ -n $args ]] && continue ;;
      *) continue ;;
    esac

    env_deny "\`$seg\` dumps the whole environment." \
      "Query the exact variable name only, for example \`printenv MY_VAR\`, and redact the value."
  done
  return 0
}

# --- block-secret-file-read.sh: printing a file that holds secrets ---------------------------------
# It reads the raw command, not the segments: read_command drops quoted text, and the reader often
# sits inside `ssh host '...'`. A `| rg -v 'SECRET|TOKEN'` filter marks the output as redacted.
secret_guard() {
  local c sq="'" name reader secret_file redacted provider_read
  # A heredoc body is data. `cat > file <<EOF` prints nothing, so its `$(...)` lines go too.
  c=$(strip_heredocs "$command" '(^|[;&|])[[:space:]]*cat[[:space:]]*>>?[[:space:]]*[^&[:space:]]')
  name="[^[:space:];&|\"$sq]*"
  reader='(^|[;&|(`[:space:]])(cat|bat|head|tail|less|more|nl)[[:space:]]+([^;&|]*[[:space:]])?'
  secret_file="$name(compose$name\\.ya?ml|\\.env$name|(secret|token|credential|passw)$name)"
  redacted='(rg|grep)[[:space:]]+-[A-Za-z]*v'
  # mihomo provider caches hold proxy passwords in quoted JSON, which a -v filter or a text mask
  # misses; checked before the -v pass. Read them through `ctl.sh <device> proxy REGEX`.
  provider_read='(^|[;&|(`[:space:]])(cat|bat|head|tail|less|more|nl|rg|grep|jq|yq|awk|sed|sd)[[:space:]]+([^;&|]*[[:space:]/])?proxy_provider/'
  if [[ $c =~ $provider_read ]]; then
    guard_deny "Blocked: mihomo provider files hold proxy passwords. Use \`ctl.sh <home|laptop> proxy REGEX\` from proxy-config/mihomo; it masks the secret fields."
  fi

  [[ $c =~ $redacted ]] && return 0

  if [[ $c =~ $reader$secret_file ]] \
    || [[ $c =~ docker[[:space:]]+compose[[:space:]]+([^;&|]*[[:space:]])?config([[:space:]]|$) ]]; then
    guard_deny "Blocked: this command prints a file that can hold secret values.
Never reveal a secret value, not even an internal one. Filter the values out, for example \`rg -v 'SECRET|TOKEN|KEY|PASSWORD' <file>\`, or print the key names only."
  fi
  return 0
}

# --- enforce-modern-cli.sh: rg, eza, fd, sd instead of grep, ls, find, sed -i ------------------------
# A modern tool that is not installed gets no rewrite and no deny: the classic command runs.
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

# True when a command whose first word is sd has a newline inside quotes.
# read_command_text strips quoted spans, so this walks the raw command instead.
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

modern_guard() {
  # Only shell-running tools. Catches future tool names without a matcher update.
  case $tool in
    Bash|Shell|Exec) ;;
    *[Ss]hell*|*[Ee]xec*) ;;
    *) return 0 ;;
  esac
  rewrite_known_command

  if has_multiline_sd "$(strip_heredocs "$command")"; then # a heredoc body is data, so `sd '` in it is not a command
    guard_deny "Multi-line sd can replace nothing and still exit 0. Use Edit or mcp__anvil-emacs-eval__file-replace-string for multi-line text."
  fi

  local i first bare_stat='(^|[^/[:alnum:]_.-])stat[[:space:]]'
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
        [[ ${SEGMENTS[$i]} =~ ^stat([[:space:]].*)?[[:space:]]-[A-Za-z]*f([[:space:]]|$) && $command =~ $bare_stat ]] && stat --version >/dev/null 2>&1 \
          && guard_deny "stat is GNU coreutils here, so \`stat -f\` prints file system status. For the modification time use \`stat -c %Y FILE\` (or \`/usr/bin/stat -f %m FILE\` on macOS). For file system status, use \`stat --file-system\`."
        ;;
    esac
  done
  return 0
}

# --- gh-json.sh: every gh read passes --json, and --paginate bypasses the shared cache -------------
# Each `gh` command is judged on its own, so one --json cannot excuse a human-format read beside it.
gh_guard() {
  local seg args
  local read_subcommand_re="^(pr|issue|run|release|repo|workflow|cache|label|variable|secret) +(view|list|checks|status)$eow"
  local search_re="^search +(prs|issues|repos|code|commits)$eow"
  # These have no JSON form: `gh pr diff`, and any run log.
  local no_json_form="(^pr +diff$eow|--log$eow|--log-failed$eow)"

  for seg in ${SEGMENTS[@]+"${SEGMENTS[@]}"}; do
    [[ $seg =~ ^gh([[:space:]]+(-[Rr][[:space:]]+[^[:space:]]+|-[^[:space:]]+))*[[:space:]]+(.*)$ ]] || continue
    args=${BASH_REMATCH[3]}

    if arg "^api$eow" && arg '--paginate'; then
      guard_deny "Blocked: \`gh api --paginate\` bypasses the shared cache and uses the real token.
Page manually, or ask the user before you pull the full list."
    fi

    if { arg "$read_subcommand_re" || arg "$search_re"; } \
      && ! arg '--json' && ! arg "$no_json_form"; then
      guard_deny "Blocked: \`gh ${args:0:60}\` reads without --json <fields>.
Human-format reads delegate to the real token instead of the shared cache. Add --json with the fields you need. \`gh pr diff\` and run logs are the exceptions."
    fi
  done
  return 0
}

# --- redirect-to-anvil.sh: Git reads and plain curl go to the Anvil tools when Emacs answers --------
# Bash git (read-only) goes to mcp__anvil-emacs-eval__git-*, only when the whole command is Git reads
# (plus `cd` and read-only filters such as `| head`). A chain that also does other work, such as
# commit, push, verify, has no Anvil call that can replace it. Plain curl GET goes to http-fetch/http-head.
READ_ONLY_FILTERS="head tail rg grep wc sort uniq cut cat jq tr column less"

# True when the segment redirects output into a file (not /dev/null).
writes_file() {
  local s=${1//[0-9]>/>}
  s=${s//>>/>}
  s=${s//> \/dev\/null/}
  s=${s//>\/dev\/null/}
  [[ $s == *'>'* ]]
}

redirect_guard() {
  [[ $tool == Bash ]] || return 0
  local -a words args
  local idx seg first reason sub i tok git_reason="" other_work=0 has_url is_head unsupported
  for idx in "${!SEGMENTS[@]}"; do
    seg=${SEGMENTS[idx]}
    first=${seg%%[[:space:]]*}
    reason=""
    case "$first" in
      git)
        # Skip global options (git -C dir, --no-pager, -c k=v) so they cannot hide the subcommand.
        read -ra words <<<"$seg"
        i=1
        while (( i < ${#words[@]} )); do
          case "${words[i]}" in
            -C|-c|--git-dir|--work-tree|--namespace|--config-env) i=$((i + 2)) ;;
            -*) i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        sub=${words[i]:-}
        args=("${words[@]:i+1}")
        case "$sub" in
          status)
            reason="Use \`mcp__anvil-emacs-eval__git-status\` — structured plist with ahead/behind counts and bucketed paths."
            ;;
          log)
            reason="Use \`mcp__anvil-emacs-eval__git-log\` — returns hash/date/author/subject plists."
            ;;
          diff)
            # --check is a whitespace gate, not a read; no Anvil tool does it.
            # An explicit pathspec reads named files' content, which no Anvil tool shows.
            [[ " $seg " == *" --check "* || " $seg " == *" -- "* ]] \
              || reason="Use \`mcp__anvil-emacs-eval__git-diff-names\` (paths) or \`git-diff-stats\` (file/insert/delete counts)."
            ;;
          rev-parse)
            reason="Use \`mcp__anvil-emacs-eval__git-head-sha\` or \`git-repo-root\`."
            ;;
          branch)
            # Only redirect bare 'git branch' (read-only). Allow -d/-D/-m/-c/--set-upstream etc.
            if (( ${#args[@]} == 0 )); then
              reason="Use \`mcp__anvil-emacs-eval__git-branch-current\` — returns the current branch name."
            fi
            ;;
          worktree)
            if [[ ${args[0]:-} == list ]]; then
              reason="Use \`mcp__anvil-emacs-eval__git-worktree-list\` — structured plists."
            fi
            ;;
        esac
        if [[ -n $reason ]] && ! writes_file "$seg"; then
          [[ -n $git_reason ]] || git_reason=$reason
        else
          other_work=1
        fi
        ;;
      cd) ;;
      curl)
        anvil_available || return 0
        # Only a plain GET/HEAD gets redirected: a URL plus quiet/follow/fail flags. Any other
        # token (-6, -m 5, --noproxy, --resolve, -w, -o ...) is something http-fetch/http-head
        # can't express, so curl stays.
        has_url=0 is_head=0 unsupported=0
        for tok in ${seg#curl}; do
          case "$tok" in
            http://*|https://*) has_url=1 ;;
            -I|--head) is_head=1 ;;
            --silent|--show-error|--location|--fail) ;;
            '>'*|'<'*|[0-9]'>'*|'&>'*) ;;  # shell redirections, not curl options
            -[sSLf]*) [[ $tok =~ ^-[sSLf]+$ ]] || unsupported=1 ;;
            *) unsupported=1 ;;
          esac
        done
        if [[ $unsupported -eq 0 && $has_url -eq 1 ]]; then
          if [[ $is_head -eq 1 ]]; then
            guard_deny "Use \`mcp__anvil-emacs-eval__http-head\` for a HEAD request."
          else
            guard_deny "Use \`mcp__anvil-emacs-eval__http-fetch\`."
          fi
        fi
        other_work=1
        ;;
      *)
        # A read-only filter after a pipe (`git log | head`) only shapes the read's output.
        # Any other stage, such as `tee`, has its own effect.
        if [[ ${SEGMENT_SEPARATORS[idx]} == '|' || ${SEGMENT_SEPARATORS[idx]} == '|&' ]] \
          && [[ " $READ_ONLY_FILTERS " == *" $first "* ]] && ! writes_file "$seg"; then
          :
        else
          other_work=1
        fi
        ;;
    esac
  done
  if [[ -n $git_reason ]] && (( ! other_work )) && anvil_available; then
    guard_deny "$git_reason"
  fi
  return 0
}

git_guard
env_guard
secret_guard
modern_guard
gh_guard
redirect_guard
guard_allow
