#!/usr/bin/env bash
# Latency of the hooks and the status line in two checkouts, on one machine.
# Method and use: docs/windows-hook-latency.md, "How to measure again". The step numbers below are its steps.
#
# usage: bash hooks/measure-latency.sh <before-dir> <after-dir> [runs=20]
#   Each dir is a checkout root, normally a Git worktree. The script runs its hooks/ and status-line/ and
#   writes nothing into it. The report goes to stdout and, after the last row, to a new file in
#   ${TMPDIR:-/tmp}, which the last line names.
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
trap 'PATH=$path_was; rm -rf "$work"' EXIT # PATH: a signal can arrive while the counting shims are first
# On INT or TERM, wait for the guards that run in the background before the scratch folder goes. Ctrl-C does not stop them
# (a script starts them with INT ignored). A second signal ends the script at once.
stop() { trap - INT TERM; wait; exit "$1"; }
trap 'stop 130' INT
trap 'stop 143' TERM
report=$work/report.md # in the scratch folder until the last row, so a stopped run leaves no partial report
say() { printf '%s\n' "$1" >> "$report"; } # printed at the end, so the progress lines do not split the table

export ANVIL_PROBE_CACHE=$work/probe # step 2: it holds `no`, so no run calls emacsclient
echo no > "$ANVIL_PROBE_CACHE"
scoop_was=${SCOOP:-not set}
# The status line and lean runs get a temporary HOME, so name the default Scoop root while HOME is the real one.
[[ -n ${SCOOP:-} || ! -d $HOME/scoop ]] || export SCOOP=$HOME/scoop
mkdir -p "$work"/{before,after}/{home,tmp} "$work/shims" "$work/repo"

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
# symbolic-ref names the branch itself, so no init.defaultBranch setting can change it or clash with it.
{ tgit init -q && tgit symbolic-ref HEAD refs/heads/latency-branch && echo one > "$repo/tracked" && tgit add tracked && tgit commit -qm one; } \
  || die 'cannot make the temporary Git repository'
echo two >> "$repo/tracked"
: > "$repo/untracked"
echo '{"message":{"usage":{"input_tokens":12,"cache_read_input_tokens":90000,"cache_creation_input_tokens":3000}}}' > "$work/transcript.jsonl"
# Paths go to jq on stdin: MSYS rewrites a path argument for a native jq.exe.
printf '%s\n%s' "$repo" "$work/transcript.jsonl" | jq -Rsc 'split("\n") as [$cwd, $tr] | (now | floor) as $now
  | {model:{display_name:"Opus 5.5 (1M context)"}, cwd:$cwd, transcript_path:$tr, session_id:"lat-1",
     context_window:{context_window_size:1000000}, effort:{level:"high"},
     rate_limits:{five_hour:{used_percentage:12.5, resets_at:($now + 9000)}, seven_day:{used_percentage:3, resets_at:($now + 400000)}},
     prompt_cache:{warm:true, ttl:"1h", expires_at:($now + 3000), hit_ratio:0.97, misses:2, recache_tokens_if_cold:88000}}' > "$work/status.json"

# Step 5: a HOME with five skills. The timed runs get them already patched, the proof run of each side unpatched.
lean_home() { # lean_home <HOME> <more frontmatter, or nothing>
  local s p
  mkdir -p "$1/.claude/plugins"
  for s in ponytail-gain ponytail-help ponytail-debt ponytail-audit eli5; do
    p=pt; [[ $s != eli5 ]] || p=el
    mkdir -p "$1/$p/skills/$s"
    printf -- '---\nname: %s\n%s---\nbody\n' "$s" "$2" > "$1/$p/skills/$s/SKILL.md"
  done
  printf '%s\n%s' "$1/pt" "$1/el" | jq -Rsc 'split("\n") as [$pt, $el]
    | {plugins:{"ponytail@ponytail":[{installPath:$pt}], "eli5@claude-community":[{installPath:$el}]}}' > "$1/.claude/plugins/installed_plugins.json"
}
lean_home "$work/lean" $'disable-model-invocation: true\n'
lean_home "$work/proof.before" ''
lean_home "$work/proof.after" ''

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

# run <before|after> [<HOME of the lean hooks>]: one run of event $ev in that checkout. The status is that of a script that failed.
run() {
  local dir=${!1} list=list_$1 lean=${2:-$work/lean} f pids='' rc=0
  case $ev in
    status) HOME=$work/$1/home TMPDIR=$work/$1/tmp ${prefix[@]+"${prefix[@]}"} "$dir/status-line/context-bar.sh" < "$work/status.json" || rc=$? ;;
    lean) for f in ${!list}; do HOME=$lean "${HOOK_BASH:-bash}" "$dir/$f" < /dev/null || rc=$?; done ;;
    *) # step 3: the old guards start in parallel, as Claude Code starts the hooks of one event
      for f in ${!list}; do ${prefix[@]+"${prefix[@]}"} "$dir/$f" < "$work/$ev.json" & pids+=" $!"; done
      for f in $pids; do wait "$f" || rc=$?; done ;;
  esac
  return "$rc"
}

# No row may show the time of a run that failed or did not do its work: a run that does less is a fast run.
check() { # check <before|after> <exit status of the run>: sets why and returns 1 for such a run
  local f=''
  if (($2 != 0)); then
    IFS= read -r f < "$work/err"
    why="not measured: a script of $1 failed: exit $2${f:+, ${f//|/ }}"
  elif [[ $ev != lean && ! -s $work/out ]]; then
    why="not measured: the scripts of $1 printed nothing"
  elif [[ $ev == status ]]; then
    IFS= read -r -d '' f < "$work/out" # the Git fields of the repository of step 4, and the 93k tokens of its transcript
    [[ $f == *latency-branch* && $f == *'+1'* && $f == *'?1'* && $f == *93k/* ]] && return 0
    why="not valid: the status line of $1 lacks the Git fields (latency-branch, +1, ?1) or the transcript tokens (93k)"
  else
    return 0
  fi
  return 1
}

# A run with patched skills leaves no trace, so one run for each side on unpatched copies shows that the lean hooks reach them.
lean_proof() { # lean_proof <before|after>
  local f rc=0
  run "$1" "$work/proof.$1" > "$work/out" 2> "$work/err" || rc=$?
  check "$1" "$rc" || return 1
  for f in "$work/proof.$1"/{pt,el}/skills/*/SKILL.md; do
    [[ $(< "$f") == *'disable-model-invocation: true'* ]] || { why="not valid: the lean hooks of $1 did not patch the skills"; return 1; }
  done
}

# One checked run. It sets wall (microseconds) and appends "user sys" seconds of the same run to <cpu file> (step 6).
sample() { # sample <before|after> [<cpu file>]
  local TIMEFORMAT='%3U %3S' rc='' s='' e=''
  { s=${EPOCHREALTIME/[.,]/}; time run "$1" > "$work/out" 2> "$work/err"; rc=$?; e=${EPOCHREALTIME/[.,]/}; } 2>> "${2:-/dev/null}"
  [[ -n $e ]] || { why="not measured: no wall time for a run of $1"; return 1; } # the CPU file did not open, so nothing ran
  wall=$((e - s))
  check "$1" "$rc"
}

# Step 7: the programs of one run, in count. HOME and SCOOP name no Scoop, so lib.sh does not put the real jq.exe before the shim.
programs() { # programs <before|after>
  local rc=0
  : > "$work/count"
  HOME=$work/$1/home SCOOP=$work/no-scoop COUNT_LOG=$work/count PATH=$work/shims:$PATH run "$1" > "$work/out" 2> "$work/err" || rc=$?
  check "$1" "$rc" || return 1
  count=$(sort "$work/count" | uniq -c | awk '{ s = s (NR > 1 ? ", " : "") $1 " " $2; n += $1; if ($2 == "jq") jq = 1 }
    END { printf "%d (%s)%s", n, s, jq ? "" : " WRONG: no jq seen" }')
}

# Sets row, count_before, and count_after for event $ev, or sets why and returns 1.
measure() {
  local side list dir f i first diffs='' wall_before=0 wall_after=0
  for side in before after; do
    list=list_$side dir=${!side}
    for f in ${!list}; do [[ -f $dir/$f ]] || { why="not measured: $side has no $f"; return 1; }; done
  done
  if [[ $ev == lean ]]; then lean_proof before && lean_proof after || return 1; fi
  for i in 1 2; do sample before && sample after || return 1; done # step 6: 2 warm-up runs
  programs before || return 1
  count_before=$count
  programs after || return 1
  count_after=$count
  : > "$work/cpu.before"
  : > "$work/cpu.after"
  for ((i = 0; i < runs; i++)); do # steps 6 and 8: paired: before, after, before, after
    sample before "$work/cpu.before" || return 1
    first=$wall
    sample after "$work/cpu.after" || return 1
    wall_before=$((wall_before + first)) wall_after=$((wall_after + wall)) diffs+=" $((wall - first))"
  done
  row=$(awk -v n="$runs" -v wall_before="$wall_before" -v wall_after="$wall_after" -v diffs="$diffs" '
    { gsub(/,/, ".") } # some locales write a decimal comma
    !/^[0-9]+\.[0-9]+ [0-9]+\.[0-9]+$/ { next }
    FILENAME == ARGV[1] { cpu_before += $1 + $2; records_before++; next }
    { cpu_after += $1 + $2; records_after++ }
    END {
      if (records_before != n || records_after != n) exit 1 # a lost record would make a smaller mean
      split(diffs, d, " "); mean = (wall_after - wall_before) / n
      for (i = 1; i <= n; i++) v += (d[i] - mean) ^ 2
      se = n > 1 ? sqrt(v / (n - 1) / n) : 0
      printf "%.1f | %.1f | %+.1f (%.1f) | %+.0f %% | %.1f | %.1f", wall_before / n / 1000, wall_after / n / 1000, mean / 1000, se / 1000,
        100 * (wall_after - wall_before) / wall_before, cpu_before / n * 1000, cpu_after / n * 1000
    }' "$work/cpu.before" "$work/cpu.after") || { why='not measured: the CPU time of a sample is missing'; return 1; }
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
  # shellcheck disable=SC2034  # run() and measure() read them as ${!list}
  list_before=$(scripts "$before") list_after=$(scripts "$after")
  if measure; then say "| $label | $row | $count_before | $count_after |"
  else say "| $label | $why | | | | | | | |"; fi
done

say ''
say "Runs: $runs for each side, after 2 warm-up runs. Wall: mean per run. se: standard error of the paired difference. CPU: user+sys per run, of the same runs. A checkout with no bash-guards.sh runs its six guards in parallel."
say "Programs: external processes of one run, counted by shims for these names only: $COUNTED. Another program (such as mkdir) is not counted."
cat "$report"
trap '' INT TERM # a signal must not stop the move half way; mktemp and mv inherit this
saved=$(mktemp "$tmp/hook-latency.XXXXXX") && mv -f "$report" "$saved" || {
  [[ -z $saved ]] || rm -f "$saved" # the empty file of mktemp
  trap - EXIT # keep the scratch folder: it holds the report
  die "cannot save the report in $tmp. It stays in $report"
}
printf 'Report: %s\n' "$saved" >&2
