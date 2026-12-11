# Give the hooks LF line ends on a Windows PC

Runbook for an agent on a Windows PC whose repository checkout or `~/.claude` hooks have CR LF line ends (for example after a checkout with `core.autocrlf=true`). Since `.gitattributes` (`*.sh text eol=lf`), Git writes LF for `.sh` files, but an existing checkout keeps its old files until they are written again. Git Bash drops the CRs, so the hooks work either way; WSL or MSYS2 bash fails on them, and each copy carries them on.

## Rules

- Run every command in Git Bash. `echo $OSTYPE` must print `msys`.
- Run only the two commands below. If a hook blocks one, or the script prints `STOP` or `FAIL`, stop and report its output. Do not work around it.
- Do not commit or push.

## Steps

1. In `~/Projects/claude-code-settings` (if it is missing, stop and ask the user where it is): `git pull`.
2. `bash ~/Projects/claude-code-settings/docs/windows-lf-line-ends.sh`

The script changes only line ends:

- It stops before any change if the checkout has tracked changes or no `*.sh text eol=lf` line.
- It converts the checkout's `.sh` files with `tr`, not with a forced `git checkout-index`, and runs `git add` on them so that Git records their new size. The blobs stay the same, so nothing is staged.
- It backs up `~/.claude/hooks` and `~/.claude/status-line` to `/tmp/claude-hooks-backup`, then converts their `.sh` files.
- It checks four things: no CR is left, the checkout is clean, `bash -n` passes on each live file, and `block-skill-copy-edit.sh` answers `allow` on a plain path. On a failure, it prints the restore command.

The `INFO` line lists live `.sh` files whose content differs from the checkout. That is not a failure: the live copy is older or newer than the checkout. Updating it is the user's decision.

Tested on nuc8 (Git Bash 5.2.37, Git 2.53): an `autocrlf=true` checkout of `127a3cb` with a live copy of its hooks, then a pull. 21 repository and 19 live `.sh` files with CR became 0, all four checks passed, and a second run with a tracked change stopped.

## Report to the user

Give the full output of the script, and each command that failed or was blocked, with its error.
