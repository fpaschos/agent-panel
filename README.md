# agent-panel

See what an [agent-shell](https://github.com/xenodium/agent-shell) session runs in the background.

![The strip under the input: two subagents and a shell running, then one done; the count in the mode line](docs/images/strip.gif)

- **Strip.** A line under the input, only while something runs: `● Explore · find the hooks 1m12s`, one entry per
  item while they fit, else counts (`● 2 agents · 1 shell · ✓ 1 done`). `✓` stays 10 s; `✗` stays until you open it or
  send the next prompt. `● N C-c C-j` in the mode line (`agent-panel-key-hint`).
- **Items.** Subagents (Claude's Agent/Task, Codex's spawned agents), background shells (Claude's `run_in_background`
  Bash, Codex commands running over 10 s) and any other tool call running over 10 s. Reads, edits and searches never.
- **Panel.** `C-c C-j` opens one window beside the session. It shows the list first: this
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

Requires Emacs 29.1 and agent-shell 1.0.8. Install it, then turn the mode on once agent-shell loads. Loading the
package alone changes nothing.

```elisp
;; Emacs 30: use-package with :vc
(use-package agent-panel
  :vc (:url "https://github.com/fpaschos/agent-panel")
  :after agent-shell
  :config (agent-panel-mode 1))

;; Emacs 29: package-vc, once
(package-vc-install "https://github.com/fpaschos/agent-panel")

;; straight.el
(straight-use-package '(agent-panel :host github :repo "fpaschos/agent-panel"))

;; Doom: in packages.el, then turn it on in config.el
(package! agent-panel :recipe (:host github :repo "fpaschos/agent-panel"))
(after! agent-shell (agent-panel-mode 1))

;; From a clone
(add-to-list 'load-path "~/path/to/agent-panel")
(autoload 'agent-panel-mode "agent-panel" nil t)
(with-eval-after-load 'agent-shell (agent-panel-mode 1))
```

| Setting | Default | Does |
|---|---|---|
| `agent-panel-split-function` | `split-window-right` | makes the panel's window beside the session |
| `agent-panel-key-hint` | `"C-c C-j"` | the key the mode line names, or nil |
| `agent-panel-done-seconds` | 10 | how long a finished item stays on the strip |
| `agent-panel-long-call-seconds` | 10 | how long any other tool call runs before it shows |
| `agent-panel-history` | 100 | how many items a panel keeps |

Under evil the panel's buffers start in normal state with their own keys. If evil-snipe takes `s`, turn it off in
`agent-panel-list-mode-hook` and `agent-panel-follow-mode-hook`.

## Develop

```sh
make deps     # agent-shell, acp, shell-maker at the pinned commits
make compile  # warnings are errors
make lint     # package-lint and checkdoc, as MELPA runs them
make test     # ERT, batch Emacs
```
