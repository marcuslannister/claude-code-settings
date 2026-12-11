# Hook portability
- Hooks run on macOS (BSD tools, bash 3.2), Linux (GNU tools), and Windows Git Bash. Run `bash hooks/test-hooks.sh` before you commit; CI runs it on all three. Reason: a hook that passes on one system can fail open on another. For a Windows check, push a branch or open a PR so the `windows-latest` job runs; use a real Windows machine only for timing or a live Claude Code session, on a checkout at the same commit.
- Check a tool with `command -v` before you use it, for example `sd`, `eza`, `fd`, `rg`, and `trash`. Reason: some machines lack them, and the agent then gets `command not found`.
- Call GNU first, then BSD: `stat -c %Y`, then `stat -f %m`. Reason: GNU `stat -f` prints file system data and exits 1.
- Source `lib.sh` in every hook and status-line script that calls `jq` (`test-hooks.sh` fails for one that does not), cut `BASH_SOURCE[0]` at the last slash with the bare-name fallback (`d=${BASH_SOURCE[0]%/*}; [[ $d == "${BASH_SOURCE[0]}" ]] && d=.`), and send path input on stdin, not as a `jq --arg` argument. Reason: a native `jq.exe` writes CRLF (`lib.sh` adds `-b`) and sits behind a Scoop shim (`lib.sh` puts the direct folder first), and MSYS rewrites an argument such as `/usr/bin/git`.
- Keep Bash command permissions in `settings.json` (`permissions.allow`, `permissions.deny`, `permissions.ask`) instead of adding a PreToolUse Bash command hook.

# Program cost
- A *program* is an external process; a subshell fork is not counted. Keep the number of programs that one hook event or status-line refresh starts as small as possible, mainly for Windows. Reason: on Windows Git Bash one program start costs about 20 to 30 ms (`docs/windows-hook-latency.md`).
- When a change adds or removes programs on a hook or status-line path, count them before and after, and put both counts in the commit message. Reason: a count shows the cost on macOS too, where the time is too small to see.
- Do text work with bash builtins: `[[ =~ ]]`, `${v#…}`, `${v%…}`, `${v//…}`, `printf -v`, `read`, `case`. Start `grep`, `sed`, `awk`, `cut`, `tr`, `date`, `basename`, or `cat` only for work that bash cannot do. Keep bash 3.2 syntax (no `${v,,}`).
- Read every field of the event with one `jq` call, and get the time from `jq` `now`, not `date`. Reason: each `jq` call is one program (two through a Scoop shim).
- Run the real binary, not a shim: `lib.sh` puts the Scoop `apps/<tool>/current` folder first for `jq`. Reason: a Scoop shim starts the real program as a second process.
- A fork is not a program, but on Windows it is slow too. In a loop, set a value with `printf -v` or a plain assignment, not with `$( )`. Reason: MSYS emulates `fork`, which costs much more than on macOS or Linux.
