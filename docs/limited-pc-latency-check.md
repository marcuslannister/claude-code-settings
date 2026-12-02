# Check hook latency on a PC whose ~/.claude is not linked to this repository

Runbook for an agent on a Windows PC. Goal: measure the hooks that this PC runs now ("before") against `origin/main` ("after"), with `hooks/measure-latency.sh`, and report the result to the user. The method and the earlier numbers are in [windows-hook-latency.md](windows-hook-latency.md).

On this PC, `~/.claude` is not a symlink to this repository. The hooks that run are the files that `~/.claude/settings.json` names. They can differ from every commit of the repository. So "before" is a copy of those live files, not a commit.

## Rules

- Change nothing in `~/.claude`, and do not commit or push. Reason: the user compares the live state; an edit changes what you measure.
- Run every command in Git Bash. `echo $OSTYPE` must print `msys`. Reason: the hooks run in Git Bash; WSL (`linux-gnu`) or PowerShell measures something else. In Claude Code on Windows, the Bash tool is Git Bash.
- Put all scratch in `/tmp/hooks-check/`. Remove only that folder and the worktree of step 3 at the end.
- If a step fails and this file does not say what to do, stop and report the step and the error.

## Steps

1. **Facts.** Record `echo $OSTYPE $BASH_VERSION`, `jq --version`, `git --version`, and `echo "$SCOOP"`. Done when you have all four.
2. **Live hooks.** Read the hook and status-line commands in `~/.claude/settings.json`: `jq -r '.. | .command? // empty' ~/.claude/settings.json | sort -u`. Find the folder of each script that they run (normally `~/.claude/hooks/` and `~/.claude/status-line/`). Copy those two folders with `cp -rp` to `/tmp/hooks-check/live/hooks/` and `/tmp/hooks-check/live/status-line/`. Done when `/tmp/hooks-check/live/hooks/bash-guards.sh` or the six old guard scripts exist there. If a command runs a script outside those two folders, record it in the report.
3. **After.** In the repository checkout (`~/Projects/claude-code-settings`; if it is missing, stop and ask the user where it is): `git fetch origin`, then `git -c core.autocrlf=false worktree add /tmp/hooks-check/after origin/main`. Done when `/tmp/hooks-check/after/hooks/measure-latency.sh` exists.
4. **Compare the files.** Run `diff -rq /tmp/hooks-check/live/hooks /tmp/hooks-check/after/hooks` and the same for `status-line`. Also list the live files that have CR LF line ends: `grep -rlI $'\r' /tmp/hooks-check/live`. Reason: a hook with CR LF fails in Git Bash, and the user must know which state "before" is. If `git cat-file -e 6f04b8d` succeeds in the checkout, also run `git diff --stat 6f04b8d origin/main -- hooks status-line` there, to show what changed since the user's own commit.
5. **Measure.** `bash /tmp/hooks-check/after/hooks/measure-latency.sh /tmp/hooks-check/live /tmp/hooks-check/after`. It takes some minutes on a slow PC; do not stop it. A row that says `not valid` or `not measured` is a result, not an error: keep it. Done when the last output line names the report file (`hook-latency.XXXXXX` in `$TMPDIR`).
6. **Clean up.** `git worktree remove /tmp/hooks-check/after`, then remove `/tmp/hooks-check/`. Keep the report file.

## Report to the user

Give, in this order: the report file path and its table; the facts of step 1; the output of step 4 (which files differ, which have CR LF, the `6f04b8d` diff stat if it ran); any command of step 2 outside the two folders; and each step that failed, with its error.
