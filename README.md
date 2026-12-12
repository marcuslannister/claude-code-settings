# Claude Code Settings

Personal `~/.claude` configuration for Claude Code on macOS, Linux, and Windows (Git Bash).

## Layout

- [settings.json](settings.json): permissions (`allow`, `deny`, `ask`), hook registrations, plugins, and model effort settings.
- [keybindings.json](keybindings.json): custom key bindings (`ctrl+enter` sends queued messages now).
- [hooks/](hooks/): hook scripts, `lib.sh` shared helpers, and `test-hooks.sh` self-checks.
- [status-line/context-bar.sh](status-line/context-bar.sh): two-line terminal status bar (model, effort, directory, Git diff, context fill, prompt cache, and Metrix rate-limit export).
- `CLAUDE.md` and `agent-rules`: symlinks to the shared instruction and rule files in `../agent-scripts/global/`.

## Verification

```bash
bash hooks/test-hooks.sh
```

## License

MIT License — see [LICENSE](LICENSE).
