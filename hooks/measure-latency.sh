#!/usr/bin/env bash
# Latency of the hooks and the status line in two checkouts, on one machine.
# Method and use: docs/windows-hook-latency.md, "How to measure again". The step numbers below are its steps.
#
# usage: bash hooks/measure-latency.sh <before-dir> <after-dir> [runs=20]
#   Each dir is a checkout root, normally a Git worktree. The script runs its hooks/ and status-line/ and
#   writes nothing into it. The report goes to stdout and to one file in ${TMPDIR:-/tmp}.
#   HOOK_BASH=<bash> runs every hook with that shell. Default: as settings.json starts them (by the
#   shebang; the lean hooks with `bash`).
# Needs bash 5 (EPOCHREALTIME), jq, and git. It must still parse in bash 3.2, to say so.
set -u
die() { printf 'measure-latency: %s\n' "$1" >&2; exit 1; }
[[ -n ${EPOCHREALTIME:-} ]] || die "this bash ($BASH_VERSION) has no EPOCHREALTIME. Run the script with bash 5 (Git Bash has it; on macOS use a Homebrew or Nix bash)."
(($# == 2 || $# == 3)) || die 'usage: bash measure-latency.sh <before-dir> <after-dir> [runs]'
runs=${3:-20}
[[ $runs =~ ^[1-9][0-9]*$ ]] || die "runs must be a positive whole number, not '$runs'"
for p in jq git; do type -P "$p" > /dev/null || die "$p is not on PATH"; done
HOOK_BASH=${HOOK_BASH:-} prefix=()
if [[ -n $HOOK_BASH ]]; then
  command -v "$HOOK_BASH" > /dev/null || die "HOOK_BASH is not a program: $HOOK_BASH"
  prefix=("$HOOK_BASH")
fi
for dir in "$1" "$2"; do
  [[ -d $dir/hooks ]] || die "no hooks/ folder in '$dir'. Make a checkout of the revision first: git -c core.autocrlf=false worktree add '$dir' <rev>"
done
before=$(cd "$1" && pwd) after=$(cd "$2" && pwd)

path_was=$PATH
d=${BASH_SOURCE[0]%/*}; [[ $d == "${BASH_SOURCE[0]}" ]] && d=. # a bare script name has no slash to cut
source "$d/lib.sh" # jq -b for the inputs made here
PATH=$path_was # the hooks get the caller's PATH: the Scoop jq that lib.sh puts first would speed up a revision with no Scoop code
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE # an exported one would send the temporary commit to another repository

tmp=${TMPDIR:-/tmp}
tmp=${tmp%/}
work=$(mktemp -d "$tmp/measure-latency.XXXXXX") || die "cannot make a temporary folder in $tmp"
trap 'rm -rf "$work"' EXIT
report=$tmp/hook-latency-$(date +%Y%m%d-%H%M%S).md
: > "$report" || die "cannot write $report"
say() { printf '%s\n' "$1" >> "$report"; } # printed at the end, so the progress lines do not split the table

export ANVIL_PROBE_CACHE=$work/probe # step 2: it holds `no`, so no run calls emacsclient
echo no > "$ANVIL_PROBE_CACHE"
scoop_was=${SCOOP:-not set}
# The status line and lean runs get a temporary HOME, so name the default Scoop root while HOME is the real one.
[[ -n ${SCOOP:-} || ! -d $HOME/scoop ]] || export SCOOP=$HOME/scoop
mkdir -p "$work"/{before,after}/{home,tmp} "$work/shims" "$work/repo" "$work/lean/.claude/plugins"

# Step 2: the four fixed Bash events.
payload() { printf '%s' "$2" | jq -Rsc '{tool_name:"Bash",tool_input:{command:.}}' > "$work/$1.json"; }
heredoc=$'cat > /tmp/notes.md <<\'EOF\'\n'
for ((i = 1; i <= 40; i++)); do heredoc+="line $i of a note with some words"$'\n'; done
payload rg 'rg -n foo src'
payload chain 'git add -A && git commit -m "feat: x" && git push origin main'
payload ls 'ls -la'
payload heredoc "${heredoc}EOF"

# Step 4: one fixed status line input. Its cwd is a small repository with one changed and one untracked file.
repo=$work/repo
tgit() { HOME=$work git -C "$repo" -c user.name=measure -c user.email=measure@localhost -c commit.gpgsign=false -c core.hooksPath=/dev/null -c core.autocrlf=false "$@"; }
{ tgit init -q && echo one > "$repo/tracked" && tgit add tracked && tgit commit -qm one; } || die 'cannot make the temporary Git repository'
echo two >> "$repo/tracked"
: > "$repo/untracked"
echo '{"message":{"usage":{"input_tokens":12,"cache_read_input_tokens":90000,"cache_creation_input_tokens":3000}}}' > "$work/transcript.jsonl"
# Paths go to jq on stdin: MSYS rewrites a path argument for a native jq.exe.
printf '%s\n%s' "$repo" "$work/transcript.jsonl" | jq -Rsc 'split("\n") as [$cwd, $tr] | (now | floor) as $now
  | {model:{display_name:"Opus 5.5 (1M context)"}, cwd:$cwd, transcript_path:$tr, session_id:"lat-1",
     context_window:{context_window_size:1000000}, effort:{level:"high"},
     rate_limits:{five_hour:{used_percentage:12.5, resets_at:($now + 9000)}, seven_day:{used_percentage:3, resets_at:($now + 400000)}},
     prompt_cache:{warm:true, ttl:"1h", expires_at:($now + 3000), hit_ratio:0.97, misses:2, recache_tokens_if_cold:88000}}' > "$work/status.json"

# Step 5: a HOME with five skills that are already patched.
for s in ponytail-gain ponytail-help ponytail-debt ponytail-audit eli5; do
  p=pt; [[ $s != eli5 ]] || p=el
  mkdir -p "$work/lean/$p/skills/$s"
  printf -- '---\nname: %s\ndisable-model-invocation: true\n---\nbody\n' "$s" > "$work/lean/$p/skills/$s/SKILL.md"
done
printf '%s\n%s' "$work/lean/pt" "$work/lean/el" | jq -Rsc 'split("\n") as [$pt, $el]
  | {plugins:{"ponytail@ponytail":[{installPath:$pt}], "eli5@claude-community":[{installPath:$el}]}}' > "$work/lean/.claude/plugins/installed_plugins.json"

# Step 7: logging shims. Each appends its name and runs the real program.
COUNTED='jq grep cat dirname basename date mktemp awk cp mv rm cut wc tr git'
for p in $COUNTED; do
  real=$(type -P "$p") || continue
  printf '#!/bin/sh\necho %s >> "$COUNT_LOG"\nexec "%s" "$@"\n' "$p" "$real" > "$work/shims/$p"
  chmod +x "$work/shims/$p"
done

GUARDS='block-git-destructive block-env-dump block-secret-file-read enforce-modern-cli gh-json redirect-to-anvil'
scripts() { # scripts <checkout>: the scripts that event $ev runs there
  local g
  case $ev in
    status) echo status-line/context-bar.sh ;;
    lean) echo hooks/ponytail-lean.sh hooks/eli5-lean.sh ;;
    *)
      if [[ -f $1/hooks/bash-guards.sh ]]; then echo hooks/bash-guards.sh
      else for g in $GUARDS; do echo "hooks/$g.sh"; done; fi ;;
  esac
}

run() { # run <before|after>: one run of event $ev in that checkout; status 1 when a script of it fails
  local dir=${!1} list=list_$1 f pids='' rc=0
  case $ev in
    status) HOME=$work/$1/home TMPDIR=$work/$1/tmp ${prefix[@]+"${prefix[@]}"} "$dir/status-line/context-bar.sh" < "$work/status.json" || rc=1 ;;
    lean) for f in ${!list}; do HOME=$work/lean "${HOOK_BASH:-bash}" "$dir/$f" < /dev/null || rc=1; done ;;
    *) # step 3: the old guards start in parallel, as Claude Code starts the hooks of one event
      for f in ${!list}; do ${prefix[@]+"${prefix[@]}"} "$dir/$f" < "$work/$ev.json" & pids+=" $!"; done
      for f in $pids; do wait "$f" || rc=1; done ;;
  esac
  return $rc
}

# Why event $ev cannot be measured in a checkout, or nothing. A missing or failing script would time as a fast run.
problem() { # problem <before|after>
  local dir=${!1} list=list_$1 f
  for f in ${!list}; do [[ -f $dir/$f ]] || { echo "$1 has no $f"; return; }; done
  run "$1" > "$work/out" 2> "$work/err" || { f=; IFS= read -r f < "$work/err"; echo "a script of $1 failed: ${f//|/ }"; return; }
  [[ $ev == lean || -s $work/out ]] || echo "the scripts of $1 printed nothing"
}

# Step 7: the programs of one run. HOME and SCOOP name no Scoop, so lib.sh does not put the real jq.exe before the shim.
programs() { # programs <before|after>
  : > "$work/count"
  HOME=$work/$1/home SCOOP=$work/no-scoop COUNT_LOG=$work/count PATH=$work/shims:$PATH run "$1" > /dev/null 2>&1
  sort "$work/count" | uniq -c | awk '{ s = s (NR > 1 ? ", " : "") $1 " " $2; n += $1; if ($2 == "jq") jq = 1 }
    END { printf "%d (%s)%s", n, s, jq ? "" : " WRONG: no jq seen" }'
}

cpu() { # step 6: cpu <before|after>: user and sys seconds of $runs runs, children included
  local TIMEFORMAT='%3U %3S' j t
  t=$({ time for ((j = 0; j < runs; j++)); do run "$1" > /dev/null 2>&1; done; } 2>&1)
  echo "${t//,/.}" # some locales write a decimal comma
}

rev_of() { # rev_of <checkout>
  local r
  [[ -e $1/.git ]] && r=$(git -C "$1" rev-parse --short HEAD 2> /dev/null) || { echo 'unknown (not a Git checkout root)'; return; }
  [[ -z $(git -C "$1" --no-optional-locks status --porcelain -- hooks status-line 2> /dev/null) ]] || r+=', with uncommitted changes in hooks/ or status-line/'
  echo "$r"
}

say '# Hook latency: before and after'
say ''
say "- Date: $(date '+%Y-%m-%d %H:%M %z')"
say "- before: $(rev_of "$before")"
say "- after: $(rev_of "$after")"
say "- Machine: $(uname -sm), OSTYPE=$OSTYPE"
say "- Script shell: bash $BASH_VERSION"
if [[ -n $HOOK_BASH ]]; then
  say "- Hook shell: HOOK_BASH=$HOOK_BASH, bash $("$HOOK_BASH" -c 'echo "$BASH_VERSION"')"
else
  say "- Hook shell: by shebang, as in settings.json. /bin/bash is $(/bin/bash -c 'echo "$BASH_VERSION"'), bash on PATH is $(bash -c 'echo "$BASH_VERSION"')"
fi
say "- jq: $(jq --version) at $(type -P jq)"
say "- SCOOP: $scoop_was"
say "- eza (changes what the ls -la event does): $(type -P eza > /dev/null && echo found || echo 'not found')"
say ''
say '| Event | Wall ms before | Wall ms after | After - before, ms (se) | Change | CPU ms before | CPU ms after | Programs before | Programs after |'
say '|---|---|---|---|---|---|---|---|---|'

for ev in rg chain ls heredoc status lean; do
  case $ev in
    rg) label='Bash event: `rg -n foo src`' ;;
    chain) label='Bash event: `git add -A && git commit -m ... && git push origin main`' ;;
    ls) label='Bash event: `ls -la`' ;;
    heredoc) label="Bash event: \`cat > f <<'EOF'\`, 40-line body" ;;
    status) label='Status line (`context-bar.sh`)' ;;
    lean) label='Lean hooks (`ponytail-lean.sh`, `eli5-lean.sh`), skills patched' ;;
  esac
  printf 'measuring: %s\n' "$label" >&2
  # shellcheck disable=SC2034  # run() and problem() read them as ${!list}
  list_before=$(scripts "$before") list_after=$(scripts "$after")
  why=$(problem before)
  [[ -n $why ]] || why=$(problem after)
  if [[ -n $why ]]; then
    say "| $label | not measured: $why | | | | | | | |"
    continue
  fi
  for i in 1 2; do run before > /dev/null 2>&1; run after > /dev/null 2>&1; done # step 6: 2 warm-up runs
  count_before=$(programs before) count_after=$(programs after)
  ta=0 tb=0 diffs=
  for ((i = 0; i < runs; i++)); do # steps 6 and 8: wall time in microseconds, paired: before, after, before, after
    s=${EPOCHREALTIME/[.,]/}; run before > /dev/null 2>&1
    m=${EPOCHREALTIME/[.,]/}; run after > /dev/null 2>&1
    e=${EPOCHREALTIME/[.,]/}
    ta=$((ta + m - s)) tb=$((tb + e - m)) diffs+=" $((e - m - (m - s)))"
  done
  row=$(awk -v n="$runs" -v ta="$ta" -v tb="$tb" -v diffs="$diffs" -v ca="$(cpu before)" -v cb="$(cpu after)" 'BEGIN {
    split(diffs, d, " "); mean = (tb - ta) / n
    for (i = 1; i <= n; i++) v += (d[i] - mean) ^ 2
    se = n > 1 ? sqrt(v / (n - 1) / n) : 0
    split(ca, a, " "); split(cb, b, " ")
    printf "%.1f | %.1f | %+.1f (%.1f) | %+.0f %% | %.1f | %.1f", ta / n / 1000, tb / n / 1000, mean / 1000, se / 1000,
      100 * (tb - ta) / ta, (a[1] + a[2]) / n * 1000, (b[1] + b[2]) / n * 1000
  }')
  say "| $label | $row | $count_before | $count_after |"
done

say ''
say "Runs: $runs for each side, after 2 warm-up runs. Wall: mean per run. se: standard error of the paired difference. CPU: user+sys per run. A checkout with no bash-guards.sh runs its six guards in parallel."
say "Programs: external processes of one run, counted by shims for these names only: $COUNTED. Another program (such as mkdir) is not counted."
cat "$report"
printf 'Report: %s\n' "$report" >&2
