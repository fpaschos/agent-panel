# Verify: agent-panel

## Paths

1. **claude**: a Claude session runs a foreground subagent, a background subagent and a background Bash. The strip under
   the input and `● N` in the mode line show each, then `✓`; each live buffer shows its work.
2. **codex**: a Codex session runs a long command and spawns a subagent. Both show on the strip; the subagent's live
   buffer shows its rollout, the command's its streamed output.
3. **stop**: `s` (y/n answered yes) on a background Bash, then a background subagent, steers `Stop task <id>.` into the
   session; both end `■ stopped`.
4. **panel and keys**: `C-c C-j` opens the list; `RET` opens an item, `]`/`[` move, `q` goes up a level,
   `?` lists the keys (the harness's `panel-drill` and `live-keys`). The `/` filter's typing and preview are checked
   live with the user: no script types into the user's minibuffer.

## Harness

`scripts/verify.sh claude|codex|stop`, from the repo's root. Through emacsclient, in the user's running Emacs (the real
service, with agent-panel reloaded from this tree), it starts a throwaway `agent-shell-new-temp-shell` session, not
displayed, sends the path's prompt (`scripts/verify.el`), samples the strip every 2 s, opens a frame of its own with the
session and a live buffer for one screenshot, and kills the session at the end. No window of the user's changes.
`RECORD=N` films that frame for N seconds first (`frame.mov`; the frame stays in front that long): the README's GIF,
`docs/images/strip.gif`, is its first 8 s, cropped to the session's lower half (no home paths, no usage figures).

Evidence folder, printed last: `/tmp/agent-panel-verify/<time>-<path>/`:

- `summary.json`: checks `run-completed`, `kinds-seen`, `all-ended`, `no-read-edit-search`, `strip-shown`,
  `strip-gone`, `no-errors`, `notification-fns-untouched`, `screenshot`, and `stopped` on the stop path.
- `strip.log`: each sample: seconds, the strip's text, the mode line, each item `kind/label/title/status`.
- `live-N-KIND.txt`: each item's live buffer: its header line, its source file, its text.
- `chat.txt`: the session's last 6000 characters.
- `events.eld`: the ACP events the panel read, `(TIME EVENT DATA)` a line: fixtures for the tests.
- `frame.png`: the session with the strip under its input, and a live buffer beside it.

## Look

- `frame.png`: the strip sits under the input, on its own line, below chat mode's draft; the cursor stays on the input;
  `● N` in the mode line. The live buffer has its header line (`● running 12s   Explore · …`).
- `strip.log`: items appear only once classified (a subagent at once, a background Bash once `run_in_background` came,
  a Codex command after 10 s); one entry each while they fit, else counts; `✓` items gone 10 s after their end; the
  last line has no strip.
- `live-*.txt`: a Claude subagent: `· prompt`, its text, `· Tool  input` lines; a shell: its ticks and
  `[exited with code 0]` or `[killed]`; a Codex subagent: its own work only, from its `thread_settings_applied` on.
- `chat.txt`: the agent's report; on the stop path, its TaskStop calls.

## Limits

macOS only (`screencapture`). A run takes 1 to 3 minutes and one throwaway agent turn (a few cents). The screenshot needs macOS screen-recording
permission for the terminal running it, and an unlocked screen (locked: `shot.err` says "could not create image from
rect"); without either, `screenshot` fails and the rest stands. The filter's typing and
preview are not proven by the harness (path 4).
