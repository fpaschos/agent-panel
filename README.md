# agent-panel

See what an [agent-shell](https://github.com/xenodium/agent-shell) session runs in the background.

- **Strip.** A line under the input, only while something runs: `● Explore · find the hooks 1m12s`, one entry per
  item while they fit, else counts (`● 2 agents · 1 shell · ✓ 1 done`). `✓` stays 10 s; `✗` stays until you open it or
  send the next prompt. `● N` in the mode line.
- **Items.** Subagents (Claude's Agent/Task, Codex's spawned agents), background shells (Claude's `run_in_background`
  Bash, Codex commands running over 10 s) and any other tool call running over 10 s. Reads, edits and searches never.
- **Picker.** `C-c C-j` or `SPC m j`: type to filter, move to preview, `RET` to open.
- **Live buffer.** Read-only, one window beside the session, following new output until you move up.

| Key | Does |
|---|---|
| `n` / `p` | next / previous entry |
| `TAB` / `S-TAB` | open or fold an output / all |
| `]` / `[` | next / previous item |
| `/` | search |
| `RET` | open the file at point |
| `F` | follow new output, or stop |
| `s` | ask the agent to stop it (y/n), steered into the session |
| `a` | start a question about it in the session's input |
| `c` | copy its id |
| `o` | open the file it reads |
| `j` | its row in the chat |
| `q` | back to the session |

## Install

```elisp
(progn (add-to-list 'load-path "~/.config/doom/.local/agent-panel") (require 'agent-panel))
```

## Develop

```sh
make deps     # agent-shell, acp, shell-maker at the pinned commits
make compile  # warnings are errors
make test     # ERT, batch Emacs
```
