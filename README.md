# agent-panel

See what an [agent-shell](https://github.com/xenodium/agent-shell) session runs in the background.

- **Strip.** A line under the input, only while something runs: `● Explore · find the hooks 1m12s`, one entry per
  item while they fit, else counts (`● 2 agents · 1 shell · ✓ 1 done`). `✓` stays 10 s; `✗` stays until you open it or
  send the next prompt. `● N SPC m p` in the mode line.
- **Items.** Subagents (Claude's Agent/Task, Codex's spawned agents), background shells (Claude's `run_in_background`
  Bash, Codex commands running over 10 s) and any other tool call running over 10 s. Reads, edits and searches never.
- **Panel.** `C-c C-j`, or `SPC m p` in Doom, opens one window beside the session. It shows the list first: this
  prompt's items, then the earlier prompts' items under `── earlier ──`, newest first, up to 100. `RET` opens an
  item's live view in the same window. `q` goes up one level, from the live view to the list and from the list back
  to the agent.
- **Live view.** Read-only. It follows new output until you move up.

The keys show at the right of each header line. `?` lists them all.

| List key | Does |
|---|---|
| `RET` | open its live view |
| `n` / `p` | next / previous line |
| `s` | ask the agent to stop it (y/n), steered into the session |
| `a` | start a question about it in the session's input |
| `c` | copy its id |
| `o` | open the file it reads |
| `/` | filter by typing, previewing in the panel |
| `q` | close the panel, back to the agent |

| Live-view key | Does |
|---|---|
| `n` / `p` | next / previous entry |
| `TAB` / `S-TAB` | open or fold an output / all |
| `]` / `[` | next / previous item |
| `/` | search |
| `RET` | open the file at point |
| `F` | follow new output, or stop |
| `s`, `a`, `c`, `o` | as in the list |
| `j` | its row in the chat |
| `q` | back to the list, on this item |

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
