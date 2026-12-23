# agent-panel

An Emacs Lisp package: a one-line strip under an [agent-shell](https://github.com/xenodium/agent-shell) session's input
showing its running subagents and background shells, a picker (`C-c C-j`, `SPC m j`) and a read-only live buffer per
item. It only looks. This file is for agents working on this repository.

A local repo, no remote yet. `~/.config/doom/.local/config.el` loads it with one line. The ticket is hbr-45 in the
home's Beads (`/Users/fpaschos/Dev/Work/sapp/harbor-home`).

## Rules

- Only agent-shell's public API: `agent-shell-subscribe-to` from `agent-shell-mode-hook`, `agent-shell-session-id`,
  `agent-shell-prompt-steer`, `agent-shell-insert`. One private read, guarded: the adapter's process for the ps scan
  (`agent-panel--adapter-pid`). Declare no client capability; add nothing to
  `agent-shell-incoming-notification-functions`; never touch agent-shell's overlays or state.
- The base (`agent-panel-track.el`) reads standard ACP only: `kind`, `status`, `rawInput`. Each agent's extras live in
  their own file and register in `agent-panel-extras`. A missing or changed extra makes the live view poorer, never
  breaks the strip: parse in `condition-case`, read files with `ignore-errors`.
- An item's end has one owner: `acp` (its tool call's status), `poll` (a file or a process: Claude's background
  subagents and shells) or `event` (another tool call: Codex's "Complete subagent").
- No timers while nothing runs: the strip ticks each second only while it shows something or a candidate runs; the poll
  steps 3, 10, 30 s and stops when nothing waits on it.

## Files

- `agent-panel.el`: entry, subscription, strip overlay, mode line, poll, picker, keys.
- `agent-panel-track.el`: the item model, from ACP events.
- `agent-panel-claude.el`: `_meta.claudeCode` (`toolName`, `toolResponse`, `parentToolUseId`), `.meta.json`, a shell
  output's `[exited with code N]`, the ps scan.
- `agent-panel-codex.el`: "Start/Complete subagent" calls (`rawInput.agentThreadId`, `activityKind`),
  `_meta.terminal_output_delta`, rollouts in `~/.codex/sessions`.
- `agent-panel-follow.el`: the live buffer: tailing, rendering, keys, stop, ask.

## Checks

`make deps` once (agent-shell, acp, shell-maker at the commits `~/.config/doom/packages.el` pins), then `make compile`
(warnings are errors) and `make test` pass. Tests are black-box ERT scenarios that replay ACP traffic recorded from real
sessions (`tests/fixtures/*.eld`) and fake files on disk; they run in `emacs -Q --batch`, never in the user's Emacs.

To record new traffic: subscribe a function to a throwaway session (`agent-shell-new-temp-shell`) that appends
`(TIME EVENT DATA)` per event with `prin1`, then trim it to the events and fields a test needs.
