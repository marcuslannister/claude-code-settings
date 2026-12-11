---
summary: 'Design: use the fastsh MCP server on Windows PCs (nuc8) only, with Windows-only hooks in managed settings and a guard that applies the Bash permission rules to fastsh commands.'
read_when:
  - installing or removing fastsh on a Windows PC
  - changing `hooks/fastsh-guard.mjs`, `windows/managed-settings.json`, or the Windows rules overlay
  - a Bash permission rule changes in `settings.json` (the guard must copy it)
---

# fastsh on Windows: design

Status: design only. Not built. The user decided on 2026-12-08: deletes use option B (below), and the build waits for the user.

## Problem

On nuc8, each program start costs much time, because Windows Defender scans it and MSYS2 `fork()` is slow. A Bash tool call costs about 0.25 to 0.31 s before the command does work. Most of that time is the hooks (`bash-guards.sh` is about 155 ms). See [windows-hook-latency.md](windows-hook-latency.md).

fastsh (https://github.com/QwinkleTee/fastsh, v1.1.0) is an MCP server. It runs simple commands (`rg`, `fd`, `cat`, `ls`, `sed`, `grep`, `jq`, `head`, `wc`, `rm`, `fetch`, and more) inside its own process, so no program starts.

## Goals

1. On Windows, Claude Code sends shell commands to fastsh, not to the Bash tool.
2. fastsh commands get the same safety checks that Bash commands get now.
3. The Mac does not change: no new hook runs there, no new rule loads there.
4. Nothing Windows-only goes into a file that the Mac also uses (`settings.json`, `agent-rules/`).

## Non-goals

- Codex on Windows. It gets no guard (see open item 3).
- Faster `git`, `node`, or builds. These still start as programs.
- A strong security boundary. The guard matches text (see Limits).

## Facts this design depends on

| Fact | Source |
|---|---|
| Hooks from all settings files merge. Managed-settings hooks cannot be removed from other files. | Claude Code docs, "All settings" (hooks scope) |
| `permissions.deny` and `ask` rules match only the built-in tools (`Bash(...)`, `Read(...)`, `WebFetch`). They do not see `mcp__fastsh__*` calls. (Note: `hooks/bash-guards.sh` was later removed in favor of static `permissions.deny` and `ask` rules in `settings.json`.) | Claude Code permission rule syntax; verified on nuc8 `settings.json` |
| The fastsh `rm` deletes permanently (`fs::remove_dir_all`). | fastsh `src/shell.rs:5465` |
| fastsh `hook claude-code` denies each Bash call, except `run_in_background`, commands with `# allow-shell`, and all calls when `FASTSH_DISABLE_HOOK` is set. | fastsh `src/install.rs` `evaluate_pre_tool_use_hook` |
| `--root` takes one folder. It limits file changes and the working folder. | fastsh `src/main.rs`, `src/shell.rs` `resolve_root_dir` |
| `trash` and `sd` are not installed on nuc8. | `Get-Command` on nuc8 |
| `install --with-rules` writes `~/.claude/rules/fastsh.md` and a hook into `~/.claude/settings.json`. | fastsh `src/install.rs` |

## Design

```
Claude Code on nuc8
  ├─ Bash tool ──► PreToolUse: fastsh hook claude-code ──► deny ("use fastsh")
  │                (+ bash-guards.sh, as now)              except background jobs
  └─ mcp__fastsh__run / run_batch / session
        ──► PreToolUse: fastsh-guard.mjs ──► deny | ask | allow
        ──► fastsh.exe (in-process built-ins, or a program)
```

### Part 1: fastsh as an MCP server only

- Run `fastsh-windows-x86_64.exe install --root <folder>`, without `--with-rules`.
- This changes only machine-local files: `%USERPROFILE%\.claude.json` (adds `mcpServers.fastsh`), `%USERPROFILE%\.codex\config.toml` (not tracked in `codex-settings`), the exe in `%LOCALAPPDATA%\fastsh\`, and a Start Menu shortcut.
- Do not use `--with-rules`. It writes into `settings.json`, which this repository tracks, so the hook would reach the Mac.

### Part 2: Windows hooks in managed settings

- Source file: `windows/managed-settings.json` in this repository. Install it to `C:\Program Files\ClaudeCode\managed-settings.json` with `windows/install-managed-settings.ps1` (run as admin). The script also supports `-Remove`.
- It holds 2 PreToolUse hooks:

```json
{
  "hooks": {
    "PreToolUse": [
      { "matcher": "Bash",
        "hooks": [{ "type": "command", "command": "\"C:/Users/<user>/AppData/Local/fastsh/fastsh.exe\" hook claude-code", "timeout": 5 }] },
      { "matcher": "mcp__fastsh__.*",
        "hooks": [{ "type": "command", "command": "node \"$HOME/.claude/hooks/fastsh-guard.mjs\"", "timeout": 5 }] }
    ]
  }
}
```

- The install script writes the real user path in place of `<user>`.
- The Mac has no managed settings file, so neither hook runs there.

### Part 3: the guard, `hooks/fastsh-guard.mjs`

- Node, not bash. Node starts in about 50 ms on nuc8; a bash hook costs about 155 ms. No dependencies.
- **Input.** The PreToolUse JSON on stdin. It collects every command string from `tool_input`:
  - `run`: `cmd`
  - `run_batch`: each entry of `cmds`, and `jobs[].cmd`
  - `session`: `cmd` (action `start`) and `input` (action `write`)
- **Rules.** It splits each command into segments at `;`, `&&`, `||`, `|`, and newlines, and checks each segment. The first match wins, in this order:

| Decision | Rule | Copies |
|---|---|---|
| deny | `rm` as a command, with any flags (option B) | user decision; `Bash(rm -rf:*)`, `Bash(rm -fr:*)` |
| deny | a path that matches `.env`, `.env.*`, `~/.ssh/`, `~/.aws/`, `*credential*`, `*secret*`, `*.pem`, `*.key` | the `Read(...)` deny rules |
| deny | `fetch` or `websearch` as a command | `WebFetch` deny |
| ask | `sudo`, `chmod 777`, `git push --force` or `-f`, `git reset --hard`, `git clean -fd`, `npm publish`, `eval` | the `permissions.ask` rules |
| allow | everything else | — |

- **Output.** Claude Code hook JSON: `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"|"ask","permissionDecisionReason":"..."}}`. On allow, it prints `{}`.
- **The deny message for `rm`:** "fastsh rm deletes files permanently, and trash is not installed here. Ask the user to delete the files."
- **Failure.** If the input is not valid JSON, deny. Reason: a guard that fails open lets every command through.
- **Tests.** `hooks/fastsh-guard.test.mjs`, run with `node --test`. One case for each rule, for each input field (`cmd`, `cmds`, `jobs`, session `input`), and for a chain where only the last segment is bad (`rg foo && rm -rf x`).
- **Keep in sync.** When a Bash `deny` or `ask` rule changes in `settings.json`, change the guard. A test reads `settings.json` and fails if a `Bash(...)` rule has no matching guard rule.

### Part 4: rules overlay

- File: `global/rules-windows/fastsh.md` in `agent-scripts`. On nuc8, link `~/.claude/rules` to `../agent-scripts/global/rules-windows`. Claude Code loads every file in `~/.claude/rules/` at startup; the Mac has no `~/.claude/rules`.
- Add `rules` to this repository's `.gitignore`, so the link on nuc8 is not committed.
- The overlay adds to `tooling.md` (which `AGENTS.md` always imports). It must not contradict it. Text:

```markdown
# fastsh (Windows only)

On this machine, a hook blocks the Bash tool. Use the `fastsh` MCP tools (`run`, `run_batch`, `session`) for each command that you would run in Bash. All rules in tooling.md still apply.

- Hooks do not rewrite fastsh commands. Choose `rg`, `fd`, and `eza` yourself.
- `trash` and `sd` are not installed here. Do not delete files: ask the user to delete them. For a multi-line replacement, use `Edit`.
- Batch independent commands in one `run_batch` call.
- For a lasting job, use Bash with `run_in_background: true`. The hook allows it.
- Add `# allow-shell` to a Bash command only when it needs an interactive TTY.
```

## Install order on nuc8

1. Close Claude Code and Codex.
2. Check the exe SHA-256 against `SHA256SUMS.txt` (the release is mutable).
3. `install --root <folder>` (Part 1).
4. Pull this repository and `agent-scripts`, so `hooks/fastsh-guard.mjs` and the overlay exist.
5. Create the `~/.claude/rules` link (Part 4).
6. Run `windows/install-managed-settings.ps1` as admin (Part 2).
7. Start Claude Code. Check: a Bash `rg` call is denied with "use fastsh"; `mcp__fastsh__run` `rm x` is denied; `git push --force` asks; `rg foo` runs.

## Rollback

1. `windows/install-managed-settings.ps1 -Remove` (admin).
2. Remove the `~/.claude/rules` link.
3. `%LOCALAPPDATA%\fastsh\fastsh.exe uninstall`. Or restore `.claude.json` and `config.toml` from their `.fastsh.bak` copies.

## Limits

- The guard matches text. A crafted command can get past it (`cat $(echo .e)nv`). `bash-guards.sh` has the same limit. `--root` is the real limit on writes; nothing limits reads.
- `PostToolUse` `context-handoff.sh` still runs after every call (about 40 ms).
- Only fastsh built-ins get faster. `git`, `node`, and builds start as programs and Defender scans them.
- fastsh is new: the repository was created on 2026-12-06, the exe is not signed, and `shell.rs`, `web.rs`, and `metrics.rs` were not audited.

## Open items

1. **Measure a hook command on Windows, with its shell.** Claude Code may start each hook command through Git Bash. If so, each hook costs a bash start (about 50 ms) plus Node, and the gain is smaller. Measure with `hooks/measure-latency.sh` before you build. The estimate "0.25–0.31 s to about 0.1 s per command" is not measured.
2. **`--root` folder.** One folder only. `C:\Users\<user>` covers the C: repos but not `D:\Github` or `D:\AI`.
3. **Codex.** The install adds fastsh to `config.toml`, but Codex gets no guard. Recommendation: remove the Codex entry after the install.
4. **Not verified:** that Claude Code on Windows follows a folder link in `~/.claude/rules`, and the managed-settings path `C:\Program Files\ClaudeCode\managed-settings.json`.
