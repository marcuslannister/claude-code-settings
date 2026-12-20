#!/bin/bash
# Self-check for Claude Code hooks, lib.sh helpers, settings.json, and status-line/context-bar.sh.
cd "$(dirname "$0")" || exit 1
fail=0 checks=0

# The jq of the hooks, from the one place: on Windows lib.sh makes `jq` a wrapper that adds -b and puts the direct Scoop jq first.
# A native jq.exe reads stdin in text mode and drops the CR of a CR LF, so a call that skips the wrapper turns a CR LF fixture into a plain LF.
source ./lib.sh
payload() { printf '%s' "$1" | jq -Rsc '{tool_name:"Bash",tool_input:{command:.}}'; }

# Round-trip check: lib.sh's jq -b must preserve CR bytes through encode and decode.
crlf_text=$'a\r\nb'
checks=$((checks + 1)); crlf_back=$(payload "$crlf_text" | jq -r '.tool_input.command')
[[ $crlf_back == "$crlf_text" ]] || { echo "FAIL lib.sh jq -b: a CR LF did not survive the round trip"; fail=$((fail + 1)); }

# Sets REPLY to the hook's permissionDecision, `none` when silent, or `malformed`.
verdict_of() {
  local o=$1
  [[ -n $o ]] || { REPLY=none; return; }
  if [[ $o == '{'*'}' && $o != *$'\n{'* && $o == *'"hookEventName": "PreToolUse"'* ]]; then
    if [[ $o == *'"permissionDecision": "deny"'* && $o == *'"permissionDecisionReason": "'* ]]; then
      REPLY=deny; return
    fi
  fi
  REPLY=$(jq -r '.hookSpecificOutput.permissionDecision // "malformed"' 2>/dev/null <<<"$o" || echo malformed)
}

unset SCOOP # lib.sh reads it on Windows; the Scoop checks below set their own
fixtures=$(mktemp -d "${TMPDIR:-/tmp}/hooks-fixtures.XXXXXX") || { echo "FAIL: cannot create the fixture folder"; exit 1; }
trap 'rm -rf "$fixtures"' EXIT

# Fake Scoop install under $fixtures (used as HOME by the Scoop checks below):
# jq.exe makes lib.sh put the folder first on PATH on Windows, and the jq beside it logs each call and runs the real jq.
sj=$fixtures/scoop/apps/jq/current
mkdir -p "$sj" "$fixtures/scoop/shims"; : > "$sj/jq.exe"; chmod +x "$sj/jq.exe"
printf '#!/bin/sh\necho used >> "%s/jq.log"\nexec "%s" "$@"\n' "$fixtures" "$(type -P jq)" > "$sj/jq"; chmod +x "$sj/jq"

# --- block-skill-copy-edit.sh ---------------------------------------------------------------------
copy_root=$fixtures/copy
mkdir -p "$copy_root/copy/refs" "$copy_root/plain"
printf '%s\nskill-matrix\n' "$copy_root/source" > "$copy_root/copy/.agent-scripts-copy"

copy_decision() { # copy_decision <expected: none|deny> <tool_name> <tool_input-json>
  checks=$((checks + 1))
  local o; o=$(printf '{"tool_name":"%s","tool_input":%s}' "$2" "$3" | ./block-skill-copy-edit.sh 2>/dev/null) || o=crashed
  verdict_of "$o"
  if [ "$REPLY" != "$1" ]; then
    echo "FAIL block-skill-copy-edit.sh: expected $1, got $REPLY for: $2 $3"
    fail=$((fail + 1))
  fi
}

copy_decision deny  Edit  "{\"file_path\":\"$copy_root/copy/SKILL.md\"}"
copy_decision deny  Write "{\"file_path\":\"$copy_root/copy/refs/notes.md\"}"
copy_decision deny  mcp__anvil-emacs-eval__file-replace-string "{\"path\":\"$copy_root/copy/SKILL.md\"}"
copy_decision deny  mcp__anvil-emacs-eval__data-set-path "{\"file\":\"$copy_root/copy/x.json\",\"path\":\"a.b\"}"
copy_decision deny  mcp__anvil-emacs-eval__file-batch-across "{\"file-ops-json\":\"[{\\\"path\\\":\\\"$copy_root/plain/a.md\\\"},{\\\"path\\\":\\\"$copy_root/copy/SKILL.md\\\"}]\"}"
copy_decision deny  mcp__anvil-emacs-eval__sexp-rename-symbol "{\"scope\":\"$copy_root/plain/a.el, $copy_root/copy/b.el\"}"
copy_decision deny  mcp__anvil-emacs-eval__sexp-replace-call "{\"scope\":\"$copy_root/copy/refs\"}"
copy_decision deny  mcp__anvil-emacs-eval__sexp-rename-symbol "{\"scope\":\"$copy_root\"}"
copy_decision none  mcp__anvil-emacs-eval__sexp-rename-symbol "{\"scope\":\"$copy_root/plain\"}"
copy_decision none  mcp__anvil-emacs-eval__sexp-rename-symbol "{\"scope\":\"project\"}"
git -C "$copy_root" init -q && echo '/copy/' > "$copy_root/.gitignore"
copy_decision deny  mcp__anvil-emacs-eval__sexp-rename-symbol "{\"scope\":\"$copy_root\"}"
copy_decision none  Edit  "{\"file_path\":\"$copy_root/plain/SKILL.md\"}"
copy_decision none  mcp__anvil-emacs-eval__data-set-path "{\"file\":\"$copy_root/plain/x.json\",\"path\":\"a.b\"}"

# Windows drive-root walk must stop in pure bash without spawning dirname.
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
  verdict_of "$(printf %s "$json" | DIRNAME_COUNT="$copy_root/count" PATH="$copy_root/shim:$PATH" ./block-skill-copy-edit.sh 2>/dev/null)"
  calls=$(cat "$copy_root/count")
  if [ "$REPLY" != none ] || [ "$calls" -ne 0 ]; then
    echo "FAIL block-skill-copy-edit.sh: drive path $dp gave $REPLY after $calls dirname calls (expected none, 0 dirname calls)"
    fail=$((fail + 1))
  fi
done
reason=$(printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$copy_root/copy/refs/notes.md" | ./block-skill-copy-edit.sh | jq -r '.hookSpecificOutput.permissionDecisionReason')
checks=$((checks + 1)); [[ $reason == *"$copy_root/source/refs/notes.md"* ]] || { echo "FAIL block-skill-copy-edit.sh: reason does not name the source file: $reason"; fail=$((fail + 1)); }

# --- context-handoff.sh ---------------------------------------------------------------------------
ctx_tmp=$fixtures/ctx; mkdir -p "$ctx_tmp/claude-ctx"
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

# --- lib.sh frontmatter + SessionStart lean hooks -------------------------------------------------
fm=$fixtures/fm.md
frontmatter() { # frontmatter <expected: yes|no> <file content>
  checks=$((checks + 1)); printf '%s' "$2" > "$fm"
  if (source ./lib.sh; frontmatter_already_manual "$fm" 'name: eli5'); then gf=yes; else gf=no; fi
  [ "$gf" = "$1" ] || { echo "FAIL lib.sh: frontmatter_already_manual expected $1, got $gf for: $2"; fail=$((fail + 1)); }
}
frontmatter yes $'---\nname: eli5\ndisable-model-invocation: true\n---\nbody\n'
frontmatter no $'---\nname: eli5\n---\nbody\n'
frontmatter no $'---\nname: eli5\n---\ndisable-model-invocation: true\n'
frontmatter no $'---\ndisable-model-invocation: true\n---\n'
frontmatter no $'name: eli5\ndisable-model-invocation: true\n---\n'

lean=$fixtures/lean; mkdir -p "$lean/.claude/plugins" "$lean/p/skills/eli5"
printf '%s' "$lean/p" | jq -Rsc '{plugins:{"eli5@claude-community":[{installPath:.}]}}' > "$lean/.claude/plugins/installed_plugins.json"
printf -- '---\nname: eli5\n---\nbody\n' > "$lean/p/skills/eli5/SKILL.md"
HOME=$lean ./eli5-lean.sh; gf1=$(cat "$lean/p/skills/eli5/SKILL.md"); HOME=$lean ./eli5-lean.sh; gf2=$(cat "$lean/p/skills/eli5/SKILL.md")
checks=$((checks + 1)); [ "$gf1" = $'---\nname: eli5\ndisable-model-invocation: true\n---\nbody' ] && [ "$gf2" = "$gf1" ] \
  || { echo "FAIL eli5-lean.sh: expected the flag once and no change on the second run, got: $gf2"; fail=$((fail + 1)); }

mkdir -p "$lean/pt/skills" "$lean/pt/hooks"
printf '%s' "$lean/pt" | jq -Rsc '{plugins:{"ponytail@ponytail":[{installPath:.}]}}' > "$lean/.claude/plugins/installed_plugins.json"
printf '{"hooks":{"SessionStart":[1],"UserPromptSubmit":[2]}}' > "$lean/pt/hooks/claude-codex-hooks.json"
pth=$lean/pt/hooks/claude-codex-hooks.json
HOME=$lean ./ponytail-lean.sh; pr1=$?; gp1=$(jq -c . "$pth"); gb1=$(cat "$pth")
HOME=$lean ./ponytail-lean.sh; pr2=$?; gb2=$(cat "$pth")
checks=$((checks + 1)); [ "$pr1$pr2" = 00 ] && [ "$gp1" = '{"hooks":{"SessionStart":[1]}}' ] && [ "$gb2" = "$gb1" ] \
  || { echo "FAIL ponytail-lean.sh: expected exit 0, only SessionStart, and the same bytes on the second run, got: $pr1$pr2 $gb2"; fail=$((fail + 1)); }
for bad in '{"hooks":{"UserPromptSubmit":' '{"UserPromptSubmit":[2]}'; do
  printf '%s' "$bad" > "$pth"
  HOME=$lean ./ponytail-lean.sh 2>/dev/null; pr=$?; pleft=("$lean"/pt/hooks/claude-codex-hooks.json.*)
  checks=$((checks + 1)); [ "$pr" = 1 ] && [ "$(cat "$pth")" = "$bad" ] && [ ! -e "${pleft[0]}" ] \
    || { echo "FAIL ponytail-lean.sh: for [$bad] expected exit 1, no change, no temp file; got $pr, $(cat "$pth"), ${pleft[*]}"; fail=$((fail + 1)); }
done

if command -v python3 >/dev/null 2>&1; then
  mkdir -p "$lean/nm/scripts"
  printf '%s' "$lean/nm" | jq -Rsc '{plugins:{"nowledge-mem@nowledge-community":[{installPath:.}]}}' > "$lean/.claude/plugins/installed_plugins.json"
  nms=$lean/nm/scripts/nmem-hook-context.py
  printf 'def main():\n    if is_grok_runtime():\n        return 0\n    if event == "UserPromptSubmit":\n        return 0\n' > "$nms"
  HOME=$lean ./nowledge-lean.sh; nr1=$?; nb1=$(cat "$nms")
  HOME=$lean ./nowledge-lean.sh; nr2=$?; nb2=$(cat "$nms")
  checks=$((checks + 1)); [[ "$nr1$nr2" == 00 && "$nb1" == *"# local patch: nowledge-lean"* && "$nb2" == "$nb1" ]] \
    || { echo "FAIL nowledge-lean.sh: expected idempotent patch and exit 00, got $nr1$nr2"; fail=$((fail + 1)); }
  printf 'def main():\n    return 0\n' > "$nms"
  HOME=$lean ./nowledge-lean.sh 2>/dev/null; nr3=$?
  checks=$((checks + 1)); [ "$nr3" = 1 ] || { echo "FAIL nowledge-lean.sh: expected exit 1 when anchor missing, got $nr3"; fail=$((fail + 1)); }
fi

# --- lib.sh Scoop PATH + script lints -------------------------------------------------------------
gs=$(HOME=$fixtures PATH="$fixtures/scoop/shims:$PATH" "$BASH" -c 'OSTYPE=msys; source ./lib.sh; echo "${PATH%%:*}"')
checks=$((checks + 1)); [ "$gs" = "$fixtures/scoop/apps/jq/current" ] || { echo "FAIL lib.sh: Scoop jq folder not first on PATH: $gs"; fail=$((fail + 1)); }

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

mkdir -p "$fixtures/.claude/plugins"; echo '{}' > "$fixtures/.claude/plugins/installed_plugins.json"
scoop_jq() { # scoop_jq <folder> <script>
  checks=$((checks + 1)); : > "$fixtures/jq.log"
  (cd "$1" && HOME=$fixtures OSTYPE=msys HERDR_ENV=1 PATH="$fixtures/scoop/shims:$PATH" "$BASH" "$2" <<<'{}' > /dev/null 2>&1)
  [ -s "$fixtures/jq.log" ] || { echo "FAIL $2 (bare name, in $1): jq did not come from the Scoop folder"; fail=$((fail + 1)); }
}
scoop_jq . context-handoff.sh; scoop_jq . nowledge-lean.sh; scoop_jq . ponytail-lean.sh; scoop_jq . eli5-lean.sh; scoop_jq ../status-line context-bar.sh

for f in *.sh ../status-line/*.sh; do
  case ${f##*/} in test-*.sh | lib.sh) continue ;; esac
  checks=$((checks + 1))
  if grep -qE '(^|[^[:alnum:]_./-])jq[[:space:]]' "$f" && ! grep -q 'lib\.sh' "$f"; then
    echo "FAIL $f: runs jq but does not source lib.sh"; fail=$((fail + 1))
  fi
  checks=$((checks + 1))
  if grep -q 'BASH_SOURCE\[0\]%/\*' "$f" && ! grep -q '== "${BASH_SOURCE\[0\]}"' "$f"; then
    echo "FAIL $f: cuts BASH_SOURCE at the last slash with no fallback for a bare script name"; fail=$((fail + 1))
  fi
done

cmdpos='(^|[;&|({`]|[$][(]|exec[[:space:]])[[:space:]]*'
jq_bypass="(^|[^[:alnum:]_-])command[[:space:]]+jq([[:space:]]|\$)|[\$][{]?jqb|${cmdpos}\"?[^[:space:];&|(\`]*/jq([.]exe)?\"?([[:space:]]|\$)|${cmdpos}jq[.]exe([[:space:]]|\$)"
for f in *.sh ../status-line/*.sh; do
  checks=$((checks + 1))
  hits=$(grep -nE -- "$jq_bypass" "$f" | grep -vE '^[0-9]+:[[:space:]]*#')
  [[ ${f##*/} == lib.sh ]] && hits=$(grep -vE '^[0-9]+:  jq\(\) \{ [c]ommand jq -b "\$@"; \}$' <<<"$hits")
  [[ -z $hits ]] || { echo "FAIL $f: calls jq without the wrapper of lib.sh: ${hits//$'\n'/ | }"; fail=$((fail + 1)); }
done

# --- settings.json invariants ---------------------------------------------------------------------
checks=$((checks + 1)); jq empty ../settings.json 2>/dev/null || { echo "FAIL settings.json: invalid JSON"; fail=$((fail + 1)); }
# The whole-server wildcards would also approve tools that run any command, and Bash rules do not match MCP tools.
checks=$((checks + 1)); ga=$(jq -r '[(.permissions.allow[] | select(test("^mcp__anvil(-emacs-eval)?__(\\*|shell-run|emacs-eval(-async)?$|nelisp)"))), (if .permissions.deny | index("mcp__anvil-emacs-eval__shell-run") then empty else "shell-run not denied" end)] | join(",")' ../settings.json)
[ -z "$ga" ] || { echo "FAIL settings.json: Anvil tools that run commands must not be approved, got [$ga]"; fail=$((fail + 1)); }
checks=$((checks + 1)); gd=$(jq -r '[.permissions.deny[] | select(. == "mcp__anvil-emacs-eval__org-*" or . == "WebFetch" or . == "Bash(git restore:*)" or . == "Bash(git commit --no-verify:*)" or . == "Bash(env)")] | sort | join(",")' ../settings.json)
[ "$gd" = 'Bash(env),Bash(git commit --no-verify:*),Bash(git restore:*),WebFetch,mcp__anvil-emacs-eval__org-*' ] \
  || { echo "FAIL settings.json: missing expected deny rules, got [$gd]"; fail=$((fail + 1)); }
checks=$((checks + 1)); gr=$(jq -r '[.. | strings | select(test("bash-guards|redirect-to-anvil|block-git-destructive|block-env-dump|block-secret-file-read|enforce-modern-cli|gh-json|visual-explainer-marketplace|waza|Skill\\((claude-code-settings:)?(codex|nanobanana|youtube-transcribe|autonomous)-skill\\)"))] | length' ../settings.json)
[ "$gr" = 0 ] || { echo "FAIL settings.json: still references a removed hook, skill, or marketplace ($gr hits)"; fail=$((fail + 1)); }

# --- status-line/context-bar.sh -------------------------------------------------------------------
sl=../status-line/context-bar.sh slh=$fixtures/sl
mkdir -p "$slh/home" "$slh/tmp" "$slh/bin" "$slh/crlf" "$slh/repo" "$slh/noprogs"
printf '#!/bin/sh\n: > "%s/ran"\n' "$slh" > "$slh/bin/pwn"; chmod +x "$slh/bin/pwn"
printf '%s\n' '{"message":{"usage":{"input_tokens":40000}}}' > "$slh/tr.jsonl"
real_jq=$(type -P jq)
cat > "$slh/crlf/jq" <<EOF
#!/bin/bash
for a in "\$@"; do [ "\$a" = -b ] && exec "$real_jq" "\$@"; done
set -o pipefail; "$real_jq" "\$@" | awk '{ printf "%s\r\n", \$0 }'
EOF
chmod +x "$slh/crlf/jq"

bar_check() { # bar_check <label> <glob> <input json> [<NAME=value>...]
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

bar_check 'wrong types' 'Opus 5.5*/200k' '{"model":{"display_name":"Opus 5.5"},"cwd":["/","pwn"],"session_id":["s","pwn"],"transcript_path":["/x","pwn"],"context_window":{"context_window_size":["1","pwn"]},"effort":{"level":["high","pwn"]},"rate_limits":["a","pwn"],"prompt_cache":{"warm":["true","pwn"],"ttl":["1h","pwn"],"expires_at":"a[$(pwn)]","hit_ratio":["1","pwn"],"misses":["1","pwn"],"recache_tokens_if_cold":"a[$(pwn)]","last_miss_cause":{"causes":[["a","pwn"],{"x":"pwn"}]}}}'
bar_check 'array model name' '\?' '{"model":{"display_name":["A","pwn"]},"cwd":{"a":"pwn"},"session_id":{"a":"pwn"}}'
bar_check 'thinking is a boolean' 'Opus 5.5*/100k' '{"model":{"display_name":"Opus 5.5"},"thinking":true,"context_window":{"context_window_size":100000}}'
bar_check 'effort is a string' 'Opus 5.5*/100k' '{"model":{"display_name":"Opus 5.5"},"effort":"high","context_window":{"context_window_size":100000}}'
bar_check 'prompt_cache is a string' 'Opus 5.5*/100k' '{"model":{"display_name":"Opus 5.5"},"prompt_cache":"x","context_window":{"context_window_size":100000}}'
bar_check 'window size is zero' 'Opus 5.5*/200k' '{"model":{"display_name":"Opus 5.5"},"context_window":{"context_window_size":0}}'
bar_check '1M context and cold recache' '20k/1.0M*re-caches 88k tokens' '{"model":{"display_name":"Opus 5.5 (1M context)"},"context_window":{"context_window_size":1000000},"prompt_cache":{"warm":false,"recache_tokens_if_cold":88000}}'
checks=$((checks + 1)); gi=$(printf 'not json' | env HOME="$slh/home" TMPDIR="$slh/tmp" "$BASH" "$sl" 2>/dev/null)
case $gi in *'/200k'*) ;; *) echo "FAIL context-bar.sh: unreadable input: expected /200k in: $gi"; fail=$((fail + 1)) ;; esac
bar_check 'native jq, CRLF' '40k/200k (20%)' '{"model":{"display_name":"Opus"},"session_id":"crlf1","transcript_path":"'"$slh/tr.jsonl"'","context_window":{"context_window_size":200000}}' OSTYPE=msys PATH="$slh/crlf:$slh/bin:$PATH"
checks=$((checks + 1)); [ "$(cat "$slh/tmp/claude-ctx/crlf1" 2>/dev/null)" = 20 ] || { echo "FAIL context-bar.sh: native jq, CRLF: the handoff file does not hold 20"; fail=$((fail + 1)); }

# Git diff/untracked + pure-bash zero-spawn check: context-bar.sh must not spawn awk, cut, basename, wc, tr, cat, or date.
tgit() { HOME=$slh git -C "$slh/repo" -c user.name=t -c user.email=t@localhost -c commit.gpgsign=false -c core.hooksPath=/dev/null -c core.autocrlf=false "$@"; }
tgit init -q && tgit symbolic-ref HEAD refs/heads/bar-branch && echo one > "$slh/repo/tracked" && tgit add tracked && tgit commit -qm one
echo two >> "$slh/repo/tracked"
: > "$slh/repo/untracked"
echo '{"message":{"usage":{"input_tokens":12,"cache_read_input_tokens":90000,"cache_creation_input_tokens":3000}}}' > "$slh/tr93.jsonl"
for p in awk cut basename wc tr cat date; do
  printf '#!/bin/sh\necho %s >> "%s/spawns"\nexit 99\n' "$p" "$slh" > "$slh/noprogs/$p"
  chmod +x "$slh/noprogs/$p"
done
bar_json=$(printf '%s\n%s' "$slh/repo" "$slh/tr93.jsonl" | jq -Rsc 'split("\n") as [$cwd, $tr] | {model:{display_name:"Opus"},cwd:$cwd,transcript_path:$tr,context_window:{context_window_size:1000000}}')
bar_check 'git stats without awk/cut/basename/wc/tr' 'bar-branch*+1*-0*?1*93k/1.0M' "$bar_json" PATH="$slh/noprogs:$slh/bin:$PATH"
checks=$((checks + 1)); [ ! -s "$slh/spawns" ] || { echo "FAIL context-bar.sh: spawned forbidden programs: $(tr '\n' ' ' < "$slh/spawns")"; fail=$((fail + 1)); }

# Rate-limits self-check (runs under the same bash).
checks=$((checks + 1))
if ! "$BASH" ../status-line/test-rate-limits.sh >/dev/null; then
  echo "FAIL status-line/test-rate-limits.sh"
  fail=$((fail + 1))
fi

echo "$((checks - fail)) passed, $fail failed"
exit $((fail > 0))
