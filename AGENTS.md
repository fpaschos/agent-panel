# agent-panel

An Emacs Lisp package: a one-line strip under an [agent-shell](https://github.com/xenodium/agent-shell) session's input
showing its running subagents and background shells, and a panel beside it (`C-c C-j`): their list,
then per item a read-only live buffer; `q` goes up a level. It only looks. This file is for agents working on this
repository.

A local repo, no remote yet. `~/.config/doom/.local/config.el` turns `agent-panel-mode` on and holds the personal
setup (`SPC m p`, the tiling split, evil-snipe off): keep that out of the package. The tickets are hbr-45 and hbr-47 in the
home's Beads (`/Users/fpaschos/Dev/Work/sapp/harbor-home`).

## Rules

- Only agent-shell's public API: `agent-shell-subscribe-to` from `agent-shell-mode-hook`, `agent-shell-session-id`,
  `agent-shell-prompt-steer`, `agent-shell-insert`, `agent-shell-unsubscribe` on clean-up. Two private reads, each
  guarded: the adapter's process for the ps scan (`agent-panel--adapter-pid`) and a tool call's chat row for `j`
  (`agent-panel-follow--row`). Declare no client capability; add nothing to
  `agent-shell-incoming-notification-functions`; never touch agent-shell's overlays or state. The one write is the
  `C-c C-j` key in `agent-shell-mode-map`, while `agent-panel-mode` is on.
- Nothing at load: hooks, keys and timers start with `agent-panel-mode`, and turning it off takes them back. No
  `with-eval-after-load` in the package (package-lint): evil's keys are set from the modes' bodies.
- The base (`agent-panel-track.el`) reads the tool call as agent-shell merges it: ACP's `kind`, `status`, `title`,
  `rawInput`, plus agent-shell's `:description` and `:permission-request-id`. Each agent's extras live in their own
  file and register in `agent-panel-extras` under their agent (`:update` runs for every agent and claims the item;
  `:classify`, `:poll`, `:source`, `:record` run for the item's own agent only). That includes
  their live-view renderer (`:record`): `agent-panel-follow.el` knows no agent's format. A missing or changed extra
  makes the live view poorer, never breaks the strip: parse in `condition-case`, read files with `ignore-errors`.
- An item's end has one owner: `acp` (its tool call's status), `poll` (a file or a process: Claude's background
  subagents and shells) or `event` (another tool call: Codex's "Complete subagent"). Two ends beat the owner: ACP
  `failed` fails any item (a launch that failed), and a stop tool's response (Claude's TaskStop) stops the task it
  names, since a subagent the agent stopped leaves no mark on disk.
- No timers while nothing runs: the strip ticks each second only while it shows a time to count (a running or a
  just-ended item, not a failed one waiting to be seen) or a candidate runs; the poll
  steps 3, 10, 30 s and stops when nothing waits on it.

## Files

- `agent-panel.el`: entry, subscription, strip overlay, mode line, poll and ps scan, the panel's list, the filter
  (`/`), keys.
- `agent-panel-track.el`: the item model, from ACP events; the shared helpers.
- `agent-panel-claude.el`: `_meta.claudeCode` (`toolName`, `toolResponse`, `parentToolUseId`), `.meta.json`, a shell
  output's `[exited with code N]` or `[killed]`, TaskStop responses, reading the ps scan, the transcript renderer.
- `agent-panel-codex.el`: "Start/Complete subagent" calls (`rawInput.agentThreadId`, `activityKind`),
  `_meta.terminal_output_delta`, rollouts in `~/.codex/sessions`, the rollout renderer.
- `agent-panel-follow.el`: the live buffer: tailing, folded entries, keys, stop, ask, jump; the panel window.

## Checks

`make deps` once (agent-shell, acp, shell-maker at the commits `~/.config/doom/packages.el` pins, and package-lint),
then `make compile` (warnings are errors), `make lint` (package-lint and checkdoc) and `make test` pass. Tests are black-box ERT scenarios that replay ACP traffic recorded from real
sessions (`tests/fixtures/*.eld`) and fake files on disk; they run in `emacs -Q --batch`, never in the user's Emacs.

To record new traffic: subscribe a function to a throwaway session (`agent-shell-new-temp-shell`) that appends
`(TIME EVENT DATA)` per event with `prin1`, then trim it to the events and fields a test needs.
