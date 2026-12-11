#!/bin/bash
# shellcheck disable=SC2154  # model, cwd, effort, max_context, now_s, and the like come from the one jq eval below

# Color theme: gray, orange, blue, teal, green, lavender, rose, gold, slate, cyan,
# modus (light background, 24-bit color - see the modus block below)
COLOR="modus"

# Segment icons - swap these for text labels (e.g. E_MODEL="Model:") if your
# terminal font renders emoji poorly
E_MODEL="🤖"
E_THINKING="💭"
E_PATH="📁"
E_BRANCH="🌿"
E_CONTEXT="🪟"
E_CACHE="💾"

# Color codes
# Defaults are 256-color and assume a dark terminal background. A theme may
# override any of them; anything left unset falls back to the accent color.
C_RESET='\033[0m'
C_VALUE='\033[38;5;245m'   # gray for values and separators
C_BAR_EMPTY='\033[38;5;238m'
C_ADDED='\033[38;5;71m'     # green for added lines
C_DELETED='\033[38;5;173m'  # orange for deleted lines
C_UNTRACKED='\033[38;5;179m' # gold for the untracked file count
C_SEP=""      # separators between segments
C_BRANCH=""   # git branch segment
C_BAR_FILL="" # filled part of the context bar
C_BAR_WARN="" # bar fill past BAR_WARN_PCT, and the cache bar under 20% left (empty = no threshold colors)
C_BAR_ERR=""  # bar fill past BAR_ERR_PCT
BAR_WARN_PCT=80
BAR_ERR_PCT=90

case "$COLOR" in
    orange)   C_ACCENT='\033[38;5;173m' ;;
    blue)     C_ACCENT='\033[38;5;74m' ;;
    teal)     C_ACCENT='\033[38;5;66m' ;;
    green)    C_ACCENT='\033[38;5;71m' ;;
    lavender) C_ACCENT='\033[38;5;139m' ;;
    rose)     C_ACCENT='\033[38;5;132m' ;;
    gold)     C_ACCENT='\033[38;5;136m' ;;
    slate)    C_ACCENT='\033[38;5;60m' ;;
    cyan)     C_ACCENT='\033[38;5;37m' ;;
    modus)
        # modus-operandi-tinted (Emacs), for a light terminal on bg-main #fbf7f0.
        # Each slot maps to one of the theme's semantic colors:
        #   labels     keyword          blue              #0031a9
        #   values     fg-dim                             #595959
        #   separator  border                             #9f9690
        #   branch     name             magenta           #721045
        #   added      fg-added-intense                   #006700
        #   deleted    fg-removed-intense                 #aa2222
        #   untracked  fg-changed                         #553d00
        #   bar fill   accent-3/yellow/red-intense  orange, yellow 80%+, red 90%+
        #   bar track  fg-dim                             #595959
        C_ACCENT='\033[38;2;0;49;169m'
        C_VALUE='\033[38;2;89;89;89m'
        C_SEP='\033[38;2;159;150;144m'
        C_BRANCH='\033[38;2;114;16;69m'
        C_ADDED='\033[38;2;0;103;0m'
        C_DELETED='\033[38;2;170;34;34m'
        C_UNTRACKED='\033[38;2;85;61;0m'
        C_BAR_FILL='\033[38;2;137;64;0m'
        C_BAR_WARN='\033[38;2;196;160;0m'  # yellow #c4a000
        C_BAR_ERR='\033[38;2;208;0;0m'
        C_BAR_EMPTY='\033[38;2;89;89;89m'
        ;;
    *)        C_ACCENT="$C_VALUE" ;;  # gray: all same color
esac

# Unset slots follow the accent color, keeping the simpler themes single-accent
C_SEP="${C_SEP:-$C_VALUE}"
C_BRANCH="${C_BRANCH:-$C_ACCENT}"
C_BAR_FILL="${C_BAR_FILL:-$C_ACCENT}"

d=${BASH_SOURCE[0]%/*}; [[ $d == "${BASH_SOURCE[0]}" ]] && d=. # a bare script name has no slash to cut
source "$d/../hooks/lib.sh" # jq -b (no CR from a native jq.exe) and the direct Scoop jq on Windows
IFS= read -r -d '' input || : # no cat process; read returns 1 at the end of the input

# Read every field of the input with one jq call, as shell assignments. Each jq or date call is a
# process start, which costs tens of ms on Windows, and this script runs at every refresh. jq `now`
# gives the time for the cache countdown, so it needs no `date`. The transcript below is its own
# call, because it reads a file.
# The input is not trusted to have the right types, and the result goes to eval:
#   str, int  a value of another type becomes "" (or the default), so each assignment is one shell word
#             and each number that reaches shell arithmetic is a plain integer
#   g(f)      a malformed optional field gives null here and does not stop jq, so the other fields stay
#   model   drop the "(1M context)" suffix - the context bar already shows the window size
#   effort  .effort.level (low/medium/high) is only present on models that support it - fall back
#           to on/off from .thinking.enabled (`// empty` would swallow `false`, so test the boolean)
#   rl      the two rate limit windows, empty unless both are complete (used below)
#   cache_* prompt_cache is absent until the first API response; missing fields (older versions) are skipped
max_context=200000 # also when jq fails: the arithmetic below needs a positive window
fields=$(jq -r '
    def str: if type == "string" then . else "" end;
    def int: if type == "number" and . >= 0 then floor | tostring else "" end;
    def g(f): try f catch null;
    (g(.model.display_name // .model.id // "?") | if type == "string" then . else "?" end | sub(" *\\(1M context\\)$"; "")) as $model
    | (g(.effort.level // "") | str) as $level
    | (g(.thinking.enabled) | if . == true then "on" elif . == false then "off" else "" end) as $think
    | (g(.context_window.context_window_size) | if type == "number" and . >= 1 then floor | tostring else "200000" end) as $window
    | @sh "model=\($model) cwd=\(g(.cwd) | str) effort=\(if $level != "" then $level else $think end)",
      @sh "transcript_path=\(g(.transcript_path) | str) max_context=\($window)",
      @sh "session_id=\(g(.session_id) | str) now_s=\(now | floor)",
      @sh "rl=\((try (.rate_limits
          | select(.five_hour.used_percentage != null and .five_hour.resets_at != null
              and .seven_day.used_percentage != null and .seven_day.resets_at != null)
          | {five_hour: {used_percentage: .five_hour.used_percentage, resets_at: .five_hour.resets_at},
             seven_day: {used_percentage: .seven_day.used_percentage, resets_at: .seven_day.resets_at}}
          | tojson) catch "") // "")",
      (g(.prompt_cache) | select(type == "object") |
          @sh "cache_warm=\(.warm | tostring) cache_ttl=\(.ttl | str) cache_exp=\(.expires_at | int)",
          @sh "cache_hit=\(.hit_ratio | if type == "number" then . * 100 | round | tostring else "" end)",
          @sh "cache_misses=\(.misses | int) cache_recache=\(.recache_tokens_if_cold | int)",
          @sh "cache_cause=\(g(.last_miss_cause.causes // [] | if type == "array" then map(tostring) | join(", ") else "" end) | str)")
' <<<"$input")
eval "$fields"
p=${cwd//\\//}
while [[ $p != / && $p == */ ]]; do p=${p%?}; done
if [[ -z $p ]]; then dir=""; else dir=${p##*/}; dir=${dir:-/}; fi

# Get git branch, uncommitted line changes (+added,-deleted), and untracked count
branch=""
diff_stat=""
if [[ -n "$cwd" && -d "$cwd" ]]; then
    branch=$(git -C "$cwd" branch --show-current 2>/dev/null)
    if [[ -n "$branch" ]]; then
        # Sum line changes across tracked files in pure bash (binary files have `-` and count as 0)
        added=0 deleted=0
        numstat=$(git -C "$cwd" --no-optional-locks diff --numstat HEAD 2>/dev/null)
        if [[ -n "$numstat" ]]; then
            while IFS=$'\t' read -r a d _; do
                [[ $a =~ ^[0-9]+$ ]] && added=$((added + a))
                [[ $d =~ ^[0-9]+$ ]] && deleted=$((deleted + d))
            done <<<"$numstat"
        fi

        # `git diff` never reports untracked paths, so count them separately -
        # otherwise a tree whose only work is new files looks clean
        untracked=0
        others=$(git -C "$cwd" --no-optional-locks ls-files --others --exclude-standard 2>/dev/null)
        if [[ -n "$others" ]]; then
            while IFS= read -r _; do
                untracked=$((untracked + 1))
            done <<<"$others"
        fi

        parts=""
        if (( added > 0 || deleted > 0 )); then
            parts="${C_ADDED}+${added}${C_SEP},${C_DELETED}-${deleted}"
        fi
        if (( untracked > 0 )); then
            [[ -n "$parts" ]] && { parts+="${C_SEP},"; }
            parts+="${C_UNTRACKED}?${untracked}"
        fi
        if [[ -n "$parts" ]]; then
            diff_stat="${C_SEP}(${parts}${C_SEP})"
        fi
    fi
fi

# Sets REPLY to a token count formatted as 0 / 50k / 1.0M (zero awk or subshell forks)
format_tokens() {
    local n=$1 m
    if (( n >= 999950 )); then
        m=$(( (n + 50000) / 100000 ))
        REPLY="$((m / 10)).$((m % 10))M"
    elif (( n >= 1000 )); then
        REPLY="$(( (n + 500) / 1000 ))k"
    else
        REPLY=$n
    fi
}

# Sets REPLY to a bar of BAR_WIDTH segments for a percentage
BAR_WIDTH=10
build_bar() {
    local pct=$1 filled i bar="" fill="$C_BAR_FILL"
    [[ -n "$C_BAR_WARN" && $pct -ge $BAR_WARN_PCT ]] && fill="$C_BAR_WARN"
    [[ -n "$C_BAR_ERR" && $pct -ge $BAR_ERR_PCT ]] && fill="$C_BAR_ERR"
    [[ -n "${2:-}" ]] && fill="$2"  # optional fill color from the caller
    filled=$(((pct * BAR_WIDTH + 50) / 100))
    for ((i=0; i<BAR_WIDTH; i++)); do
        if [[ $i -lt $filled ]]; then
            bar+="${fill}█"
        else
            bar+="${C_BAR_EMPTY}░"
        fi
    done
    REPLY=$bar
}

# Get context window size from JSON (accurate), but calculate tokens from transcript
# (more accurate than total_input_tokens which excludes system prompt/tools/memory)
# See: github.com/anthropics/claude-code/issues/13652
format_tokens "$max_context"; max_display=$REPLY

# Calculate context bar from transcript
if [[ -n "$transcript_path" && -f "$transcript_path" ]]; then
    context_length=$(jq -s '
        map(select(.message.usage and .isSidechain != true and .isApiErrorMessage != true)) |
        last |
        if . then
            (.message.usage.input_tokens // 0) +
            (.message.usage.cache_read_input_tokens // 0) +
            (.message.usage.cache_creation_input_tokens // 0)
        else 0 end
    ' < "$transcript_path")

    # 20k baseline: includes system prompt (~3k), tools (~15k), memory (~300),
    # plus ~2k for git status, env block, XML framing, and other dynamic context
    baseline=20000

    if [[ "$context_length" -gt 0 ]]; then
        used=$context_length
        pct_prefix=""
    else
        # At conversation start, ~20k baseline is already loaded
        used=$baseline
        pct_prefix="~"
    fi
else
    # Transcript not available yet - show baseline estimate
    used=20000
    pct_prefix="~"
fi

pct=$(((used * 200 + max_context) / (2 * max_context)))  # round to nearest percent
[[ $pct -gt 100 ]] && pct=100
# hooks/context-handoff.sh reads this; hook input has no window size
if [[ -n "$session_id" && -z "$pct_prefix" ]]; then
    mkdir -p "${TMPDIR:-/tmp}/claude-ctx" && echo "$pct" > "${TMPDIR:-/tmp}/claude-ctx/$session_id"
fi

# Rate limits (5-hour and 7-day Utilization) for the Metrix dashboard: write them
# to a file. Needs both windows, so a partial input never replaces good data.
# A session checks only when its own figures differ from what it wrote last
# (marker file), or when the file is missing, and then publishes only figures newer
# than the file's (a later resets_at, else a higher percentage). So neither an idle
# session nor one that renders late with older figures overwrites newer figures.
# shortcut: after an account switch whose 5-hour window resets earlier than the file's,
# nothing is published until that window passes (delete rate-limits.json to publish
# at once); upgrade when two accounts are used on this Mac.
# Errors here must never reach the status line: the group drops stderr, even from a failed redirect
{
if [[ -n "$rl" && -n "$session_id" ]]; then
    rl_mark="${TMPDIR:-/tmp}/claude-ctx/$session_id.rl"
    rl_dir="$HOME/.cache/claude-code"
    rl_prev=""
    [[ -f "$rl_mark" ]] && rl_prev=$(<"$rl_mark")
    if [[ "$rl" != "$rl_prev" || ! -f "$rl_dir/rate-limits.json" ]]; then
        rl_tmp=""  # set only by this run, so cleanup never removes an inherited path
        # Newer is decided in jq (jq.exe writes CRLF); a missing, empty or corrupt file
        # (jq exits non-zero) counts as no old figures.
        rl_k='[.five_hour.resets_at, .five_hour.used_percentage, .seven_day.resets_at, .seven_day.used_percentage]'
        rl_old=$(jq -c "$rl_k" "$rl_dir/rate-limits.json") || rl_old=null
        # The marker comes first, also when the figures are not newer: if it cannot be written,
        # nothing is published, so an idle session cannot check again every 10 s.
        # A failed publish clears the marker to retry.
        if ! { mkdir -p "$rl_dir" "${rl_mark%/*}" &&
            echo "$rl" > "$rl_mark" &&
            { ! echo "$rl" | jq -e --argjson old "${rl_old:-null}" "$rl_k > \$old" > /dev/null ||
            { rl_tmp=$(mktemp "$rl_dir/rate-limits.XXXXXX") &&
            jq -nc --argjson rl "$rl" '$rl + {updated_at: (now | floor)}' > "$rl_tmp" &&
            command mv -f "$rl_tmp" "$rl_dir/rate-limits.json"; }; }; }; then
            [[ -n "$rl_tmp" ]] && command rm -f "$rl_tmp"
            command rm -f "$rl_mark"
        fi
    fi
fi
} 2>/dev/null
format_tokens "$used"; used_display=$REPLY
build_bar "$pct"; ctx="${C_SEP}[${REPLY}${C_SEP}]${C_VALUE} ${used_display}/${max_display} (${pct_prefix}${pct}%)"

# Prompt cache: time left before the cached prefix goes cold. prompt_cache is
# absent until the first API response; missing fields (older versions) are skipped
cache=""
if [[ -n "$cache_warm" ]]; then
    cache_left=$(( ${cache_exp:-0} - now_s ))
    if [[ "$cache_warm" == true && -n "$cache_exp" && $cache_left -gt 0 ]]; then
        # shellcheck disable=SC2154  # cache_* are set by the eval above
        case "$cache_ttl" in 5m) cache_total=300 ;; 1h) cache_total=3600 ;; *) cache_total=0 ;; esac
        if [[ $cache_left -ge 60 ]]; then cache_left_display="$((cache_left / 60))m"; else cache_left_display="${cache_left}s"; fi
        if [[ $cache_total -gt 0 ]]; then
            cache_pct=$(( (cache_left * 100 + cache_total / 2) / cache_total ))
            [[ $cache_pct -gt 100 ]] && cache_pct=100
            cache_fill="$C_BAR_FILL"
            [[ $((cache_left * 5)) -lt $cache_total ]] && cache_fill="${C_BAR_WARN:-$C_BAR_FILL}"  # under 20% left
            build_bar "$cache_pct" "$cache_fill"
            cache="${C_SEP}[${REPLY}${C_SEP}]${C_VALUE} ${cache_left_display}/${cache_ttl} (${cache_pct}%)"
        else
            cache="${C_VALUE}${cache_left_display} left"
        fi
        [[ -n "$cache_hit" ]] && cache+=" · hit ${cache_hit}%"
        [[ -n "$cache_misses" ]] && cache+=" · misses ${cache_misses}"
    else
        build_bar 0
        cache="${C_SEP}[${REPLY}${C_SEP}]${C_BAR_ERR:-$C_VALUE} cold${C_VALUE}"
        if [[ -n "$cache_recache" ]]; then
            format_tokens "$cache_recache"
            cache+=" · next message re-caches ${REPLY} tokens"
        fi
        [[ -n "$cache_cause" ]] && cache+=" · miss: ${cache_cause}"
    fi
fi

# Build output: model | thinking | path | branch(+added,-deleted),
# then context | cache on line 2
sep="${C_SEP} | "
output="${E_MODEL}${C_VALUE} ${model}"
[[ -n "$effort" ]] && output+="${sep}${E_THINKING}${C_VALUE} ${effort}"
[[ -n "$dir" ]] && output+="${sep}${E_PATH}${C_VALUE} ${dir}"
[[ -n "$branch" ]] && output+="${sep}${E_BRANCH}${C_BRANCH} ${branch}${diff_stat}"
output+="${C_RESET}\n${E_CONTEXT}${C_VALUE} ${ctx}"
[[ -n "$cache" ]] && output+="${sep}${E_CACHE} ${cache}"
output+="${C_RESET}"

printf '%b\n' "$output"
