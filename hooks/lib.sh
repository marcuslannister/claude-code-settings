#!/bin/bash
# Shared helpers for Claude Code hooks and the status line.
#
# read_command_text sets SEGMENTS and SEGMENT_SEPARATORS. Each normalised segment
# starts at its command word. Its matching separator is the operator before it.
#
# The pipeline is: drop heredoc bodies -> unwrap nested shells -> remove remaining
# quoted spans -> split on the shell operators -> normalise each segment.

# Windows: a native jq.exe writes CRLF for every newline, which breaks line
# parsing (a heredoc end marker becomes `EOF\r`). -b keeps LF.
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

# Constant payload, so the common case (every guard allowing) spawns no jq.
guard_allow() {
  echo '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}'
  exit 0
}

guard_deny() {
  jq -n --arg reason "$1 Nothing in this command ran; re-run any other parts." '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "deny",
      permissionDecisionReason: $reason
    }
  }'
  exit 0
}

guard_rewrite() {
  jq -n --arg command "$1" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "allow",
      updatedInput: {command: $command}
    }
  }'
  exit 0
}

# Replaces the quoted payload of `bash -c '...'` with a separate segment, so the
# payload is inspected as commands instead of being discarded as a string.
# Handles a leading path (/bin/sh) and any flag cluster (-lc, -e -u -c).
# Each pass removes one quote pair, so the loop always ends.
unwrap_shell() {
  local c=$1 sq="'" quoted payload
  local re='(^|[[:space:]])([^[:space:]]*/)?((ba|z|k|da)?sh)(([[:space:]]+-[A-Za-z]+)*)[[:space:]]+("[^"]*"|'"$sq"'[^'"$sq"']*'"$sq"')'
  while [[ $c =~ $re ]]; do
    quoted=${BASH_REMATCH[7]}
    payload=${quoted:1:${#quoted}-2}
    c=${c/"$quoted"/"; $payload ;"}
  done
  printf '%s' "$c"
}

# Removes quote syntax. A span holding one plain token keeps its text, because
# `git 'push'` still runs push. A span holding a space or a shell metacharacter
# is data and goes away, so rg -i "cli|env|gh" cannot read as a bare `env`.
# Runs after unwrap_shell, so a real nested command has already been taken out.
strip_quotes() {
  local c=$1 sq="'" span body
  while [[ $c =~ (\"[^\"]*\"|$sq[^$sq]*$sq) ]]; do
    span=${BASH_REMATCH[1]}
    body=${span:1:${#span}-2}
    [[ $body =~ ^[A-Za-z0-9_.:/=@$%{}+-]+$ ]] || body=" "
    c=${c/"$span"/"$body"}
  done
  printf '%s' "$c"
}

# Strips what hides a command word: a shell keyword (`if ls`), the `{` of a brace group
# (`{ ls; }`), an environment assignment (`FOO=1 git`), and a leading path (`/usr/bin/git`).
# Sets NORMALIZED, so that no caller needs `$( )`: that forks for each segment, and a long command has thousands.
normalize_segment() {
  local s=$1 first rest
  while [[ $s =~ ^[[:space:]]*(if|then|elif|else|do|while|until|!|[{])[[:space:]]+(.*)$ ]]; do
    s=${BASH_REMATCH[2]}
  done
  while [[ $s =~ ^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+(.*)$ ]]; do
    s=${BASH_REMATCH[1]}
  done
  # These run the next word as the command, so they must not hide it.
  while [[ $s =~ ^[[:space:]]*(command|builtin|exec|nohup|time|stdbuf|nice)([[:space:]]+-[^[:space:]]+)*[[:space:]]+(.*)$ ]]; do
    s=${BASH_REMATCH[3]}
  done
  # `env` is transparent only when a command follows its options. `env -0` and
  # bare `env` keep their name, so block-env-dump still sees the dump.
  if [[ $s =~ ^[[:space:]]*env[[:space:]]+(.*)$ ]]; then
    local t=${BASH_REMATCH[1]}
    while [[ $t =~ ^(-[iu][[:space:]]+[^[:space:]]+|--unset=[^[:space:]]+|-[a-zA-Z]+|[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*)[[:space:]]+(.*)$ ]]; do
      t=${BASH_REMATCH[2]}
    done
    [[ -n $t && $t != -* ]] && s=$t
  fi
  # `read` trims both ends and splits off the first word.
  read -r first rest <<<"$s"
  NORMALIZED=${first##*/}${rest:+ $rest}
}

# True when the command runs a shell or a script, so a heredoc body may run as commands: a shell
# word (`sh`, `bash`, `ssh`, `su`, `source`, `eval`), `sudo -i` or `sudo -s`, a `.` command word, or
# `./file` and `/path/file.sh` in command position. Any letter case. The text is the command without
# its heredoc bodies, so a word inside a body does not count. A false yes only keeps a body checked.
runs_script() {
  local t=$1 ncm rc=1 cmd=$'(^|[;&|(`]|\n)[[:space:]]*'
  local shell='(^|[^[:alnum:]_.-])(ssh|(ba|z|k|da|c|tc)?sh|fish|su|source|eval)([^[:alnum:]_-]|$)'
  local sudo='(^|[^[:alnum:]_.-])sudo[[:space:]]([^;&|]*[[:space:]])?-[A-Za-z]*[is]([[:space:]]|$)'
  local dot=$cmd'\.[[:space:]]'
  local script=$cmd'(\./[^[:space:];&|()<>]+|[~/][^[:space:];&|()<>]*\.sh)([[:space:]]|[;&|()]|$)'
  shopt -q nocasematch && ncm=-s || ncm=-u
  shopt -s nocasematch
  if [[ $t =~ $shell || $t =~ $sudo || $t =~ $dot || $t =~ $script ]]; then rc=0; fi
  shopt $ncm nocasematch
  return $rc
}

# Removes the body and end word of each heredoc: its lines are data, not commands. The
# line that opens it stays. A body stays when its lines can still run or print:
#   - the command runs a shell or a script anywhere (see runs_script): then every body stays;
#   - it is unquoted (`<<EOF`) and expands, so a line with `$` or a backtick stays.
# QUIET is an optional ERE. An opening line that matches it writes to a file, so its body is
# dropped whatever runs later (block-secret-file-read: a body that is written prints nothing).
# A `\` that ends a line joins the next line first, as bash does (outside single quotes and `$'...'`, and in a
# command with no heredoc too), so the opening line is whole and read_command_text never splits a command at it.
# The end word is the word without its quotes (`E"O"F` ends at `EOF`). The scan skips quoted text (in `$'...'` a `\`
# escapes the next character, so `\'` does not close it, and `$$` is one expansion), comments (a `#` where a word
# starts: after a blank, `;&|<>`, or the `)` of a subshell, but not after the `)` that ends `$(...)`, `<(...)` or
# `>(...)`), and `<<<`. Like bash, it treats a heredoc with no end word as running to the end.
# shortcut: a heredoc inside `bash -c '...'` keeps its body (it may still block), and
# `$((a<<b))` with a letter operand reads as a heredoc; upgrade by calling this again
# after unwrap_shell, and by tracking `$((`.
strip_heredocs() {
  local c=$1 quiet=${2:-} keepall=0 sq="'" pass q pend out outside line nxt t rec mode end w i ch rest wb ps
  local open=$'^<<(-?)[[:space:]]*(([A-Za-z_]|\'[^\']*\'|"[^"]*"|\\\\.)([^[:space:];&|()<>\'"\\\\`$]|\'[^\']*\'|"[^"]*"|\\\\.)*)'
  # Git Bash (msys and cygwin) drops every CR from the text it parses, even inside quotes, so `\` CR LF is a join there. The scan reads
  # the text as that shell does. Mac and Linux keep the CR: see the `\` branch below.
  case $OSTYPE in msys* | cygwin*) c=${c//$'\r'/} ;; esac
  # The scan is also the one place where `\` and a newline join (read_command_text splits at a newline), so it runs
  # for a continuation too, not only for a heredoc: `git push \` and `--force` on the next line were two commands.
  [[ $c == *'<<'* || $c == *'\'$'\n'* ]] || { printf '%s' "$c"; return; }
  for pass in 1 2; do
    q="" pend="" out="" outside="" ps="" # ps: one letter for each open `(`, `e` inside a word (`$(`, `<(`, `x=(`), `g` another
    while IFS= read -r line || [[ -n $line ]]; do
      if [[ -n $pend ]]; then
        rec=${pend%%$'\n'*} mode=${rec%%:*} end=${rec#*:}
        t=${line%$'\r'} # a CRLF command ends the heredoc at `EOF\r`
        t=${t#"${t%%[![:space:]]*}"} # `<<-` strips tabs; stripping any blank only errs toward checking more
        [[ $t == "$end" ]] && pend=${pend#*$'\n'}
        if { ((keepall)) && [[ $mode != quiet ]]; } || [[ $mode == expand && ( $line == *'$'* || $line == *'`'* ) ]]; then
          out+=$line$'\n'
        fi
        continue
      fi
      wb=1 # 1 where a word can start: a `#` there begins a comment
      [[ -n $q ]] && wb=0
      for ((i = 0; i < ${#line}; i++)); do
        ch=${line:i:1}
        if [[ $q == "'" ]]; then
          [[ $ch == "'" ]] && q=
        elif [[ $q == '$'* ]]; then # `$'...'`: a `\` escapes the next character, so `\'` does not close the quote
          if [[ $ch == '\' ]]; then i=$((i + 1)); elif [[ $ch == "'" ]]; then q=; fi
        elif [[ $ch == '\' ]]; then
          # `\` before CR LF does not join: bash (and zsh) keep the CR as an escaped character, and the next line is a
          # command of its own. A join would hide it: `echo x \` CR LF `git reset --hard` would read as one echo.
          # (Git Bash has no CR left here: the strip at the top of the function took it, as that shell does.)
          if ((i == ${#line} - 1)) && { IFS= read -r nxt || [[ -n $nxt ]]; }; then
            line=${line:0:i}$nxt
            i=$((i - 1))
          else
            i=$((i + 1))
            wb=0 # the escaped character is part of a word, so `\ #x` and `\;#x` hold no comment
          fi
        elif [[ -n $q ]]; then
          [[ $ch == '"' ]] && q=
        elif [[ $ch == "'" || $ch == '"' ]]; then
          q=$ch wb=0
        elif [[ $ch == '$' ]]; then
          wb=0
          case ${line:i+1:1} in
            "'") q=$ch$sq; i=$((i + 1));;
            '$') i=$((i + 1));; # `$$` is one expansion (the process ID), so the second `$` does not open `$'...'`
            '(') ps+=e wb=1; i=$((i + 1));; # `$(` and `$((`: the `)` that ends it is inside the word, so `$(a)#x` holds no comment
          esac
        elif [[ $ch == '#' ]] && ((wb)); then
          break
        elif [[ ( $ch == '<' || $ch == '>' ) && ${line:i+1:1} == '(' ]]; then
          ps+=e wb=1 # `<(...)` and `>(...)` are words too
          i=$((i + 1))
        elif [[ $ch == '(' ]]; then
          [[ ${line:0:i} == *= ]] && ps+=e || ps+=g # `x=(` is part of a word; any other `(` (a subshell, `f()`) ends the word at its `)`
          wb=1
        elif [[ $ch == ')' ]]; then
          wb=1; [[ $ps == *e ]] && wb=0 # the `)` of a subshell is a boundary, the `)` of an expansion is not
          ps=${ps%?}
        elif [[ $ch == '<' ]]; then
          wb=1
          rest=${line:i}
          if [[ $rest == '<<<'* ]]; then
            i=$((i + 2))
          elif [[ $rest =~ $open ]]; then
            w=${BASH_REMATCH[2]}
            i=$((i + ${#BASH_REMATCH[0]} - 1))
            end=${w//$sq/}
            end=${end//\"/}
            end=${end//\\/}
            mode=expand
            [[ $w != "$end" ]] && mode=drop
            [[ -n $quiet && $line =~ $quiet ]] && mode=quiet
            pend+=$mode:$end$'\n'
          elif [[ $rest == '<<'* ]]; then
            i=$((i + 1))
          fi
        elif [[ $ch == [[:space:]] || ';&|>' == *"$ch"* ]]; then
          wb=1
        else
          wb=0
        fi
      done
      out+=$line$'\n'
      outside+=$line$'\n'
    done <<<"$c"
    # Pass 2 only changes how a heredoc body is kept, so a command with no `<<` has nothing to redo.
    if ((pass == 1)) && [[ $c == *'<<'* ]] && runs_script "$outside"; then keepall=1; else break; fi
  done
  printf '%s' "${out%$'\n'}"
}

# Appends each command of TEXT to SEGMENTS, and the operator before it to SEGMENT_SEPARATORS.
# With ONLY, a command that does not hold that text is left out.
split_commands() {
  local c=$1 only=${2:-} seg="" separator="" operator char next i

  # The blank test is a glob: on bash 3.2, `${seg//[[:space:]]/}` took 3 s for a 4000-character command, and a hook that
  # runs past its timeout checks nothing.
  for ((i = 0; i < ${#c}; i++)); do
    char=${c:i:1}
    case $char in
      ';'|'&'|'|'|'('|')'|'`'|$'\n')
        if [[ $seg == *[![:space:]]* && $seg == *"$only"* ]]; then
          normalize_segment "$seg"; seg=$NORMALIZED
          if [[ -n $seg ]]; then
            SEGMENTS+=("$seg")
            SEGMENT_SEPARATORS+=("$separator")
          fi
        fi
        seg=""
        operator=$char
        next=${c:i+1:1}
        if [[ $char == '&' && $next == '&' ]] \
          || [[ $char == '|' && ( $next == '|' || $next == '&' ) ]]; then
          operator+=$next
          i=$((i + 1))
        fi
        # `(` and `)` group commands, they do not separate them. A subshell
        # around a pipeline stage (`producer | (rg x)`) must keep the pipe as
        # the separator, or the downstream-pipeline exemption never applies.
        [[ $char == '(' || $char == ')' ]] || separator=$operator
        ;;
      *) seg+=$char ;;
    esac
  done

  if [[ $seg == *[![:space:]]* && $seg == *"$only"* ]]; then
    normalize_segment "$seg"; seg=$NORMALIZED
    if [[ -n $seg ]]; then
      SEGMENTS+=("$seg")
      SEGMENT_SEPARATORS+=("$separator")
    fi
  fi
  return 0
}

# Parses a Bash command string into SEGMENTS and SEGMENT_SEPARATORS.
read_command_text() {
  # `$((...))` or `$(...)` with no parentheses inside, or a backtick pair. Groups 1 and 3 are the text around it.
  local c joined sub='^(.*)(\$\(\([^()]*\)\)|\$\([^()]*\)|`[^`]*`)(.*)$'
  c=$(strip_quotes "$(unwrap_shell "$(strip_heredocs "$1")")")
  SEGMENTS=()
  SEGMENT_SEPARATORS=()
  split_commands "$c"
  # That split cuts at `(`, `)`, and the backtick: it finds the command inside a substitution, but a flag after the
  # substitution loses its command. So split once more, with each substitution as `$`: the greedy group 1 takes the last
  # one first, so an inner one goes before its outer one. This only adds commands, so a guard that judges one command at a
  # time loses no deny, also when the pair is wrong (a `case` pattern, `\)`). No `${v/text/}`: slow on bash 3.2.
  # shortcut: parentheses inside a substitution that are not `$(` or `$((` stop the join; pair them if a real command needs it.
  joined=$c
  while [[ $joined =~ $sub ]]; do joined=${BASH_REMATCH[1]}'$'${BASH_REMATCH[3]}; done
  [[ $joined == "$c" ]] || split_commands "$joined" '$'
  return 0
}
