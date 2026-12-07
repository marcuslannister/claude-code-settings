#!/bin/bash
# Self-check: feeds each hook a command and asserts the outcome.
# Every hook answers with a permissionDecision on stdout. Silence is a failure,
# not an allow: index.ts blocks when a guard produces no decision, so a hook
# that crashes must not read as "safe" here either.
cd "$(dirname "$0")" || exit 1
MODERN=./enforce-modern-cli.sh
fail=0 checks=0

# The jq of the hooks, from the one place: on Windows lib.sh makes `jq` a wrapper that adds -b and puts the direct Scoop jq first. A native jq.exe
# reads stdin in text mode and drops the CR of a CR LF, so a call that skips the wrapper turns a CR LF fixture into a plain LF (the lint below
# fails for such a call). Every `jq` in this file is that wrapper.
source ./lib.sh
payload() { printf '%s' "$1" | jq -Rsc '{tool_name:"Bash",tool_input:{command:.}}'; } # stdin, not --arg: MSYS rewrites a /usr/bin/... argument for a native jq.exe
# The encoder must keep a CR: one payload decodes to the bytes it was made from, so a CR LF fixture reaches the hook as CR LF (the text is built
# outside `$(...)`: Git Bash would drop the CR when it parses the substitution).
crlf_text=$'a\r\nb'
checks=$((checks + 1)); crlf_back=$(payload "$crlf_text" | jq -r '.tool_input.command')
[[ $crlf_back == "$crlf_text" ]] || { echo "FAIL payload(): a CR LF did not survive the round trip, got $(printf %s "$crlf_back" | od -An -c | tr -s ' ')"; fail=$((fail + 1)); }

# Prints the hook's decision, or `none` when it stayed silent or emitted junk.
verdict() { jq -r '.hookSpecificOutput.permissionDecision // "none"' 2>/dev/null <<<"$1" || echo none; }

check() { # check <script> <expected: allow|deny> <command>
  checks=$((checks + 1))
  actual=$(verdict "$(payload "$3" | "./$1" 2>/dev/null)")
  if [ "$actual" != "$2" ]; then
    echo "FAIL $1: expected $2, got $actual for: $3"
    fail=$((fail + 1))
  fi
  case " $SIX " in *" ${1%.sh} "*) same_six "$PATH" "$(payload "$3")" ;; esac
}

decision() { # decision <expected: allow|deny> <command>
  checks=$((checks + 1))
  actual=$(verdict "$(payload "$2" | PATH="$tools:$PATH" "$MODERN" 2>/dev/null)")
  if [ "$actual" != "$1" ]; then
    echo "FAIL enforce-modern-cli.sh: expected $1, got $actual for: $2"
    fail=$((fail + 1))
  fi
  same_six "$tools:$PATH" "$(payload "$2")"
}

rewrite() { # rewrite <expected-command> <command>
  checks=$((checks + 1))
  out=$(payload "$2" | PATH="$tools:$PATH" "$MODERN" 2>/dev/null)
  actual=$(jq -r '.hookSpecificOutput.updatedInput.command // empty' <<<"$out")
  if [ "$actual" != "$1" ]; then
    echo "FAIL enforce-modern-cli.sh: expected rewrite $1, got $actual for: $2"
    fail=$((fail + 1))
  fi
  same_six "$tools:$PATH" "$(payload "$2")"
}

# enforce-modern-cli.sh rewrites or denies toward a modern tool only when
# `command -v` finds it. $tools holds empty stand-ins for rg, fd, eza, and sd, so
# decision and rewrite do not depend on the machine. $bare holds only what the
# hook runs (jq, dirname, cat) and no modern tool, so classic can test their absence.
unset SCOOP # lib.sh reads it on Windows, and nuc8 has it set (D:\Scoop): the Scoop checks below set their own
fixtures=$(mktemp -d "${TMPDIR:-/tmp}/hooks-fixtures.XXXXXX") || { echo "FAIL: cannot create the fixture folder"; exit 1; }
trap 'rm -rf "$fixtures"' EXIT # later traps repeat this; an empty path above would write to /
tools=$fixtures/tools bare=$fixtures/bare
mkdir "$tools" "$bare" || { echo "FAIL: cannot create the fixture folders"; exit 1; }
for t in rg fd eza sd; do printf '#!/bin/sh\n' > "$tools/$t"; chmod +x "$tools/$t"; done
for t in jq dirname cat; do printf '#!/bin/sh\nexec "%s" "$@"\n' "$(type -P "$t")" > "$bare/$t"; chmod +x "$bare/$t"; done

# Isolate the Anvil probe cache from the real one (/tmp/.anvil-probe-$UID) so these checks never race a
# live Claude Code session's redirect decisions, and clean up via trap so an interrupted run can't leave
# stale state behind. It is set before the first check, because same_six runs redirect-to-anvil.sh for every check.
export ANVIL_PROBE_CACHE
ANVIL_PROBE_CACHE=$(mktemp "${TMPDIR:-/tmp}/anvil-probe-test.XXXXXX")
trap 'rm -f "$ANVIL_PROBE_CACHE"; rm -rf "$fixtures"' EXIT
echo no > "$ANVIL_PROBE_CACHE"

# bash-guards.sh must answer as the six guards do. The reference runs all six on the same input and PATH, as
# Claude Code starts them (in parallel), and combines the answers: the first deny in settings order wins, else
# the first rewrite (an allow with a changed command), else the constant allow. So a rewrite cannot hide the
# deny of a later guard. Each reference guard must exit 0 and print an answer: a crash, or silence, fails the check.
# The one exception: a caller can name guards in a third argument. Such a guard may exit 1 with no output, and only on
# bash before 4.4, where `"${a[@]}"` on an empty array is unbound under set -u (the observed crash on /bin/bash 3.2).
# Any other failure, or any other guard, fails the check.
# Every helper in this file calls it, so each guard check also compares bash-guards.sh.
# Same bytes also means the same reason text and the same rewrite. When you change a guard, change its copy in bash-guards.sh too.
ALLOW='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}'
SIX="block-git-destructive block-env-dump block-secret-file-read enforce-modern-cli gh-json redirect-to-anvil"
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then OLD_BASH=1; else OLD_BASH=""; fi
same_six() { # same_six <PATH for the run> <hook input> [<guards that may crash>]
  local g i pids=() st o dny="" rw="" bad="" want got gst
  checks=$((checks + 1))
  touch "$ANVIL_PROBE_CACHE" # the probe cache expires after 60 s, and the suite now runs longer than that
  for g in $SIX; do PATH=$1 "$BASH" "./$g.sh" <<<"$2" > "$fixtures/six.$g" 2>/dev/null & pids+=($!); done
  i=0
  for g in $SIX; do
    wait "${pids[$i]}"; st=$?; i=$((i + 1)); o=$(<"$fixtures/six.$g")
    if [ "$st" -ne 0 ] || [ -z "$o" ]; then
      if [ -n "$OLD_BASH" ] && [ "$st" -eq 1 ] && [ -z "$o" ] && [[ " ${3:-} " == *" $g "* ]]; then continue; fi
      bad="$bad $g(status $st)"; continue
    fi
    case $o in
      "$ALLOW") ;;
      *'"permissionDecision": "deny"'*) [ -n "$dny" ] || dny=$o ;;
      *) [ -n "$rw" ] || rw=$o ;;
    esac
  done
  [ -z "$bad" ] || { echo "FAIL bash-guards.sh: a reference guard crashed or printed nothing:$bad, for: $2"; fail=$((fail + 1)); return; }
  want=${dny:-${rw:-$ALLOW}}
  got=$(PATH=$1 "$BASH" ${GUARDS_O:+-O "$GUARDS_O"} ./bash-guards.sh <<<"$2" 2>/dev/null); gst=$? # GUARDS_O: a shell option of the hook shell
  [ "$gst" -eq 0 ] && [ "$got" = "$want" ] || { echo "FAIL bash-guards.sh: status $gst, or an answer that differs from the six guards, for: $2"; fail=$((fail + 1)); }
}
# An event with no command string gets no decision from bash-guards.sh (exit 0, no output), so the normal permission
# flow runs. The old guards allowed it, and on bash 3.2 they crashed. HOME has no Scoop, so that on Windows the Scoop
# prepend of lib.sh cannot bring jq back in the no-jq test (nuc8 has Scoop).
mkdir "$fixtures/nojq" "$fixtures/nohome"
# A fake Scoop install under $fixtures (used as HOME by the Scoop checks below): jq.exe makes lib.sh put the folder first
# on PATH on Windows, and the jq beside it logs each call and runs the real jq. The no-jq checks must not see it.
sj=$fixtures/scoop/apps/jq/current
mkdir -p "$sj" "$fixtures/scoop/shims"; : > "$sj/jq.exe"; chmod +x "$sj/jq.exe"
printf '#!/bin/sh\necho used >> "%s/jq.log"\nexec "%s" "$@"\n' "$fixtures" "$(type -P jq)" > "$sj/jq"; chmod +x "$sj/jq"
none_out() { # none_out <label> <PATH> <stdin text> [<OSTYPE>]
  checks=$((checks + 1)); gn=$(HOME=$fixtures/nohome OSTYPE=${4:-$OSTYPE} PATH=$2 "$BASH" ./bash-guards.sh <<<"$3" 2>/dev/null); gr=$?
  [ -z "$gn" ] && [ "$gr" -eq 0 ] || { echo "FAIL bash-guards.sh: $1: expected no output and status 0, got status $gr and: $gn"; fail=$((fail + 1)); }
}

classic() { # classic <command>: without the modern tools the hook allows it unchanged
  checks=$((checks + 1))
  out=$(payload "$1" | PATH=$bare "$BASH" "$MODERN" 2>/dev/null)
  actual=$(jq -r '.hookSpecificOutput | .permissionDecision + (if .updatedInput then " rewritten" else "" end)' <<<"${out:-null}" 2>/dev/null)
  if [ "$actual" != allow ]; then
    echo "FAIL enforce-modern-cli.sh: expected allow unchanged without modern tools, got '$actual' for: $1"
    fail=$((fail + 1))
  fi
  same_six "$bare:/usr/bin:/bin" "$(payload "$1")" # the other guards need grep and more than $bare holds
}

# Only removing a harness worktree under .claude/worktrees/ without --force is exempt.
check block-git-destructive.sh allow 'git worktree remove .claude/worktrees/agent-ab12'
check block-git-destructive.sh allow 'git -C /tmp/repo worktree remove /tmp/repo/.claude/worktrees/agent-ab12/'
check block-git-destructive.sh allow 'git worktree remove .claude/worktrees/a && git worktree remove .claude/worktrees/b && git branch -d impl/x'
check block-git-destructive.sh deny 'git worktree remove --force .claude/worktrees/agent-ab12'
check block-git-destructive.sh deny 'git worktree remove -f .claude/worktrees/agent-ab12'
check block-git-destructive.sh deny 'git worktree remove ../sibling-checkout'
check block-git-destructive.sh deny 'git worktree remove .claude/worktrees/..'
check block-git-destructive.sh deny 'git worktree remove .claude/worktrees/../../repo'
check block-git-destructive.sh deny 'git worktree add .claude/worktrees/new'
check block-git-destructive.sh deny 'git worktree prune'
check block-git-destructive.sh deny 'git worktree remove .claude/worktrees/a && git reset --hard'
# A plain `git push` is intentionally allowed: a hook cannot tell an
# authorised ship from an unprompted one. CLAUDE.md governs plain pushes.
# `--force` rewrites published history regardless, so it stays blocked.
check block-git-destructive.sh allow 'git push origin main'
check block-git-destructive.sh deny 'git -C ./repo push --force'
check block-git-destructive.sh deny 'git push -f origin main'
check block-git-destructive.sh deny 'git push --force-with-lease origin main'
# Bundled short flags and forced refspecs also force.
check block-git-destructive.sh deny 'git push -fu origin main'
check block-git-destructive.sh deny 'git push -uf origin main'
check block-git-destructive.sh deny 'git push origin +main'
# A branch/refspec that merely ends in `-f`, or a lease-adjacent option that
# does not by itself force, must not false-positive.
check block-git-destructive.sh allow 'git push origin feature-f'
check block-git-destructive.sh allow 'git push --force-if-includes origin main'
check block-git-destructive.sh deny 'git reset --hard HEAD~1'
check block-git-destructive.sh deny 'git commit -m x --amend'
check block-git-destructive.sh deny 'git rebase main'
check block-git-destructive.sh deny 'git clean -fd'
check block-git-destructive.sh allow 'git status -sb'
check block-git-destructive.sh allow 'git commit -m "fix: no push here"'
# Privacy guard bypasses (agent-scripts ADR-0011).
check block-git-destructive.sh deny 'git commit --no-verify -m x'
check block-git-destructive.sh deny 'git commit -m x -n'
check block-git-destructive.sh deny 'git commit -anm x'
check block-git-destructive.sh deny 'git -c core.hooksPath=/dev/null commit -m x'
check block-git-destructive.sh deny 'git -c core.hookspath= status'
check block-git-destructive.sh deny 'git config core.hooksPath /dev/null'
check block-git-destructive.sh deny 'git config --unset core.hooksPath'
check block-git-destructive.sh allow 'git config --get core.hooksPath'
# Reading the key with no value is allowed; any value, unset, add, or set is not.
check block-git-destructive.sh allow 'git config core.hooksPath'
check block-git-destructive.sh allow 'git config --global core.hooksPath'
check block-git-destructive.sh allow 'git config --show-origin core.hooksPath'
check block-git-destructive.sh deny 'git config --global core.hooksPath /dev/null'
check block-git-destructive.sh deny 'git config --unset-all core.hooksPath'
check block-git-destructive.sh deny 'git config unset core.hooksPath'
check block-git-destructive.sh deny 'git config --add core.hooksPath x'
check block-git-destructive.sh deny 'git config --replace-all core.hooksPath x'
check block-git-destructive.sh deny 'git config set core.hooksPath x'
# Git config keys are case-insensitive, so the key's case must not matter.
check block-git-destructive.sh deny 'git config core.HOOKSPATH /dev/null'
check block-git-destructive.sh deny 'git config --global Core.HooksPath x'
check block-git-destructive.sh allow 'git config core.HOOKSPATH'
# Quote removal erases an empty or spaced value, so a quote keeps the deny.
check block-git-destructive.sh deny 'git config core.hooksPath ""'
check block-git-destructive.sh deny "git config core.hooksPath '/tmp/my hooks'"
check block-git-destructive.sh deny 'git config --global core.hooksPath "$(echo /dev/null)"'
# A quote in another command does not turn a bare read into a deny.
check block-git-destructive.sh allow "git config core.hooksPath; rg -i 'stat' f"
check block-git-destructive.sh allow "rg 'x' f && git config --global core.hooksPath"
check block-git-destructive.sh deny  "rg 'x' f; git config core.hooksPath ''"
check block-git-destructive.sh deny  'git config core.hooksPath "/tmp/a;b"'
check block-git-destructive.sh allow 'git commit -m -n'
check block-git-destructive.sh allow 'git commit -am x'
check block-git-destructive.sh allow 'git push --no-verify origin main'
# Finishing an authorised rebase, and previewing a clean, are not destructive.
check block-git-destructive.sh allow 'git rebase --continue'
check block-git-destructive.sh allow 'git clean -n'
# `git checkout -- <path>` discards working-tree changes; a branch checkout does not.
check block-git-destructive.sh deny 'git checkout -- .'
check block-git-destructive.sh deny 'git checkout -f main'
check block-git-destructive.sh allow 'git checkout -b feature/x'
check block-git-destructive.sh allow 'git checkout main'
# Prefixes that used to hide the command word.
check block-git-destructive.sh deny '/usr/bin/git clean -fd'
check block-git-destructive.sh deny 'FOO=1 git clean -fd'
check block-git-destructive.sh deny 'if git clean -fd; then echo x; fi'

# A nested shell payload is inspected, not discarded as a string.
check block-git-destructive.sh deny "bash -lc 'git restore .'"
check block-git-destructive.sh deny 'bash -c "git clean -fd"'
check block-git-destructive.sh deny "/bin/sh -c 'git reset --hard'"
check block-git-destructive.sh allow "bash -lc 'git status -sb'"
# An exempt command beside a destructive one does not excuse it.
check block-git-destructive.sh deny 'git clean -fd; git clean -n'
check block-git-destructive.sh deny 'git rebase main; git rebase --continue'
check block-git-destructive.sh deny 'git status && git clean -fd'
check block-git-destructive.sh allow 'git clean -n; git rebase --continue'

# A quoted token still runs: `git 'clean'` is a clean.
check block-git-destructive.sh deny "git 'clean' -fd"
check block-git-destructive.sh deny 'git "reset" --hard'
# Transparent prefixes run the next word as the command.
check block-git-destructive.sh deny 'command git clean -fd'
check block-git-destructive.sh deny 'exec git clean -fd'
check block-git-destructive.sh deny 'env -u GIT_DIR git clean -fd'
check block-git-destructive.sh allow 'env -u GIT_DIR git status'

check block-env-dump.sh deny 'env'
check block-env-dump.sh deny 'env | rg TOKEN'
check block-env-dump.sh deny 'export -p'
check block-env-dump.sh deny 'printenv'
check block-env-dump.sh allow 'printenv GITHUB_TOKEN'
check block-env-dump.sh allow 'env -u GITHUB_TOKEN gh pr create --body-file ./b'
check block-env-dump.sh allow 'set -euo pipefail'
check block-env-dump.sh allow 'git reset --soft HEAD~1'

check block-secret-file-read.sh deny 'cat docker-compose.yml'
check block-secret-file-read.sh deny "ssh vm16 'cd /srv/app && cat docker-compose.yml && du -sh data'"
check block-secret-file-read.sh deny 'tail -n 5 .env'
check block-secret-file-read.sh deny 'cat ~/Projects/proxy-config/mihomo/home-secret.local'
check block-secret-file-read.sh deny 'docker compose config'
check block-secret-file-read.sh allow "rg -v 'SECRET|TOKEN|KEY|PASSWORD' docker-compose.yml"
check block-secret-file-read.sh allow 'cat docker-compose.yml | rg -v SECRET'
check block-secret-file-read.sh allow 'cat README.md'
check block-secret-file-read.sh allow 'docker compose up -d'
# A heredoc written to a file prints nothing, whatever words it holds.
check block-secret-file-read.sh allow $'cat > /tmp/x.md <<\'EOF\'\nuse your Windows password\nEOF\ngh pr create --body-file /tmp/x.md'
check block-secret-file-read.sh allow $'cat >> /tmp/x.ps1 <<EOF\n(git config --get-all credential.helper)\nEOF'
check block-secret-file-read.sh allow $'cat > /tmp/p.ps1 <<"END"\nschtasks /rp not-the-password\nEND'
check block-secret-file-read.sh allow $'cat > /tmp/i.sh <<-EOF\n\tsecret prose\n\tEOF'
# With no end word, bash takes the rest as heredoc text: nothing in it runs.
check block-secret-file-read.sh allow $'cat > /tmp/a <<EOF\nnever closed\ncat .env'
check block-secret-file-read.sh deny $'cat > /tmp/a <<EOF\nharmless\nEOF\ncat secrets.txt'
check block-secret-file-read.sh deny $'ssh host sh -s <<\'EOF\'\ncat .env\nEOF'
check block-secret-file-read.sh deny 'cat ~/.git-credentials'
# mihomo provider caches: quoted JSON passwords slip past -v filters and text masks.
check block-secret-file-read.sh deny "rg -o '\"name\":\"HK[^}]*' ~/applications/mihomo/proxy_provider/local.yaml"
check block-secret-file-read.sh deny 'rg -v password proxy_provider/local.yaml'
check block-secret-file-read.sh deny 'cd ~/applications/mihomo && jq . proxy_provider/local.yaml'
check block-secret-file-read.sh allow 'fd . ~/applications/mihomo/proxy_provider'
check block-secret-file-read.sh allow 'ctl.sh home proxy HY2'
# A quoted alternation is text, not a command word.
check block-env-dump.sh allow 'rg -i "cli|env|gh" hooks/'
check block-env-dump.sh deny 'declare -x'
check block-env-dump.sh deny 'typeset -p'
check block-env-dump.sh deny '/usr/bin/env'
# A printed secret value, quoted or not.
check block-env-dump.sh deny 'echo $GITHUB_TOKEN'
check block-env-dump.sh deny 'echo "$ANTHROPIC_API_KEY"'
check block-env-dump.sh deny 'printf "%s" "${MY_SECRET}"'
check block-env-dump.sh allow 'echo $HOME'
check block-env-dump.sh allow 'gh auth status'
check block-env-dump.sh deny "sh -c 'env'"
check block-env-dump.sh deny 'printenv; echo done'
check block-env-dump.sh deny "'env'"
# An option is not a target, so these still dump.
check block-env-dump.sh deny 'env -0'
check block-env-dump.sh deny 'printenv -0'
check block-env-dump.sh deny 'export'
check block-env-dump.sh deny 'declare'
# A named target is a lookup, not a dump.
check block-env-dump.sh allow 'declare -p FOO'
check block-env-dump.sh allow 'export FOO=1'
check block-env-dump.sh allow 'set -x'
# A secret print inside shell control flow.
check block-env-dump.sh deny 'if echo $GITHUB_TOKEN; then :; fi'
check block-env-dump.sh deny 'echo "${GH_TOKEN}"'

# The modern-CLI hook now owns exact `find` and `sed -i` rewrites.
echo no > "$ANVIL_PROBE_CACHE"

decision deny  'grep -r foo .'
# `stat -f` is denied only where stat is GNU. The stand-in answers --version like GNU; $bsd holds one that fails it.
printf '#!/bin/sh\n[ "$1" = --version ]\n' > "$tools/stat"; chmod +x "$tools/stat"
bsd=$fixtures/bsd; mkdir "$bsd"; printf '#!/bin/sh\nexit 1\n' > "$bsd/stat"; chmod +x "$bsd/stat"
# A simple `stat -f` command is rewritten to the BSD stat; any other form is denied.
export HOOK_BSD_STAT=$bsd/stat
# Git Bash turns the /tmp path into C:/... for the native jq.exe; real Windows has no BSD stat to rewrite to.
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
rewrite "$bsd/stat -f '%Sm' -t '%m-%d' file" "stat -f '%Sm' -t '%m-%d' file"
rewrite "$bsd/stat -Lf %m file" 'stat -Lf %m file'
unset MSYS_NO_PATHCONV MSYS2_ARG_CONV_EXCL
decision deny  'echo $(stat -Lf %m file)'
decision deny  'stat -f %m a; rm -rf b'
decision deny  'stat -f %m a > out'
decision deny  "$(printf 'stat -f %%m a\nrm -rf b')"
HOOK_BSD_STAT=$tools/stat decision deny 'stat -f %m file' # no BSD stat, as on Linux
decision allow 'stat -c %Y file'
decision allow '/usr/bin/stat -f %m file'
decision allow 'stat --file-system /'
saved_tools=$tools; tools=$bsd:$tools; decision allow 'stat -f %m file'; tools=$saved_tools
# A plain ls maps to eza; -h is dropped and -A becomes -a. Any other ls runs as typed.
rewrite 'eza' 'ls'
rewrite 'eza -la' 'ls -la'
rewrite 'eza -la src' 'ls -lah src'
rewrite 'eza -a ~/Projects' 'ls -A ~/Projects'
decision allow 'ls -t'
decision allow 'ls a b'
decision allow 'ls -la | head'
decision allow 'ls $(pwd)'
rewrite 'fd --glob x .' 'find . -name x'
rewrite "fd --glob '*.ts' src" "find src -name '*.ts'"
decision allow 'find . -maxdepth 3'
decision allow 'find . -inum 42'
decision allow 'find . -exec rm {} ;'
rewrite "sd 'a' 'b' f" 'sed -i s/a/b/ f'
rewrite "sd 'a' 'b' f" "sed -i 's/a/b/' f"
decision allow 'sed -i s/a/b/g f'
decision allow 'git grep foo'
decision allow 'rg foo'
# Downstream pipeline use stays allowed, including the stderr-carrying pipe.
decision allow 'ps aux | grep claude'
decision allow 'cat f | sed s/a/b/'
decision allow 'cat f |& grep x'
# Grouping punctuation must not swallow the pipe that precedes it, and must
# not manufacture an exemption where the preceding operator was not a pipe.
decision allow 'ps aux | (grep x)'
decision deny  'true; (grep foo f)'
decision deny  '(grep foo f)'
decision deny  'ps aux | (true; grep x)'
# `||` and `&&` start a fresh command, so they are not a pipeline exemption.
decision deny  'true || grep foo f'
decision deny  'true && grep foo f'
# Sharing lib.sh closed what the old inline splitter missed: a nested shell
# payload and the transparent `command`/`env` prefixes.
decision deny  "bash -c 'grep foo f'"
decision deny  'command grep foo f'
decision deny  'env grep foo f'
# The old script also strips env assignments and leading paths.
decision deny  'FOO=1 grep foo f'
decision deny  '/usr/bin/grep foo f'
# A leading shell keyword must not hide the command word.
decision deny  'if grep foo f; then echo x; fi'
decision deny  'while grep foo f; do :; done'
decision deny  '! grep foo f'
decision deny  'if FOO=1 /usr/bin/grep foo f; then :; fi'
decision allow 'if rg foo; then echo x; fi'
# A multi-line sd pattern can match nothing and still exit 0.
decision deny  $'sd -F \'a\nb\' \'c\' f'
decision deny  $'true && sd \'x\' \'y\nz\' f'
decision allow "sd -F 'a' 'b' f"
decision allow $'sd \'a\' \'b\' f\nrg b f'

check gh-json.sh deny 'gh pr view 12'
check gh-json.sh deny 'gh -R o/r issue list'
check gh-json.sh deny 'gh api --paginate repos/o/r/issues'
check gh-json.sh allow 'gh pr view 12 --json title,state'
check gh-json.sh allow 'gh pr diff 12'
check gh-json.sh allow 'rg "gh pr view" docs/'
check gh-json.sh deny 'gh release list'
check gh-json.sh deny 'gh search prs --state open'
check gh-json.sh allow 'gh search prs --state open --json number,title'
# A run log has no JSON form, like `gh pr diff`.
check gh-json.sh allow 'gh run view 123 --log'
check gh-json.sh allow 'gh run view 123 --log-failed'
check gh-json.sh allow 'gh pr create --body-file ./b'
# Each gh read is judged on its own.
check gh-json.sh deny 'gh pr view 1; gh pr view 2 --json title'
check gh-json.sh deny 'gh run view 1 --log; gh pr view 2'
check gh-json.sh allow 'gh pr view 1 --json title; gh run view 2 --log'
check gh-json.sh deny "gh pr 'view' 1"
check gh-json.sh deny 'env gh pr view 1'
# Other JSON-capable read families.
check gh-json.sh deny 'gh label list'
check gh-json.sh deny 'gh variable list'
check gh-json.sh deny 'gh secret list'
check gh-json.sh allow 'gh label list --json name'

# Without the modern tools on PATH, the classic commands run as typed.
classic 'grep -r foo .'
classic 'ls -la'
classic 'find . -name x'
classic 'sed -i s/a/b/ f'

# Flip the isolated probe cache to 'ok' for the Anvil checks.
REDIRECT=./redirect-to-anvil.sh
echo ok > "$ANVIL_PROBE_CACHE"

redirect_decision() { # redirect_decision <expected: allow|deny> <tool_name> <tool_input-json>
  checks=$((checks + 1))
  actual=$(verdict "$(printf '{"tool_name":"%s","tool_input":%s}' "$2" "$3" | "$REDIRECT" 2>/dev/null)")
  if [ "$actual" != "$1" ]; then
    echo "FAIL redirect-to-anvil.sh: expected $1, got $actual for: $2 $3"
    fail=$((fail + 1))
  fi
  rd=$(printf '{"tool_name":"%s","tool_input":%s}' "$2" "$3")
  case $3 in
    *'"command"'*) same_six "$PATH" "$rd" ;;
    *) none_out "$2 call with no command" "$PATH" "$rd" ;; # bash-guards.sh gives no decision here; the old guards allowed
  esac
}

redirect_decision deny  Bash '{"command":"git status"}'
redirect_decision allow Bash '{"command":"git push origin main"}'
redirect_decision deny  Bash '{"command":"git diff --stat"}'
redirect_decision allow Bash '{"command":"git diff --cached --check"}'
# A command of only Git reads (plus cd and pipeline consumers) goes to Anvil.
redirect_decision deny  Bash '{"command":"cd /tmp/repo && git status && git log -3"}'
redirect_decision deny  Bash '{"command":"git log -1 --format=%s | head -1"}'
redirect_decision deny  Bash '{"command":"git rev-parse HEAD || git status"}'
# Other work in the chain means no Anvil call can replace it, so the read runs.
redirect_decision allow Bash '{"command":"git diff --check; git status"}'
redirect_decision allow Bash '{"command":"git add f && git commit -m x && git push && git status --porcelain"}'
redirect_decision allow Bash '{"command":"cd /tmp/repo && git rev-parse --show-toplevel; rg -n foo f.md"}'
redirect_decision allow Bash '{"command":"git fetch -q origin && git log -1 HEAD..origin/main"}'
redirect_decision allow Bash '{"command":"git status || echo failed"}'
# A pipe stage or redirect with its own effect is other work too.
redirect_decision allow Bash '{"command":"git status | tee /tmp/status"}'
redirect_decision allow Bash '{"command":"git log -3 > /tmp/log.txt"}'
redirect_decision allow Bash '{"command":"git log -3 | head -1 >> /tmp/log.txt"}'
redirect_decision deny  Bash '{"command":"git status --porcelain 2>/dev/null | wc -l"}'
# Global options must not hide the subcommand.
redirect_decision deny  Bash '{"command":"git --no-pager diff"}'
redirect_decision deny  Bash '{"command":"git \\\n status"}' # `\` and a newline join the lines, so the read is whole
redirect_decision deny  Bash '{"command":"git status \\\n --short"}'
redirect_decision deny  Bash '{"command":"git log $(git rev-parse HEAD)"}' # both are reads
redirect_decision allow Bash '{"command":"git log $(git rev-parse HEAD) --oneline"}' # the text after `)` is still a segment of its own
redirect_decision allow Bash '{"command":"git branch `git status`"}' # `git branch` with an argument is not a read
redirect_decision deny  Bash '{"command":"git -C /tmp/repo status --porcelain"}'
redirect_decision deny  Bash '{"command":"git -c color.ui=never log -3"}'
redirect_decision deny  Bash '{"command":"git -C /tmp/repo branch"}'
redirect_decision allow Bash '{"command":"git -C /tmp/repo branch -d old"}'
redirect_decision deny  Bash '{"command":"git -C /tmp/repo worktree list"}'
redirect_decision allow Bash '{"command":"git -C /tmp/repo push"}'
redirect_decision allow Bash '{"command":"git --no-pager diff -- hooks/lib.sh"}'
redirect_decision allow Bash '{"command":"git"}'
redirect_decision deny  Bash '{"command":"curl https://example.com"}'
redirect_decision deny  Bash '{"command":"curl -I https://example.com"}'
redirect_decision allow Bash '{"command":"curl -X POST https://example.com -d foo"}'
# Flags placed after the URL must still be scanned, not just token 2.
redirect_decision allow Bash '{"command":"curl https://example.com --head -o out.html"}'
redirect_decision allow Bash '{"command":"curl https://example.com -X POST -d foo"}'
redirect_decision deny  Bash '{"command":"curl -fsSL https://example.com"}'
redirect_decision deny  Bash '{"command":"curl --silent --location https://example.com"}'
redirect_decision allow Bash '{"command":"curl -6 -s https://example.com"}'
redirect_decision allow Bash '{"command":"curl -s -m 5 https://example.com/"}'
redirect_decision allow Bash '{"command":"curl --resolve a.example.com:443:192.0.2.10 https://a.example.com/"}'
redirect_decision allow Bash '{"command":"curl -sk -w %{http_code} https://example.com"}'
redirect_decision deny  Bash '{"command":"curl -s https://example.com >/dev/null"}'
redirect_decision deny  Bash '{"command":"curl -s https://example.com 2>/dev/null"}'
redirect_decision allow Bash '{"command":"curl -s -m 5 https://example.com >/dev/null"}'
redirect_decision allow Bash '{"command":"sed -i s/a/b/ f.txt"}'
redirect_decision allow Bash '{"command":"sed -n 1,5p f.txt"}'
redirect_decision allow Read '{"file_path":"./x.org"}'
redirect_decision allow Read '{"file_path":"./x.md"}'
redirect_decision allow Bash '{"command":"echo ok; sed -i s/a/b/ f.txt"}'
redirect_decision allow Bash '{"command":"FOO=1 sed -i s/a/b/ f.txt"}'
redirect_decision allow Bash '{"command":"/usr/bin/sed -i s/a/b/ f.txt"}'

# A distributed skill copy carries a marker naming its source; edits go there.
copy_root=$(mktemp -d "${TMPDIR:-/tmp}/skill-copy-test.XXXXXX")
trap 'rm -f "$ANVIL_PROBE_CACHE"; rm -rf "$copy_root" "$fixtures"' EXIT
mkdir -p "$copy_root/copy/refs" "$copy_root/plain"
printf '%s\nskill-matrix\n' "$copy_root/source" > "$copy_root/copy/.agent-scripts-copy"

copy_decision() { # copy_decision <expected: allow|deny> <tool_name> <tool_input-json>
  checks=$((checks + 1))
  actual=$(verdict "$(printf '{"tool_name":"%s","tool_input":%s}' "$2" "$3" | ./block-skill-copy-edit.sh 2>/dev/null)")
  if [ "$actual" != "$1" ]; then
    echo "FAIL block-skill-copy-edit.sh: expected $1, got $actual for: $2 $3"
    fail=$((fail + 1))
  fi
}

copy_decision deny  Edit  "{\"file_path\":\"$copy_root/copy/SKILL.md\"}"
copy_decision deny  Write "{\"file_path\":\"$copy_root/copy/refs/notes.md\"}"
copy_decision deny  mcp__anvil-emacs-eval__file-replace-string "{\"path\":\"$copy_root/copy/SKILL.md\"}"
# data-set-path: `file` is the file, `path` is a JSON key path.
copy_decision deny  mcp__anvil-emacs-eval__data-set-path "{\"file\":\"$copy_root/copy/x.json\",\"path\":\"a.b\"}"
copy_decision deny  mcp__anvil-emacs-eval__file-batch-across "{\"file-ops-json\":\"[{\\\"path\\\":\\\"$copy_root/plain/a.md\\\"},{\\\"path\\\":\\\"$copy_root/copy/SKILL.md\\\"}]\"}"
# sexp rename/replace-call: `scope` is a file, a comma list, or a directory.
copy_decision deny  mcp__anvil-emacs-eval__sexp-rename-symbol "{\"scope\":\"$copy_root/plain/a.el, $copy_root/copy/b.el\"}"
copy_decision deny  mcp__anvil-emacs-eval__sexp-replace-call "{\"scope\":\"$copy_root/copy/refs\"}"
copy_decision deny  mcp__anvil-emacs-eval__sexp-rename-symbol "{\"scope\":\"$copy_root\"}"
copy_decision allow mcp__anvil-emacs-eval__sexp-rename-symbol "{\"scope\":\"$copy_root/plain\"}"
copy_decision allow mcp__anvil-emacs-eval__sexp-rename-symbol "{\"scope\":\"project\"}"
# A copy under a gitignored directory is still found.
git -C "$copy_root" init -q && echo '/copy/' > "$copy_root/.gitignore"
copy_decision deny  mcp__anvil-emacs-eval__sexp-rename-symbol "{\"scope\":\"$copy_root\"}"
copy_decision allow Edit  "{\"file_path\":\"$copy_root/plain/SKILL.md\"}"
copy_decision allow mcp__anvil-emacs-eval__data-set-path "{\"file\":\"$copy_root/plain/x.json\",\"path\":\"a.b\"}"
# Git Bash: dirname of a drive root is the drive root, so a walk that waits for `/` or `.` never ends. The shim mimics that
# (macOS dirname "C:" gives `.`) and gives up after 20 calls, so a regression fails here instead of hanging the suite.
mkdir -p "$copy_root/shim"
cat > "$copy_root/shim/dirname" <<'SHIM'
#!/bin/bash
n=$(( $(cat "$DIRNAME_COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$DIRNAME_COUNT"
if (( n > 20 )); then echo /; exit 0; fi
case $1 in
  [A-Za-z]:*) printf '%s\n' "${1%[/\\]*}" ;;
  *) PATH=${PATH#"${BASH_SOURCE[0]%/*}:"}; exec dirname "$@" ;;
esac
SHIM
chmod +x "$copy_root/shim/dirname"
for dp in 'C:/x/y.md' 'C:\x\y.md' 'C:/y.md'; do
  checks=$((checks + 1))
  echo 0 > "$copy_root/count"
  json=$(printf %s "$dp" | jq -Rsc '{tool_name:"Edit",tool_input:{file_path:.}}')
  actual=$(verdict "$(printf %s "$json" | DIRNAME_COUNT="$copy_root/count" PATH="$copy_root/shim:$PATH" ./block-skill-copy-edit.sh 2>/dev/null)")
  calls=$(cat "$copy_root/count")
  if [ "$actual" != allow ] || [ "$calls" -gt 5 ]; then
    echo "FAIL block-skill-copy-edit.sh: drive path $dp gave $actual after $calls dirname calls (expected allow, at most 5)"
    fail=$((fail + 1))
  fi
done
reason=$(printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$copy_root/copy/refs/notes.md" | ./block-skill-copy-edit.sh | jq -r '.hookSpecificOutput.permissionDecisionReason')
checks=$((checks + 1)); [[ $reason == *"$copy_root/source/refs/notes.md"* ]] || { echo "FAIL block-skill-copy-edit.sh: reason does not name the source file: $reason"; fail=$((fail + 1)); }

# A heredoc body is data: a line that starts with `set`, `env`, `git reset --hard`, or
# `grep` is not a command. This holds for every way to write the opener, in every hook
# that parses with read_command.
hd_body=$'set\nenv\nexport\nprintenv\ndeclare -x\ngit reset --hard\ngit status\ngh pr view 1\ngrep -r x .'
for hd in "<<'EOF'" '<<"EOF"' '<<\EOF' '<<EOF' '<< EOF'; do
  hd_cmd="cat >> /tmp/x.md $hd"$'\n'"$hd_body"$'\nEOF'
  for h in block-env-dump.sh block-git-destructive.sh gh-json.sh block-secret-file-read.sh; do
    check $h allow "$hd_cmd"
  done
  decision allow "$hd_cmd"
  check block-env-dump.sh deny "$hd_cmd"$'\nenv'          # a command after the end word is still read
  check block-git-destructive.sh deny "$hd_cmd"$'\ngit reset --hard'
done
check block-env-dump.sh allow $'cat > /tmp/i.sh <<-EOF\n\tset\n\tenv\n\tEOF'
check block-env-dump.sh deny $'cat > /tmp/i.sh <<-EOF\n\tset\n\tEOF\nenv'
# The multi-line `sd` check reads the raw command, so it skips a body too.
decision allow $'cat > f <<\'EOF\'\nsd \'a\nb\' file\nEOF'
decision deny $'cat > f <<\'EOF\'\nx\nEOF\nsd \'a\nb\' file'
# Windows: a CRLF command ends the heredoc at `EOF\r`.
check block-git-destructive.sh allow $'cat > /tmp/x <<EOF\r\ngit reset --hard\r\nEOF\r\n'
check block-git-destructive.sh deny $'cat > /tmp/x <<EOF\r\nx\r\nEOF\r\ngit reset --hard\r\n'
# Two heredocs on one line: both bodies are data.
check block-env-dump.sh allow $'cat <<\'A\' <<\'B\'\nset\nA\nenv\nB'
check block-env-dump.sh deny $'cat <<\'A\' <<\'B\'\nset\nA\nenv\nB\nenv'
# The command line that opens the heredoc is still checked.
check block-git-destructive.sh deny $'git reset --hard <<\'EOF\'\nx\nEOF'
check block-env-dump.sh deny $'env -0 && cat <<\'EOF\'\nx\nEOF'
check block-env-dump.sh deny $'cat <<EOF $GITHUB_TOKEN\nx\nEOF'
# An unquoted body expands: `$(...)`, a backtick, and `$VAR` still run or print.
check block-git-destructive.sh deny $'cat <<EOF\n$(git reset --hard)\nEOF'
check block-git-destructive.sh deny $'cat <<EOF\n`git reset --hard`\nEOF'
check block-env-dump.sh deny $'cat <<EOF\necho $GITHUB_TOKEN\nEOF'
check block-env-dump.sh allow $'cat <<\'EOF\'\necho $GITHUB_TOKEN\nEOF'
check block-secret-file-read.sh deny $'cat <<EOF\n$(cat .env)\nEOF'
check block-secret-file-read.sh deny $'cat >&2 <<EOF\n$(cat .env)\nEOF'
check block-secret-file-read.sh allow $'cat > /tmp/x.sh <<EOF\nexport TOKEN_FILE=$HOME/.token\nEOF'
check block-secret-file-read.sh allow $'git commit -F - <<\'EOF\'\nnote: cat .env is blocked\nEOF'
# A shell reads the body of its heredoc as commands, so those lines stay checked.
check block-git-destructive.sh deny $'ssh h sh -s <<\'EOF\'\ngit reset --hard\nEOF'
check block-git-destructive.sh deny $'ssh h <<\'EOF\'\ngit reset --hard\nEOF'
check block-git-destructive.sh deny $'cat <<\'EOF\' | bash\ngit reset --hard\nEOF'
check block-env-dump.sh deny $'bash <<EOF\nenv\nEOF'
# `<<` that is not a heredoc opener hides nothing: here-string, quoted text, arithmetic.
check block-env-dump.sh allow 'cat <<< set'
check block-git-destructive.sh deny $'cat <<< x\ngit reset --hard'
check block-git-destructive.sh deny $'git commit -m "mention <<EOF here"\ngit reset --hard'
check block-git-destructive.sh deny $'git commit -m "title\n\nmention <<EOF here"\ngit reset --hard'
check block-git-destructive.sh deny $'echo $((1<<3))\ngit reset --hard'
check block-git-destructive.sh deny $'# use <<EOF here\ngit reset --hard'
check block-git-destructive.sh deny $'echo hi # <<EOF\ngit reset --hard'
# `\` and a newline join the lines first: the shell word may sit on a continuation line.
check block-git-destructive.sh deny $'ssh -o X=1 \\\n  h <<\'EOF\'\ngit reset --hard\nEOF'
check block-git-destructive.sh deny $'cat <<\'EOF\' \\\n  | ssh h bash -s\ngit reset --hard\nEOF'
check block-env-dump.sh allow $'cat >> notes \\\n  <<\'EOF\'\nset\nenv\nEOF'
check block-env-dump.sh deny $'cat >> notes \\\n  <<\'EOF\'\nset\nEOF\nenv'
check block-git-destructive.sh deny $'git push \\\n  --force <<\'EOF\'\nx\nEOF'
# The join does not need a heredoc: a flag on the next line is still the flag of the command (Kanzo #97).
check block-git-destructive.sh deny $'git push \\\n --force origin main'
check block-git-destructive.sh deny $'git reset \\\n --hard'
check block-git-destructive.sh deny $'git commit -m x \\\n --amend'
check block-git-destructive.sh deny $'git push \\\n  origin \\\n  --force main' # two continuations
# `\` before CR LF: the answer follows the bash that runs the suite, and crlf_joins is read from a fresh "$BASH" (the text is built in a
# variable, not inside `$(...)`: Git Bash would drop the CR when it parses the substitution).
#   - Mac and Linux: not a join. bash and zsh keep the CR as an escaped character, and the next line is a command of its own. So the
#     first line hides nothing, and a join would hide the second (`echo x` would take `git reset --hard`).
#   - Git Bash (msys and cygwin): a join. It drops every CR of the text it parses, so `git push \` CR LF `--force` is `git push --force`,
#     and a guard that did not join would miss the flag. scan_row below pins that strip_heredocs agrees with the bash on each platform.
crlf_cmd=$'printf \'<%s>\' x \\\r\nprintf next'
crlf_out=$("$BASH" -c "$crlf_cmd" 2>&1)
case $crlf_out in
  '<x><printf><next>') crlf_joins=1 cr_a=allow cr_b=allow cr_c=deny ;;
  *) crlf_joins=0 cr_a=deny cr_b=deny cr_c=allow ;; # `git push CR` runs, then the command `--force`: nothing is forced
esac
check block-git-destructive.sh $cr_a $'echo x \\\r\ngit reset --hard'
check block-git-destructive.sh $cr_b $'git status \\\r\n  \\\r\ngit reset --hard'
check block-git-destructive.sh $cr_c $'git push \\\r\n  --force origin main'
check block-git-destructive.sh allow $'git push \\\n  origin main' # a safe command split by `\` is not blocked
check block-git-destructive.sh allow $'git commit -m x \\\n  --no-edit'
# Not every `\` and newline is a join. `\\` is a backslash, so the newline after it ends the command; a comment does
# not continue; single quotes keep the newline (the text stays data); a heredoc body that nothing runs is data.
check block-git-destructive.sh deny $'echo \\\\\ngit reset --hard'
check block-git-destructive.sh deny $'# note \\\ngit reset --hard'
check block-git-destructive.sh deny $'echo \'a \\\n b\'\ngit reset --hard'
check block-git-destructive.sh allow $'git commit -m \'x \\\n --amend\''
check block-git-destructive.sh allow $'git commit -m "x \\\n --amend"'
check block-git-destructive.sh deny $'git commit -m "a \\\n b" --amend' # double quotes join, and the flag after them counts
check block-git-destructive.sh allow $'cat <<\'EOF\'\ngit push \\\n --force\nEOF'
# The other guards read through the same splitter.
check block-env-dump.sh deny $'export \\\n -p'
check gh-json.sh deny $'gh \\\n pr view 12'
check gh-json.sh allow $'gh pr view 12 \\\n --json title'
# A `#` starts a comment at the start of a word: after a blank, and right after `;`, `&`, `|`, `(`, `)`, `<`, `>` too. The comment ends
# at the newline, so a `\` at its end joins nothing and the next line is a command of its own. (`<` and `>` fit this rule, but bash
# reads `echo hi >#x` as a syntax error: a comment leaves the redirect with no file. These two checks only pin the scan.)
check block-git-destructive.sh deny $'git status;# x \\\ngit reset --hard'
check block-git-destructive.sh deny $'git status &# x \\\ngit reset --hard'
check block-git-destructive.sh deny $'git status |# x \\\ngit reset --hard'
check block-git-destructive.sh deny $'(# x \\\ngit reset --hard)'
check block-git-destructive.sh deny $'(git status)# x \\\ngit reset --hard'
check block-git-destructive.sh deny $'git status <#x \\\ngit reset --hard'
check block-git-destructive.sh deny $'git status >#x \\\ngit reset --hard'
check block-git-destructive.sh deny $'git status;# <<EOF\ngit reset --hard' # a comment holds no heredoc, so the next line is no body
# A `#` inside a word is no comment, and an escaped blank or `;` ends no word, so the join still happens.
check block-git-destructive.sh deny $'git push origin#x \\\n --force'
check block-git-destructive.sh deny $'git push \\ #x \\\n --force'
seg_has() { # seg_has <command> <segment>: yes when read_command_text gives that segment
  ( source ./lib.sh; read_command_text "$1"; for s in ${SEGMENTS[@]+"${SEGMENTS[@]}"}; do [[ $s == "$2" ]] && { echo yes; exit; }; done; echo no )
}
checks=$((checks + 1)); [ "$(seg_has $'printf ok;# ignored \\\nprintf next' 'printf next')" = yes ] || { echo "FAIL lib.sh: a comment after ';' took the next command"; fail=$((fail + 1)); }
# In `$'...'` a `\` escapes the next character, so `\'` is data and does not close the quote. A `\` and a newline after the
# closing quote still join. (`"$'"` is a plain double-quoted string, and `\$'a'` is a `$` and a plain single-quoted string.)
check block-git-destructive.sh deny $'git push $\'it\\\'s\' \\\n --force'
check block-git-destructive.sh deny $'git commit -m $\'it\\\'s\' \\\n --amend'
check block-git-destructive.sh deny $'git push $\'a\\\\\' \\\n --force' # `\\` is a backslash, so the next `'` closes the quote
check block-git-destructive.sh deny $'git push "$\'" \\\n --force'
check block-git-destructive.sh deny $'git push \\$\'a\' \\\n --force'
check block-git-destructive.sh allow $'git push $\'it\\\'s\' \\\n origin main'
# `$$` is one expansion (the process ID), so a quote after it is a plain single quote and the `\` before the closing `'` is data.
check block-git-destructive.sh deny $'git push $$\'x\\\' \\\n --force'
check block-git-destructive.sh deny $'git push $$$\'x\' \\\n --force' # `$$`, then `$'x'`
# A command in a `{ ...; }` group is a command (Kanzo #99).
check block-git-destructive.sh deny '{ git reset --hard; }'
check block-git-destructive.sh deny 'true && { git reset --hard; }'
check block-git-destructive.sh deny '{ git push --force; } 2>&1'
check block-git-destructive.sh deny $'true && {\n  git push --force\n}'
check block-git-destructive.sh deny '{ { git reset --hard; }; }'
check block-git-destructive.sh deny 'f() { git reset --hard; }; f'
check block-git-destructive.sh allow "echo '{ git reset --hard; }'"
check block-git-destructive.sh allow 'echo { git reset --hard'
check block-git-destructive.sh allow 'echo }'
check block-git-destructive.sh allow 'echo ${x} ${x:-y}'
check block-git-destructive.sh allow '{ git worktree remove .claude/worktrees/a; }'
check block-git-destructive.sh allow $'cat > /tmp/x <<\'EOF\'\n{ git reset --hard; }\nEOF'
check block-env-dump.sh deny '{ env; }'
check gh-json.sh deny '{ gh pr view 12; }'
decision deny  '{ grep -r foo .; }'
decision allow 'ps aux | { grep x; }'
# A flag after `$(...)` or a backtick pair stays with its command (Kanzo #99).
check block-git-destructive.sh deny 'git push $(git remote) --force'
check block-git-destructive.sh deny 'git push `git remote` --force'
check block-git-destructive.sh deny 'git reset $(printf x) --hard'
check block-git-destructive.sh deny 'git push $(printf %s $(git remote)) --force'
check block-git-destructive.sh deny 'git push $(git remote) `git branch --show-current` --force'
check block-git-destructive.sh deny 'git reset HEAD~$((1+1)) --hard'
check block-git-destructive.sh deny '{ git push $(git remote) --force; }'
check block-git-destructive.sh deny $'git push $(\n  git remote\n) --force'
check block-git-destructive.sh deny $'git push $(git remote) \\\n  --force'
check block-git-destructive.sh deny 'git config core.hooksPath `echo /dev/null`'
check block-env-dump.sh deny 'echo $(date) $GITHUB_TOKEN'
check gh-json.sh deny 'gh api $(printf repos) --paginate'
check block-git-destructive.sh allow 'git log $(git rev-parse HEAD) --oneline'
check block-git-destructive.sh allow 'git push $(git remote) main'
check block-git-destructive.sh allow 'echo $(git status) --force'
check block-git-destructive.sh allow 'git push $(git remote); echo --force'
check block-git-destructive.sh allow 'git push `git remote` && echo --force'
# The command inside a substitution is still checked by itself, also where the pairing of `(` and `)` is wrong (a `case` pattern).
check block-git-destructive.sh deny 'echo $(git reset --hard)'
check block-git-destructive.sh deny 'x=`git push --force`'
check block-git-destructive.sh deny 'echo $(echo $(git reset --hard))'
check block-git-destructive.sh deny 'echo $({ git reset --hard; })'
check block-git-destructive.sh deny 'echo $(case x in x) git reset --hard;; esac)'
# The splitter calls the normalizer in its own shell. A `$( )` there forks for each segment, and thousands of segments came near the 10 s
# timeout of the hook. NORMALIZED is set here only when no subshell was between.
checks=$((checks + 1)); [ "$( source ./lib.sh; read_command_text 'true; git status'; echo "${NORMALIZED:-}" )" = 'git status' ] \
  || { echo "FAIL lib.sh: the splitter runs the normalizer in a subshell"; fail=$((fail + 1)); }
# The scan against real bash. Each row is a harmless `printf` command that ends in `\` and a newline. A fresh `"$BASH"` (the bash that runs this
# suite, so /bin/bash 3.2 compares with 3.2) runs it, and bash shows if the `\` and newline joined: `<x#tag><joined>` is a join, `anext` is not.
# strip_heredocs must give back the command text itself: with the one `\` and newline taken out for a join (the first word of the row is `join`),
# and the same text for no join (`keep`: a `#` comment ended at the `\`). The text is compared with its newlines, so an extra or a moved character fails.
# This is the place to change the scan: add a row. Rules, from the rows below:
#   - `$$` is one expansion. The `)` that ends `$(...)`, `$((...))`, `<(...)` or `>(...)` is inside a word, so a `#` after it is no comment.
#   - The `)` that closes a subshell or a case pattern, or a blank before the `#`, is a boundary: the `#` starts a comment, and the next line is a command.
#   - `()` after a name (or after `function name`) declares a function, so its `)` ends the word. `x=(1 2)#z` is one word.
#   - On Mac and Linux a `\` before CR LF is not a join: bash keeps the CR as an escaped character, and the next line is a command of its own.
#     Git Bash drops every CR, so there it is a join (see crlf_joins above).
# The join is read from the text that strip_heredocs gives back, not from a guard answer, so a row fails on the scan alone.
scan_text() { # scan_text <command> [OSTYPE]: the text that strip_heredocs gives back
  ( [[ -n ${2:-} ]] && OSTYPE=$2; strip_heredocs "$1" )
}
nl=$'\n' bs_nl='\'$'\n'
scan_row() { # scan_row <join|keep> <what bash prints> <label> <command>
  local bo gt want=$4
  checks=$((checks + 1))
  bo=$("$BASH" -c "$4" 2>&1); bo=${bo//[0-9]/}; bo=${bo//$'\r'/\\r}; bo=${bo//$'\n'/\~} # no digits (the process ID of `$$`, /dev/fd/N); `~` is a newline
  gt=$(scan_text "$4")
  ((crlf_joins)) && want=${want//$'\r'/} # Git Bash never sees a CR
  [[ $1 == join ]] && want=${want/"$bs_nl"/}
  if [[ $bo != "$2" ]]; then echo "FAIL bash $BASH_VERSION: $3: bash prints $bo, the row expects $2: $4"; fail=$((fail + 1))
  elif [[ $gt != "$want" ]]; then echo "FAIL lib.sh: $3: bash prints $bo ($1), but strip_heredocs gave back [${gt//$'\n'/\~}], expected [${want//$'\n'/\~}]"; fail=$((fail + 1)); fi
}
# `$$` is one expansion
scan_row join '<x\><joined>'  '$$ then a quote'                 "printf '<%s>' \$\$'x\\' \\${nl} joined"
scan_row join '<x><joined>'   '$$ and $'"'...'" "printf '<%s>' \$\$\$'x' \\${nl} joined"
scan_row join '<#x><joined>'  '$$ then a word'                  "printf '<%s>' \$\$#x \\${nl} joined"
# the `)` that ends an expansion is inside a word, so a `#` after it is no comment
scan_row join '<x#tag><joined>'      '$(...)'                    "printf '<%s>' \$(printf x)#tag \\${nl} joined"
scan_row join '<#tag><joined>'       '$((...))'                  "printf '<%s>' \$((1+2))#tag \\${nl} joined"
scan_row join '<#tag><joined>'       '$((...)) with parentheses' "printf '<%s>' \$(( (1+2)*3 ))#tag \\${nl} joined"
scan_row join '<x#tag><joined>'      '$( (...) )'                "printf '<%s>' \$( (printf x) )#tag \\${nl} joined"
scan_row join '<x#tag><joined>'      '$($(...))'                 "printf '<%s>' \$(printf \$(printf x))#tag \\${nl} joined"
scan_row join '<x#tag><joined>'      '$(...) with a comment in it' "printf '<%s>' \$(# c${nl}printf x)#tag \\${nl} joined"
scan_row join '</dev/fd/#x><joined>' '<(...)'                    "printf '<%s>' <(true)#x \\${nl} joined"
scan_row join '</dev/fd/#x><joined>' '>(...)'                    "printf '<%s>' >(true)#x \\${nl} joined"
scan_row join '<x#tag><joined>'      'backticks'                 "printf '<%s>' \`printf x\`#tag \\${nl} joined"
scan_row join '<x#tag><joined>'      '"$(...)" in double quotes' "printf '<%s>' \"\$(printf x)\"#tag \\${nl} joined"
scan_row join '<joined>'             'x=(1 2) is one word'       "x=(1 2)#z printf '<%s>' \\${nl} joined"
# a `)` that closes a subshell or a case pattern, or a blank before the `#`, stays a boundary: the `#` starts a comment
scan_row keep 'anext'   'subshell'              "(printf a)# x \\${nl}printf next"
scan_row keep 'anext'   'subshell in a pipe'    "printf a | (cat)# x \\${nl}printf next"
scan_row keep '<x>next' '$(...) and a blank'    "printf '<%s>' \$(printf x) #tag \\${nl}printf next"
scan_row keep 'a'       'case pattern'          "case x in x)#c \\${nl} printf a;; esac"
scan_row keep 'anext'   'esac and a blank'      "case x in x) printf a;; esac # c \\${nl}printf next"
# `()` after a name declares a function, so its `)` ends the word and the `#` starts a comment (the body is the next line)
scan_row keep 'ok' 'function f()'               "f()# note \\${nl}{ printf ok; }; f"
scan_row keep 'ok' 'function keyword'           "function f()# note \\${nl}{ printf ok; }; f"
scan_row keep 'ok' 'function with an if body'   "f()# note \\${nl}if printf ok; then :; fi; f"
scan_row keep 'ok' 'function, blank before #'   "f() # note \\${nl}{ printf ok; }; f"
# `\` before CR LF (crlf_cmd, set before the guard checks above). Mac and Linux: bash escapes the CR, not the LF. The CR is a word of its own
# (`<\r>`), and `printf next` is a command of its own. Git Bash drops the CR, so the `\` and the LF join (`<printf>` is an argument of the first printf).
if ((crlf_joins)); then scan_row join '<x><printf><next>' 'backslash, CR, LF (Git Bash)' "$crlf_cmd"
else scan_row keep '<x><\r>next' 'backslash, CR, LF' "$crlf_cmd"; fi
# A CR that is not before an LF: Git Bash drops it too (a scan that took only the CR before an LF would keep it), Mac and Linux keep it.
lone_cmd=$'printf \'<%s>\' a\rb'
if ((crlf_joins)); then scan_row keep '<ab>' 'a lone CR (Git Bash)' "$lone_cmd"
else scan_row keep '<a\rb>' 'a lone CR' "$lone_cmd"; fi
# Every system also runs the scan as each shell reads it (OSTYPE picks the rule in lib.sh), so a Mac run covers the Git Bash rule and the reverse.
# The expected texts are written out: Git Bash drops the CR (and joins), Mac and Linux give the command back as it is.
for ot in msys cygwin darwin linux-gnu; do
  case $ot in
    msys | cygwin) w_crlf="printf '<%s>' x printf next" w_lone="printf '<%s>' ab" ;;
    *) w_crlf=$crlf_cmd w_lone=$lone_cmd ;;
  esac
  checks=$((checks + 1)); gt=$(scan_text "$crlf_cmd" "$ot")
  [[ $gt == "$w_crlf" ]] || { echo "FAIL lib.sh: OSTYPE=$ot: \`\\\` CR LF: strip_heredocs gave back [${gt//$'\n'/\~}], expected [${w_crlf//$'\n'/\~}]"; fail=$((fail + 1)); }
  checks=$((checks + 1)); gt=$(scan_text "$lone_cmd" "$ot")
  [[ $gt == "$w_lone" ]] || { echo "FAIL lib.sh: OSTYPE=$ot: a lone CR: strip_heredocs gave back [${gt//$'\n'/\~}], expected [${w_lone//$'\n'/\~}]"; fail=$((fail + 1)); }
done
check block-git-destructive.sh deny $'git status | (cat)# x \\\ngit reset --hard'
# `()` after a name declares a function, so its `)` ends the word: a `#` after it starts a comment, and the body on the next line is a
# command of its own. (`x=(...)` is different: bash reads `x=(1 2)#z` as one word.) The guard check uses an `if` body, because no guard
# reads inside `{ ...; }`: `{ git reset --hard; }` answers allow by itself, so a brace body cannot show the join (the scan checks above do).
check block-git-destructive.sh deny $'f()# note \\\nif git reset --hard; then :; fi; f'
check block-git-destructive.sh deny $'function f()# note \\\nif git reset --hard; then :; fi; f'
check block-git-destructive.sh allow $'echo $(printf x)#tag \\\n git reset --hard' # bash joins: `git reset --hard` is text for echo
# Write, then run: a body that a later `bash`, `sh`, `.`, `source`, or `./file` runs is a script.
check block-git-destructive.sh deny $'cat > /tmp/fix.sh <<\'EOF\'\ngit reset --hard origin/main\nEOF\nbash /tmp/fix.sh'
check block-git-destructive.sh deny $'cat > fix.sh <<\'EOF\' && chmod +x fix.sh && ./fix.sh\ngit reset --hard\nEOF'
check block-git-destructive.sh deny $'cat > /tmp/fix.sh <<\'EOF\'\ngit reset --hard\nEOF\n/tmp/fix.sh'
check block-env-dump.sh deny $'cat > x <<\'EOF\'\nenv\nEOF\nsh x'
check block-env-dump.sh deny $'cat > x <<\'EOF\'\nenv\nEOF\n. ./x'
check block-env-dump.sh deny $'cat > x <<\'EOF\'\nenv\nEOF\nsource x'
# A word in the body, a `.` argument, or a file name that nothing runs is not a run.
check block-env-dump.sh allow $'cat >> notes <<\'EOF\'\nrun bash hooks/test-hooks.sh\nset\nenv\nEOF'
check block-env-dump.sh allow $'git add . && cat >> notes <<\'EOF\'\nset\nenv\nEOF'
check block-env-dump.sh allow $'cat > ./fix.sh <<\'EOF\'\nset\nenv\nEOF'
check block-env-dump.sh allow $'cd /tmp && git commit -F - <<\'EOF\'\nenv\nEOF'
# More shells read their stdin: su, sudo -i, sudo -s, a dot command, and any letter case.
check block-git-destructive.sh deny $'su root <<\'EOF\'\ngit reset --hard\nEOF'
check block-git-destructive.sh deny $'sudo -i <<\'EOF\'\ngit reset --hard\nEOF'
check block-git-destructive.sh deny $'sudo -s <<\'EOF\'\ngit reset --hard\nEOF'
check block-git-destructive.sh deny $'. /dev/stdin <<\'EOF\'\ngit reset --hard\nEOF'
check block-git-destructive.sh deny $'SSH h <<\'EOF\'\ngit reset --hard\nEOF'
check block-env-dump.sh deny $'BASH <<EOF\nenv\nEOF'
check block-env-dump.sh allow $'sudo -u root tee -a f <<\'EOF\'\nset\nenv\nEOF'
# These already held: a shell after sudo or env, `bash -s`, and a pipe into `sudo bash`.
check block-git-destructive.sh deny $'sudo bash <<\'EOF\'\ngit reset --hard\nEOF'
check block-git-destructive.sh deny $'env bash <<\'EOF\'\ngit reset --hard\nEOF'
check block-git-destructive.sh deny $'bash -s <<\'EOF\'\ngit reset --hard\nEOF'
check block-git-destructive.sh deny $'cat <<\'EOF\' | sudo bash\ngit reset --hard\nEOF'
# An end word with quotes inside is the word without them: `E"O"F` ends at `EOF`.
check block-git-destructive.sh deny $'cat <<E"O"F\nx\nEOF\ngit reset --hard'
check block-git-destructive.sh deny $'cat <<\'E\'OF\nx\nEOF\ngit reset --hard'
check block-env-dump.sh allow $'cat <<E"O"F\nset\nenv\nEOF'
check block-env-dump.sh allow $'cat <<E"O"F\necho $GITHUB_TOKEN\nEOF'
# The secret hook: a body written to a file stays data, as before, whatever runs later.
check block-secret-file-read.sh allow $'cat > /tmp/x.md <<\'EOF\'\nuse your password\nEOF\nbash /tmp/x.sh'
check block-secret-file-read.sh deny $'ssh h <<\'EOF\'\ncat .env\nEOF'

# context-handoff.sh: warns once in herdr when the status line fill reaches 36%.
ctx_tmp=$(mktemp -d); mkdir "$ctx_tmp/claude-ctx"
handoff() { # handoff <expected: warn|none> <herdr-env> <fill or empty>
  checks=$((checks + 1))
  [ -n "$3" ] && echo "$3" > "$ctx_tmp/claude-ctx/s1"
  out=$(echo '{"session_id":"s1"}' | TMPDIR="$ctx_tmp" HERDR_ENV="$2" ./context-handoff.sh 2>/dev/null)
  actual=$(jq -r 'if .hookSpecificOutput.additionalContext then "warn" else "none" end' <<<"${out:-null}")
  if [ "$actual" != "$1" ]; then
    echo "FAIL context-handoff.sh: expected $1, got $actual for herdr=$2 fill=$3"
    fail=$((fail + 1))
  fi
}
handoff none 1 35; handoff none 0 50; handoff warn 1 36; handoff none 1 80
rm -rf "$ctx_tmp"

# bash-guards.sh: the direct answers, an empty command, and more commands compared with the six guards (same_six, above).
check bash-guards.sh deny 'git reset --hard'; check bash-guards.sh deny 'env'; check bash-guards.sh deny 'cat docker-compose.yml'
check bash-guards.sh deny 'gh pr view 12'; check bash-guards.sh deny 'curl https://example.com'
check bash-guards.sh allow 'git commit -m x && git push origin main'; check bash-guards.sh allow ''
# A command with no segment (only a separator or blanks) is allowed. These are the only fixtures with the crash exception of
# same_six, and only for the three guards that crash on /bin/bash 3.2 (exit 1, no output).
for c in ';' ' ' '&&'; do
  check bash-guards.sh allow "$c"; same_six "$PATH" "$(payload "$c")" "block-git-destructive block-env-dump gh-json"
done
# The event cannot be read (bad JSON, or no jq), or it has no command string: no decision and status 0.
none_out 'invalid JSON' "$PATH" 'not json'
none_out 'truncated JSON' "$PATH" '{"tool_name":"Bash","tool_input":{"command":"git reset --hard'
none_out 'no jq' "$fixtures/nojq" '{"tool_name":"Bash","tool_input":{"command":"git reset --hard"}}'
none_out 'no jq, msys, home without Scoop' "$fixtures/nojq" '{"tool_name":"Bash","tool_input":{"command":"git reset --hard"}}' msys
none_out 'empty input' "$PATH" ''
none_out 'blank input' "$PATH" $'  \n\t'
none_out 'JSON null' "$PATH" 'null'
none_out 'empty object' "$PATH" '{}'
none_out 'no tool_input' "$PATH" '{"tool_name":"Bash"}'
none_out 'no command' "$PATH" '{"tool_name":"Bash","tool_input":{}}'
none_out 'null command' "$PATH" '{"tool_name":"Bash","tool_input":{"command":null}}'
none_out 'number command' "$PATH" '{"tool_name":"Bash","tool_input":{"command":5}}'
none_out 'a Read call' "$PATH" '{"tool_name":"Read","tool_input":{"file_path":"./x.md"}}'
none_out 'empty command, no tool name' "$PATH" '{"tool_input":{"command":""}}'
none_out 'empty command, Read tool' "$PATH" '{"tool_name":"Read","tool_input":{"command":""}}'
for c in 'git status' 'git -C /tmp/r log -3 | head' 'git status; git reset --hard' 'bash -c "git clean -fd"' 'git push origin main' \
  'env' 'echo $GITHUB_TOKEN' 'printenv HOME' 'cat .env' 'rg -v SECRET docker-compose.yml' 'grep -r foo .' 'ps aux | grep x' \
  'ls -la' 'find . -name x' 'sed -i s/a/b/ f' 'stat -f %m f' 'gh pr view 1' 'gh pr view 1 --json title' 'curl -s https://example.com' \
  $'sd \'a\nb\' c f' $'cat > /tmp/x <<\'EOF\'\nenv\nEOF' $'cat > /tmp/x <<\'EOF\'\nx\nEOF\ncat secrets.txt' 'true && (grep x f)' \
  'git push -f origin main' 'git worktree prune' 'git commit --no-verify -m x' 'git config core.hooksPath x' 'gh api --paginate repos/o/r' \
  'curl -I https://example.com' 'docker compose config' 'stat -f %m a > out' \
  'env; git reset --hard' 'gh pr view 1; git reset --hard' 'cat .env; grep x f' 'grep x f; gh pr view 1' 'git status; gh pr view 1'; do # the last five hold two denies: the earlier guard answers
  same_six "$tools:$PATH" "$(payload "$c")"
done

# bash-guards.sh tests its patterns in the shell (arg, argi, rxi); the scripts run `grep -E`. Each check below runs the reference
# script and the six-guard comparison (same_six), so a pattern that reads differently fails. They cover the points where `[[ =~ ]]`
# and grep can differ. CI runs this file on macOS, Linux, and Git Bash, which have three different regcomp.
# 1. `\b` is written out. A word character after the subcommand is no boundary; the end, a space, and `-` are.
for c in 'git restore' 'git rebase' 'git clean' 'git filter-branch' 'git filter-repo' 'git worktree' 'git restore.' 'git reset--hard' \
  'git commit--amend' 'git commit-tree --amend' 'git clean-x' 'git checkout -f' 'git checkout --force' 'git checkout -f-x' \
  'git checkout x -- y' 'git config get-all core.hooksPath x' 'git config getx core.hooksPath' 'git config-core.hooksPath x' 'git push--force' 'git push -f'; do
  check block-git-destructive.sh deny "$c"
done
for c in 'git commit' 'git push' 'git resetx --hard' 'git reset2 --hard' 'git reset_ --hard' 'git restorex .' 'git rebasex' 'git cleanx -fd' \
  'git commitx --amend' 'git commit_x --amend' 'git worktreex add y' 'git filter-branchx' 'git filter-repox' 'git pushx --force' \
  'git checkoutx -f' 'git checkout2 -- .' 'git checkout -fx' 'git checkout --forced' 'git configcore.hooksPath x' \
  'git rebase--continue' 'git clean --dry-run' 'git clean -n -d' 'git clean -n-d' 'git config get core.hooksPath' 'git config --list core.hooksPath' \
  'git config --get-all core.hooksPath'; do
  check block-git-destructive.sh allow "$c"
done
check block-git-destructive.sh deny 'git clean -nd'; check block-git-destructive.sh deny 'git clean -dn'
check gh-json.sh deny 'gh pr view'; check gh-json.sh deny 'gh pr list'; check gh-json.sh deny 'gh search prs'; check gh-json.sh deny 'gh api repos/o/r --paginate'
check gh-json.sh deny 'gh api--paginate repos/o/r'; check gh-json.sh deny 'gh run view 1 --logs'; check gh-json.sh deny 'gh pr view 1 --jso'
check gh-json.sh allow 'gh pr viewer 1'; check gh-json.sh allow 'gh pr lists'; check gh-json.sh allow 'gh search prsx'; check gh-json.sh allow 'gh apix --paginate'
check gh-json.sh allow 'gh pr view 1 --json'; check gh-json.sh allow 'gh pr view 1 --json=number'; check gh-json.sh allow 'gh run view 1 --log-failed'
check gh-json.sh allow 'gh api repos/o/r/issues'
# 2. A newline. grep read one line at a time, and `^` and `$` of `[[ =~ ]]` are the ends of the string, so the segments must hold no
# newline: read_command_text splits there. The raw command can hold one; a quote on the next line is not after the key.
nl_segments() { # nl_segments <command>: the number of segments that hold a newline
  ( source ./lib.sh; read_command_text "$1"; n=0; for s in ${SEGMENTS[@]+"${SEGMENTS[@]}"}; do [[ $s == *$'\n'* ]] && n=$((n + 1)); done; echo "$n" )
}
for c in $'git status\nreset --hard' $'git commit -m "a\nb" --amend' $'git commit -m x \\\n  --amend' $'git log \\\n  -1' $'echo "a\nb"; git clean -fd' \
  $'cat <<EOF\ngit reset --hard\nEOF' $'git push\r\norigin' $'bash -c \'git status\ngit reset --hard\'' $'git a\n\n b\n' $'git config core.hooksPath\n"x"'; do
  checks=$((checks + 1)); gn=$(nl_segments "$c")
  [ "$gn" = 0 ] || { echo "FAIL lib.sh: read_command_text left $gn segments with a newline, so arg and argi would read one line: $c"; fail=$((fail + 1)); }
done
check block-git-destructive.sh allow $'git status\nreset --hard'; check block-git-destructive.sh deny $'git commit -m "a\nb" --amend'
check block-git-destructive.sh allow $'git config core.hooksPath\n"x"'; check block-git-destructive.sh allow $'echo "a"\ngit config core.hooksPath'
check block-git-destructive.sh deny $'git config core.hooksPath "x"\ngit status'
# 3. `rxi` ignores case for a git config key (the first four checks) and puts `nocasematch` back, or `case` and `==` of the later
# guards would ignore it too. In each later check, an earlier git segment runs rxi, then a word matches only when case is ignored.
check block-git-destructive.sh deny 'git CONFIG core.hooksPath x'; check block-git-destructive.sh deny 'git -c CORE.HOOKSPATH=x status'
check block-git-destructive.sh deny 'git config CORE.HOOKSPATH "x y"'; check block-git-destructive.sh deny 'git ConFig --global Core.HooksPath x'
check block-git-destructive.sh allow 'git status; git push -F origin main'; check block-git-destructive.sh allow 'git status && git push --FORCE origin main'
check block-git-destructive.sh deny 'git status; git commit -f -n'; check block-git-destructive.sh allow 'git status; git commit -N x'
check block-git-destructive.sh allow 'git status; git commit --NO-VERIFY -m x'; check block-git-destructive.sh allow 'git config core.hooksPath; git push -F o'
decision allow 'git status; ENV'; decision allow 'git status; PRINTF $MY_TOKEN'; decision allow 'git status; GREP x f'
check block-env-dump.sh allow 'git status; EXPORT'; check block-secret-file-read.sh allow 'git status; CAT .env'
check gh-json.sh allow 'git status; gh API --paginate x'; check gh-json.sh allow 'git status; gh PR view 1'
# 4. A pattern that starts with `-` (grep needed `--`): `--paginate` and `--json`, tested above and in the gh-json.sh checks.
# 5. No guard starts grep: this is the whole point of the change. A grep that logs stands first on PATH.
gl=$fixtures/greplog; mkdir "$gl"
printf '#!/bin/sh\necho x >> "%s/grep.log"\nexec "%s" "$@"\n' "$fixtures" "$(command -v grep)" > "$gl/grep"; chmod +x "$gl/grep"
nogrep() { # nogrep <command>: bash-guards.sh answers it without starting grep. An empty log is no proof when the hook did not run.
  checks=$((checks + 1)); rm -f "$fixtures/grep.log"
  ngo=$(PATH="$gl:$PATH" "$BASH" ./bash-guards.sh <<<"$(payload "$1")" 2>/dev/null); ngs=$?
  case $ngs$(verdict "$ngo") in 0allow | 0deny) ;; *) echo "FAIL bash-guards.sh: status $ngs, or no allow or deny answer, so the grep log proves nothing, for: $1"; fail=$((fail + 1)); return ;; esac
  [ ! -s "$fixtures/grep.log" ] || { echo "FAIL bash-guards.sh: started grep for: $1"; fail=$((fail + 1)); }
}
nogrep 'git add -A && git commit -m "feat: x" && git push origin main'; nogrep 'git config core.hooksPath "x"'; nogrep 'git config --get core.hooksPath'
nogrep 'git -c core.hooksPath=x commit -m y'; nogrep 'git worktree remove .claude/worktrees/a'; nogrep 'git checkout -- .'; nogrep 'git clean -n'
nogrep 'gh pr view 1 --json title'; nogrep 'gh api --paginate x'; nogrep 'gh run view 1 --log'
# 6. The guards are written for case-sensitive matching. A hook shell that starts with nocasematch on (an exported BASHOPTS on bash 4.1
# and later; `bash -O` on every version, which is what these checks use) must still answer as the six guards do, which start with it off.
nocase_start() { GUARDS_O=nocasematch; same_six "$PATH" "$(payload "$1")"; GUARDS_O=; }
for c in 'gh PR view 1' 'gh pr view 1 --JSON' 'gh API --paginate x' 'gh pr view 1 --json x' 'git RESET --hard' 'git Restore .' 'git commit -N x' 'git push -F origin main' \
  'git push --FORCE origin main' 'git Clean -fd' 'git CHECKOUT -- .' 'git config core.hooksPath x' 'git status; git push -F origin main' 'ECHO $MY_TOKEN' 'ENV' 'CAT .env'; do
  nocase_start "$c"
done

# lib.sh: frontmatter_already_manual is true only when the awk pass of the lean hooks would find nothing to do.
fm=$fixtures/fm.md
frontmatter() { # frontmatter <expected: yes|no> <file content>
  checks=$((checks + 1)); printf '%s' "$2" > "$fm"
  if (source ./lib.sh; frontmatter_already_manual "$fm" 'name: eli5'); then gf=yes; else gf=no; fi
  [ "$gf" = "$1" ] || { echo "FAIL lib.sh: frontmatter_already_manual expected $1, got $gf for: $2"; fail=$((fail + 1)); }
}
frontmatter yes $'---\nname: eli5\ndisable-model-invocation: true\n---\nbody\n'
frontmatter no $'---\nname: eli5\n---\nbody\n'
frontmatter no $'---\nname: eli5\n---\ndisable-model-invocation: true\n' # the flag is in the body
frontmatter no $'---\ndisable-model-invocation: true\n---\n'             # no name line: the awk pass reports it
frontmatter no $'name: eli5\ndisable-model-invocation: true\n---\n'      # no opening ---
# eli5-lean.sh adds the flag once and leaves the file alone on the next run.
lean=$fixtures/lean; mkdir -p "$lean/.claude/plugins" "$lean/p/skills/eli5"
printf '{"plugins":{"eli5@claude-community":[{"installPath":"%s"}]}}' "$lean/p" > "$lean/.claude/plugins/installed_plugins.json"
printf -- '---\nname: eli5\n---\nbody\n' > "$lean/p/skills/eli5/SKILL.md"
HOME=$lean ./eli5-lean.sh; gf1=$(cat "$lean/p/skills/eli5/SKILL.md"); HOME=$lean ./eli5-lean.sh; gf2=$(cat "$lean/p/skills/eli5/SKILL.md")
checks=$((checks + 1)); [ "$gf1" = $'---\nname: eli5\ndisable-model-invocation: true\n---\nbody' ] && [ "$gf2" = "$gf1" ] \
  || { echo "FAIL eli5-lean.sh: expected the flag once and no change on the second run, got: $gf2"; fail=$((fail + 1)); }
# ponytail-lean.sh removes UserPromptSubmit from the plugin hooks once, and keeps the other events.
mkdir -p "$lean/pt/skills" "$lean/pt/hooks"
printf '{"plugins":{"ponytail@ponytail":[{"installPath":"%s"}]}}' "$lean/pt" > "$lean/.claude/plugins/installed_plugins.json"
printf '{"hooks":{"SessionStart":[1],"UserPromptSubmit":[2]}}' > "$lean/pt/hooks/claude-codex-hooks.json"
pth=$lean/pt/hooks/claude-codex-hooks.json
HOME=$lean ./ponytail-lean.sh; pr1=$?; gp1=$(jq -c . "$pth"); gb1=$(cat "$pth")
HOME=$lean ./ponytail-lean.sh; pr2=$?; gb2=$(cat "$pth")
checks=$((checks + 1)); [ "$pr1$pr2" = 00 ] && [ "$gp1" = '{"hooks":{"SessionStart":[1]}}' ] && [ "$gb2" = "$gb1" ] \
  || { echo "FAIL ponytail-lean.sh: expected exit 0, only SessionStart, and the same bytes on the second run, got: $pr1$pr2 $gb2"; fail=$((fail + 1)); }
# A file that names UserPromptSubmit but cannot be patched (bad JSON, or the key outside .hooks) stays as it was, with exit 1.
for bad in '{"hooks":{"UserPromptSubmit":' '{"UserPromptSubmit":[2]}'; do
  printf '%s' "$bad" > "$pth"
  HOME=$lean ./ponytail-lean.sh 2>/dev/null; pr=$?; pleft=("$lean"/pt/hooks/claude-codex-hooks.json.*)
  checks=$((checks + 1)); [ "$pr" = 1 ] && [ "$(cat "$pth")" = "$bad" ] && [ ! -e "${pleft[0]}" ] \
    || { echo "FAIL ponytail-lean.sh: for [$bad] expected exit 1, no change, no temp file; got $pr, $(cat "$pth"), ${pleft[*]}"; fail=$((fail + 1)); }
done
# On Windows (OSTYPE msys), lib.sh puts the Scoop jq folder before the Scoop shims.
gs=$(HOME=$fixtures PATH="$fixtures/scoop/shims:$PATH" bash -c 'OSTYPE=msys; source ./lib.sh; echo "${PATH%%:*}"')
checks=$((checks + 1)); [ "$gs" = "$fixtures/scoop/apps/jq/current" ] || { echo "FAIL lib.sh: Scoop jq folder not first on PATH: $gs"; fail=$((fail + 1)); }
# $SCOOP, when set, is the Scoop root instead of $HOME/scoop. A Windows path (nuc8: D:\Scoop) becomes the Git Bash form in pure bash.
# A Mac has no /d, so the conversion is checked by itself, and the use of $SCOOP with a path in the Git Bash form.
scoop_root_is() { # scoop_root_is <expected> <SCOOP value, or - for unset>
  checks=$((checks + 1)); gr=$(unset SCOOP; [ "$2" = - ] || export SCOOP=$2; HOME=/h "$BASH" -c 'source ./lib.sh; scoop_root; echo "$SCOOP_ROOT"')
  [ "$gr" = "$1" ] || { echo "FAIL lib.sh: scoop_root gave [$gr], expected [$1], for SCOOP=$2"; fail=$((fail + 1)); }
}
scoop_root_is /d/Scoop 'D:\Scoop'; scoop_root_is /d/Scoop 'D:/Scoop'; scoop_root_is /d/Scoop 'd:\Scoop'
scoop_root_is '/c/Users/a b/scoop' 'C:\Users\a b\scoop'; scoop_root_is /d/Scoop /d/Scoop; scoop_root_is /h/scoop -
mkdir -p "$fixtures/scoop2/apps/jq/current" "$fixtures/scoop3"; : > "$fixtures/scoop2/apps/jq/current/jq.exe"; chmod +x "$fixtures/scoop2/apps/jq/current/jq.exe"
gs=$(SCOOP=$fixtures/scoop2 HOME=$fixtures PATH="$fixtures/scoop/shims:$PATH" "$BASH" -c 'OSTYPE=msys; source ./lib.sh; echo "${PATH%%:*}"')
checks=$((checks + 1)); [ "$gs" = "$fixtures/scoop2/apps/jq/current" ] || { echo "FAIL lib.sh: SCOOP root not used for the jq folder: $gs"; fail=$((fail + 1)); }
gs=$(SCOOP=$fixtures/scoop3 HOME=$fixtures PATH="$fixtures/scoop/shims:$PATH" "$BASH" -c 'OSTYPE=msys; source ./lib.sh; echo "${PATH%%:*}"')
checks=$((checks + 1)); [ "$gs" = "$fixtures/scoop/shims" ] || { echo "FAIL lib.sh: SCOOP set to a root with no jq must not fall back to HOME/scoop: $gs"; fail=$((fail + 1)); }
# The scripts that call jq without a guard of their own source lib.sh too. The Scoop folder holds a logging jq, so a run
# that starts it proves that the script put the folder first.
mkdir -p "$fixtures/.claude/plugins"; echo '{}' > "$fixtures/.claude/plugins/installed_plugins.json"
scoop_jq() { # scoop_jq <folder> <script>: run from the folder with the bare script name, the script starts the jq of the Scoop folder
  checks=$((checks + 1)); : > "$fixtures/jq.log"
  (cd "$1" && HOME=$fixtures OSTYPE=msys HERDR_ENV=1 PATH="$fixtures/scoop/shims:$PATH" "$BASH" "$2" <<<'{}' > /dev/null 2>&1)
  [ -s "$fixtures/jq.log" ] || { echo "FAIL $2 (bare name, in $1): jq did not come from the Scoop folder"; fail=$((fail + 1)); }
}
scoop_jq . context-handoff.sh; scoop_jq . nowledge-lean.sh; scoop_jq . ponytail-lean.sh; scoop_jq . eli5-lean.sh; scoop_jq ../status-line context-bar.sh
# Lint: a script that runs jq must source lib.sh (jq -b, and the Scoop jq first).
for f in *.sh ../status-line/*.sh; do
  case ${f##*/} in test-*.sh | lib.sh) continue ;; esac
  checks=$((checks + 1))
  if grep -qE '(^|[^[:alnum:]_./-])jq[[:space:]]' "$f" && ! grep -q 'lib\.sh' "$f"; then
    echo "FAIL $f: runs jq but does not source lib.sh"; fail=$((fail + 1))
  fi
  # A source line that cuts BASH_SOURCE at the last slash needs the fallback for a bare script name (no slash to cut).
  checks=$((checks + 1))
  if grep -q 'BASH_SOURCE\[0\]%/\*' "$f" && ! grep -q '== "${BASH_SOURCE\[0\]}"' "$f"; then
    echo "FAIL $f: cuts BASH_SOURCE at the last slash with no fallback for a bare script name"; fail=$((fail + 1))
  fi
done
# Lint: no script calls jq around the wrapper of lib.sh (on Windows it adds -b, and the Scoop jq is first on PATH). A call that skips it is
# `command jq`, a path to jq, `jq.exe`, or `$jqb`, and it turns a CR LF into a plain LF on a native jq.exe (Hooks CI run 46820374550). This is
# every script of hooks/ and status-line/, test-hooks.sh too. A comment line is no call; the one allowed place is the wrapper line of lib.sh.
# The patterns are written so that their own lines do not match them. A variable that holds a path to jq (a stand-in in a fixture) is not caught.
cmdpos='(^|[;&|({`]|[$][(]|exec[[:space:]])[[:space:]]*' # where a command starts
jq_bypass="(^|[^[:alnum:]_-])command[[:space:]]+jq([[:space:]]|\$)|[\$][{]?jqb|${cmdpos}\"?[^[:space:];&|(\`]*/jq([.]exe)?\"?([[:space:]]|\$)|${cmdpos}jq[.]exe([[:space:]]|\$)"
for f in *.sh ../status-line/*.sh; do
  checks=$((checks + 1))
  hits=$(grep -nE -- "$jq_bypass" "$f" | grep -vE '^[0-9]+:[[:space:]]*#')
  [[ ${f##*/} == lib.sh ]] && hits=$(grep -vE '^[0-9]+:  jq\(\) \{ [c]ommand jq -b "\$@"; \}$' <<<"$hits")
  [[ -z $hits ]] || { echo "FAIL $f: calls jq without the wrapper of lib.sh: ${hits//$'\n'/ | }"; fail=$((fail + 1)); }
done
# settings.json: the one bash-guards.sh entry has timeout 10. The old guards had 5 on two of the six, and one process now does all six.
checks=$((checks + 1)); gt=$(jq -r '[.hooks.PreToolUse[].hooks[] | select(.command | contains("bash-guards.sh")) | .timeout] | join(",")' ../settings.json)
[ "$gt" = 10 ] || { echo "FAIL settings.json: expected one bash-guards.sh entry with timeout 10, got [$gt]"; fail=$((fail + 1)); }

# status-line/context-bar.sh turns the input into shell assignments with one jq call and runs eval on them. Its input
# is not trusted to have the right types: a value must not become an extra shell word (the fake `pwn` command would
# run and leave $slh/ran), one malformed optional field must not drop the others, and a native jq.exe (CRLF) must not
# leave a CR in a number. Each run has its own HOME and TMPDIR.
sl=../status-line/context-bar.sh slh=$fixtures/sl
mkdir -p "$slh/home" "$slh/tmp" "$slh/bin" "$slh/crlf"
printf '#!/bin/sh\n: > "%s/ran"\n' "$slh" > "$slh/bin/pwn"; chmod +x "$slh/bin/pwn"
printf '%s\n' '{"message":{"usage":{"input_tokens":40000}}}' > "$slh/tr.jsonl"
real_jq=$(type -P jq) # type -P, not command -v: on Windows `jq` is a function here (the wrapper of lib.sh), and a stand-in that runs "jq" would run itself
cat > "$slh/crlf/jq" <<EOF
#!/bin/bash
# a native jq.exe: CRLF at the end of every output line, unless -b is given
for a in "\$@"; do [ "\$a" = -b ] && exec "$real_jq" "\$@"; done
set -o pipefail; "$real_jq" "\$@" | awk '{ printf "%s\r\n", \$0 }'
EOF
chmod +x "$slh/crlf/jq"
bar_check() { # bar_check <label> <glob that the output must match> <input json> [<NAME=value for env>...]
  local label=$1 want=$2 in=$3 out; shift 3; checks=$((checks + 1)); rm -f "$slh/ran"
  out=$(printf '%s' "$in" | env HOME="$slh/home" TMPDIR="$slh/tmp" PATH="$slh/bin:$PATH" "$@" "$BASH" "$sl" 2>&1)
  case $out in
    *$want*) ;;
    *) echo "FAIL context-bar.sh: $label: expected [$want] in: $out"; fail=$((fail + 1)); return ;;
  esac
  case $out in
    *rror* | *division* | *"not found"* | *$'\r'*) echo "FAIL context-bar.sh: $label: error text or a CR in: $out"; fail=$((fail + 1)) ;;
  esac
  [ ! -e "$slh/ran" ] || { echo "FAIL context-bar.sh: $label: an extra shell word ran a command"; fail=$((fail + 1)); }
}
# A two-element array becomes two shell words with `@sh`, and an object or a bad number would stop jq or the arithmetic.
bar_check 'wrong types' 'Opus 5.5*/200k' '{"model":{"display_name":"Opus 5.5"},"cwd":["/","pwn"],"session_id":["s","pwn"],"transcript_path":["/x","pwn"],"context_window":{"context_window_size":["1","pwn"]},"effort":{"level":["high","pwn"]},"rate_limits":["a","pwn"],"prompt_cache":{"warm":["true","pwn"],"ttl":["1h","pwn"],"expires_at":"a[$(pwn)]","hit_ratio":["1","pwn"],"misses":["1","pwn"],"recache_tokens_if_cold":"a[$(pwn)]","last_miss_cause":{"causes":[["a","pwn"],{"x":"pwn"}]}}}'
bar_check 'array model name' '\?' '{"model":{"display_name":["A","pwn"]},"cwd":{"a":"pwn"},"session_id":{"a":"pwn"}}'
# One malformed optional field keeps the model and the window size.
bar_check 'thinking is a boolean' 'Opus 5.5*/100k' '{"model":{"display_name":"Opus 5.5"},"thinking":true,"context_window":{"context_window_size":100000}}'
bar_check 'effort is a string' 'Opus 5.5*/100k' '{"model":{"display_name":"Opus 5.5"},"effort":"high","context_window":{"context_window_size":100000}}'
bar_check 'prompt_cache is a string' 'Opus 5.5*/100k' '{"model":{"display_name":"Opus 5.5"},"prompt_cache":"x","context_window":{"context_window_size":100000}}'
bar_check 'window size is zero' 'Opus 5.5*/200k' '{"model":{"display_name":"Opus 5.5"},"context_window":{"context_window_size":0}}'
# When jq fails on the whole input, the window size still has a positive value for the arithmetic.
checks=$((checks + 1)); gi=$(printf 'not json' | env HOME="$slh/home" TMPDIR="$slh/tmp" "$BASH" "$sl" 2>/dev/null)
case $gi in *'/200k'*) ;; *) echo "FAIL context-bar.sh: unreadable input: expected /200k in: $gi"; fail=$((fail + 1)) ;; esac
# A native jq.exe writes CRLF unless -b: the transcript count must still be a number, and the handoff file is written.
bar_check 'native jq, CRLF' '40k/200k (20%)' '{"model":{"display_name":"Opus"},"session_id":"crlf1","transcript_path":"'"$slh/tr.jsonl"'","context_window":{"context_window_size":200000}}' OSTYPE=msys PATH="$slh/crlf:$slh/bin:$PATH"
checks=$((checks + 1)); [ "$(cat "$slh/tmp/claude-ctx/crlf1" 2>/dev/null)" = 20 ] || { echo "FAIL context-bar.sh: native jq, CRLF: the handoff file does not hold 20"; fail=$((fail + 1)); }

# measure-latency.sh, one run for each event: this checks that the script still fits the hooks, not the times. The "before" is a copy
# with no bash-guards.sh, so the six guards run. It keeps only its report. A bash with no EPOCHREALTIME (3.2) must say so.
mold=$fixtures/mold mtmp=$fixtures/mtmp
mkdir "$mold" "$mtmp" && cp -R ../hooks ../status-line "$mold" && rm "$mold/hooks/bash-guards.sh"
checks=$((checks + 1)); mout=$(TMPDIR=$mtmp "$BASH" ./measure-latency.sh "$mold" .. 1 2>"$fixtures/m.err"); mrc=$?
if [[ -n ${EPOCHREALTIME:-} ]]; then
  mrows=$(grep -cE '^\| (Bash event|Status line|Lean hooks).*\| [0-9.]+ \| [0-9.]+ \|' <<<"$mout")
  mleft=("$mtmp"/*)
  [[ $mrc == 0 && $mrows == 6 && $mout != *WRONG* && ${#mleft[@]} == 1 && $(cat "${mleft[0]}") == "$mout" ]] \
    || { echo "FAIL measure-latency.sh: status $mrc, $mrows of 6 rows measured, in TMPDIR: ${mleft[*]}"; printf '%s\n' "$mout"; cat "$fixtures/m.err"; fail=$((fail + 1)); }
  # No time for a run that failed or did no work. This "before" has a guard that fails from its fourth run (the first timed run of the
  # first event), a status line with no Git or transcript fields, and lean hooks that patch nothing.
  mbad=$fixtures/mbad
  mkdir "$mbad" && cp -R ../hooks ../status-line "$mbad"
  printf '#!/bin/sh\necho . >> "%s/n"\n[ "$(wc -l < "%s/n")" -lt 4 ] || exit 3\necho ok\n' "$mbad" "$mbad" > "$mbad/hooks/bash-guards.sh"
  printf '#!/bin/sh\necho ok\n' > "$mbad/status-line/context-bar.sh"
  printf '#!/bin/sh\n' > "$mbad/hooks/ponytail-lean.sh"; printf '#!/bin/sh\n' > "$mbad/hooks/eli5-lean.sh"
  checks=$((checks + 1)); mout=$(TMPDIR=$mtmp "$BASH" ./measure-latency.sh "$mbad" .. 1 2>/dev/null)
  mfailed=$(grep -c '| not measured: a script of before failed: exit 3' <<<"$mout")
  minvalid=$(grep -c '| not valid: .* of before ' <<<"$mout")
  [[ $mfailed == 4 && $minvalid == 2 ]] \
    || { echo "FAIL measure-latency.sh: a broken before: $mfailed of 4 rows not measured, $minvalid of 2 rows not valid"; printf '%s\n' "$mout"; fail=$((fail + 1)); }
else
  [[ $mrc != 0 ]] && grep -q EPOCHREALTIME "$fixtures/m.err" \
    || { echo "FAIL measure-latency.sh: expected the EPOCHREALTIME message, got status $mrc: $(cat "$fixtures/m.err")"; fail=$((fail + 1)); }
fi

echo "$((checks - fail)) passed, $fail failed"
exit $((fail > 0))
