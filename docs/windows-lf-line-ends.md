# Give the hooks LF line ends on a Windows PC

Runbook for an agent on a Windows PC whose repository checkout or `~/.claude` hooks have CR LF line ends (for example after a checkout with `core.autocrlf=true`). Since `.gitattributes` (`*.sh text eol=lf`), Git writes LF for `.sh` files, but an existing checkout keeps its old files until Git writes them again. Git Bash drops the CRs, so the hooks work either way; WSL or MSYS2 bash fails on them, and each copy carries them on.

## Rules

- Run every command in Git Bash. `echo $OSTYPE` must print `msys`.
- Change only line ends. Do not commit or push.
- If a hook blocks a command, or a step fails, stop and report the step and the error. Do not work around it.
- Count CRs only with `tr -cd '\r' < "$f" | wc -c`. Reason: Git Bash `grep` 3.0 matches `$'\r'` on every line of an LF file, and `grep -P '\r'` misses real CRs.

## Steps

1. **Repository.** In `~/Projects/claude-code-settings` (if it is missing, stop and ask the user where it is): `git pull`. Done when `.gitattributes` contains `*.sh text eol=lf`.
2. **Refresh the checkout.** If `git status --short` shows tracked changes (lines that do not start with `??`), stop and report them: the next command overwrites them. Otherwise run `git ls-files -z '*.sh' | xargs -0 rm -f && git checkout-index -f -u -a`. Done when `git status --short` again shows no tracked changes.
3. **Back up the live copy.** `mkdir -p /tmp/claude-hooks-backup && cp -rp ~/.claude/hooks ~/.claude/status-line /tmp/claude-hooks-backup/`.
4. **Convert the live copy.** `for f in ~/.claude/hooks/*.sh ~/.claude/status-line/*.sh; do tr -d '\r' < "$f" > "$f.lf" && cat "$f.lf" > "$f"; done`, then delete the `*.sh.lf` files. Reason: `cat >` writes into the same file, so its mode stays; the Bash guard can block `sed -i`.

## Verify

- **No CRs.** `for f in <files>; do [ "$(tr -cd '\r' < "$f" | wc -c)" -gt 0 ] && echo "$f"; done` for the repository `.sh` files (`git ls-files '*.sh'`) and for `~/.claude/hooks/*.sh ~/.claude/status-line/*.sh`. Expect no output.
- **Syntax.** `bash -n` passes on every live `.sh` file.
- **Same as the repository.** `diff -rq ~/.claude/hooks ~/Projects/claude-code-settings/hooks`, and the same for `status-line`. Expect no `differ` line for a `.sh` file; `Only in` lines are OK.
- **The guard answers.** `printf '%s' '{"tool_name":"Bash","tool_input":{"command":"git push --force origin main"}}' | bash ~/.claude/hooks/bash-guards.sh` prints output that contains `deny`.

If a check fails, restore the live copy: `cp -rp /tmp/claude-hooks-backup/. ~/.claude/`.

## Report to the user

Give, in this order: `git rev-parse --short HEAD` of step 1; the output of step 2; the result of each check; the backup path; and each step that failed, with its error.
