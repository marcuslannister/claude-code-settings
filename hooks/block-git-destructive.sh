#!/bin/bash
set -euo pipefail
# Blocks Git operations that need an explicit user request (AGENTS.MD: push and
# destructive operations). Each command in the string is judged on its own, so
# an exempt command cannot excuse a destructive one beside it.
source "$(dirname "$0")/lib.sh"
input=$(cat)
read_command "$input"
raw=$(jq -r '.tool_input.command // empty' <<<"$input")

deny() {
  guard_deny "Blocked: $1
This needs an explicit user request in the current task. Leave the work in the tree and report that it is ready."
}

for seg in "${SEGMENTS[@]}"; do
  # `git` plus any global flags, including the ones that take a value token.
  [[ $seg =~ ^git([[:space:]]+(-[cC][[:space:]]+[^[:space:]]+|-[^[:space:]]+))*[[:space:]]+(.*)$ ]] || continue
  args=${BASH_REMATCH[3]}
  arg() { grep -qE -- "$1" <<<"$args"; }
  argi() { grep -qiE -- "$1" <<<"$args"; }  # git config keys are case-insensitive

  # A plain `git push` is deliberately not blocked here. A hook cannot tell an
  # authorised ship from an unprompted one, and blocking it made `ship`
  # impossible. The rule in CLAUDE.md governs plain pushes. A force push
  # rewrites published history regardless of ship authorisation, so it stays
  # blocked, same as `rebase`/`filter-branch` below. Checked token-by-token
  # (not substring) so `--force-if-includes` (a no-op without
  # `--force-with-lease`) and branches like `push origin feature-f` don't
  # false-positive, and bundled short flags (`-fu`) and forced refspecs
  # (`+branch`) don't false-negative.
  if arg '^push\b'; then
    force=
    for tok in ${args#push}; do
      case $tok in
        --force | --force-with-lease | --force-with-lease=*) force=1 ;;
        --*) ;;                              # other long options never force alone
        -*) [[ $tok == *f* ]] && force=1 ;;  # short cluster, e.g. -f, -fu, -uf
        +*) force=1 ;;                       # forced refspec, e.g. +main
      esac
    done
    [[ $force ]] && deny "\`git push\` with a force flag or a forced refspec (\`+ref\`) rewrites published history."
  fi
  arg '^reset\b.*--hard'        && deny "\`git reset --hard\`."
  arg '^restore\b'              && deny "\`git restore\`."
  arg '^filter-(branch|repo)\b' && deny "\`git filter-branch\`/\`filter-repo\` rewrites published history."
  arg '^commit\b.*--amend'      && deny "\`git commit --amend\`. No amend unless asked."
  # The privacy guard runs from the global core.hooksPath (agent-scripts
  # ADR-0011). Skipping or repointing hooks bypasses it. A token after -m/-F
  # is the message or file, so `-m -n` stays allowed.
  if arg '^commit\b'; then
    skip=
    for tok in ${args#commit}; do
      if [[ $skip ]]; then skip=; continue; fi
      case $tok in
        --no-verify) deny "\`git commit --no-verify\` bypasses the privacy guard. Fix the flagged line or ask the user." ;;
        -m | -F | -c | -C) skip=1 ;;
        --*) ;;
        -*) [[ ${tok%%[mFcC]*} == *n* ]] && deny "\`git commit -n\` bypasses the privacy guard. Fix the flagged line or ask the user." ;;
      esac
    done
  fi
  grep -qiE -- '^git[[:space:]].*-c[[:space:]]*core\.hookspath' <<<"$seg" \
    && deny "\`git -c core.hooksPath\` replaces the global hooks and bypasses the privacy guard."
  # A read is `config`, only scope/display flags, the key, and nothing after it.
  # A value, `--unset`, `--add`, or `set`/`unset` all leave a token that fails it.
  # Quote removal erases an empty or spaced value (`core.hooksPath ""`), so it
  # would pass as a bare read: a quote after the key, before the next command, keeps the deny.
  argi '^config\b.*core\.hookspath' && ! arg '^config\b.*(--get|--list|[[:space:]]get[[:space:]])' \
    && { grep -oiE "core\.hookspath[^;&|)]*" <<<"$raw" | grep -q "[\"']" || ! argi '^config([[:space:]]+--(global|local|system|worktree|show-origin|show-scope|includes))*[[:space:]]+core\.hookspath[[:space:]]*$'; } \
    && deny "Changing \`core.hooksPath\` bypasses the privacy guard."
  # One exemption: removing a harness worktree (Agent isolation creates them
  # under .claude/worktrees/) is cleanup. Without --force, Git refuses to
  # remove a worktree that has changes, so no work is lost.
  if arg '^worktree\b'; then
    { arg '^worktree[[:space:]]+remove[[:space:]]+([^-[:space:]][^[:space:]]*/)?\.claude/worktrees/[^/[:space:]]+/?[[:space:]]*$' \
      && ! arg '\.\.'; } \
      || deny "\`git worktree\`. No CLI worktree unless asked; only \`git worktree remove .claude/worktrees/<name>\` without --force is exempt."
  fi
  # `git checkout -- <path>` and `git checkout -f` discard working-tree changes,
  # exactly as `git restore` does. A plain branch checkout stays allowed.
  arg '^checkout\b.*( -- |-f\b|--force\b)' \
    && deny "\`git checkout\` with \`--\` or \`--force\` discards working-tree changes."
  # These two exemptions are read inside this segment only. `git rebase
  # --continue` finishes a rebase the user authorised; `git clean -n` previews.
  arg '^rebase\b' && ! arg '^rebase\b.*--(continue|abort|skip|quit|edit-todo)' \
    && deny "\`git rebase\` can rewrite published history."
  arg '^clean\b' && ! arg '^clean\b.*(-n\b|--dry-run)' \
    && deny "\`git clean\`."
done

guard_allow
