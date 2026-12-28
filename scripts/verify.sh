#!/usr/bin/env bash
# The verify harness: one path, as a user, in the user's running Emacs.
#
#   scripts/verify.sh claude|codex|stop
#
# Loads scripts/verify.el through emacsclient and starts the run there (a
# throwaway agent-shell session, not displayed); takes the screenshot the
# run asks for (`screencapture' of its own frame); waits for `done'. Prints
# the evidence folder last; exits 0 only when every check in summary.json
# passes. RECORD=N films that frame for N seconds first (frame.mov), its
# strip and live buffer moving: what the README's GIF is made from.

set -u
path=${1:-}
case "$path" in
  claude|codex|stop) ;;
  -h|--help|*) sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0"; [ -n "$path" ] && [ "$path" != -h ] && [ "$path" != --help ] && exit 2; exit 0 ;;
esac

root=$(cd "$(dirname "$0")/.." && pwd)
dir=/tmp/agent-panel-verify/$(date +%Y%m%d-%H%M%S)-$path
mkdir -p "$dir"

# The keymaps are defvars: a reload keeps the old ones unless they go first.
emacsclient --eval "(progn (add-to-list 'load-path \"$root\") (makunbound 'agent-panel-follow-mode-map) (makunbound 'agent-panel-list-mode-map) (dolist (f (list \"agent-panel-track\" \"agent-panel-follow\" \"agent-panel-claude\" \"agent-panel-codex\" \"agent-panel\")) (load (expand-file-name f \"$root\") nil t)) (agent-panel-mode 1) (load \"$root/scripts/verify.el\" nil t) (agent-panel-verify-start '$path \"$dir\"))" >"$dir/start.txt" 2>&1 || {
  echo "verify.sh: emacsclient failed: $(cat "$dir/start.txt")" >&2; echo "$dir"; exit 1; }

deadline=$((SECONDS + 420))
while [ ! -e "$dir/done" ] && [ $SECONDS -lt $deadline ]; do
  if [ -e "$dir/shot-request" ] && [ ! -e "$dir/shot-done" ] && [ ! -e "$dir/shot-failed" ]; then
    front=$(lsappinfo info -only bundleid "$(lsappinfo front)" 2>/dev/null | sed -n 's/.*="\(.*\)"/\1/p')
    open -a Emacs; sleep 1
    if [ -n "${RECORD:-}" ]; then
      screencapture -x -v -V "$RECORD" -R "$(cat "$dir/shot-request")" "$dir/frame.mov" 2>>"$dir/shot.err"
    fi
    if screencapture -x -R "$(cat "$dir/shot-request")" "$dir/frame.png" 2>>"$dir/shot.err" && [ -s "$dir/frame.png" ]; then
      touch "$dir/shot-done"; [ -n "$front" ] && open -b "$front"
    else
      touch "$dir/shot-failed"
    fi
  fi
  sleep 1
done

if [ ! -e "$dir/done" ]; then
  echo "verify.sh: no result after 420 s" >&2; echo "$dir"; exit 1
fi
jq -r '.checks[] | "\(if .ok then "ok  " else "FAIL" end) \(.name): \(.detail)"' "$dir/summary.json"
echo "$dir"
[ "$(jq -r .pass "$dir/summary.json")" = true ]
