;;; agent-panel-follow.el --- The live buffer of a subagent or shell -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Fotis Paschos

;; Author: Fotis Paschos <https://github.com/fpaschos>

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A read-only buffer per item, shown in one window reused beside the
;; session.  It reads its source by tailing from the last offset on a
;; timer (file-notify misses appends on macOS): a Claude subagent's
;; transcript, a Codex subagent's rollout, a shell's output file; a shell
;; with no file shows the output ACP streamed.  Each line is parsed in a
;; `condition-case': an unknown record is skipped, never an error.  It
;; follows new output like tail -f until you move up (`F' toggles).

;;; Code:

(require 'agent-panel-track)
(require 'ansi-color)
(require 'text-property-search)

(require 'json)

(declare-function agent-shell-prompt-steer "agent-shell-prompt-queue")
(declare-function agent-shell-insert "agent-shell")
(declare-function ffap-file-at-point "ffap")
;; agent-panel.el, which requires this file:
(declare-function agent-panel-item-label-or-kind "agent-panel")
(declare-function agent-panel-list-show "agent-panel")
(declare-function agent-panel--redraw "agent-panel")

(defcustom agent-panel-split-function #'split-window-right
  "The function that makes the panel's window beside the session's.
Called with no arguments in the session's window; it returns the new window."
  :type 'function
  :group 'agent-panel)

(defvar-local agent-panel-follow--item nil "The item this buffer shows.")
(defvar-local agent-panel-follow--offset 0 "Bytes of the source read so far.")
(defvar-local agent-panel-follow--partial "" "An incomplete last line, read again.")
(defvar-local agent-panel-follow--follow t "Non-nil while it follows new output.")
(defvar-local agent-panel-follow--timer nil "The tailing timer.")
(defvar-local agent-panel-follow--last-output nil "When output last came, a `float-time'.")
(defvar-local agent-panel-follow--state nil
  "The extras' own reading state, a plist; cleared when the source is read again.")
(defvar-local agent-panel-follow--source nil "The file read.")
(defvar-local agent-panel-follow--shown nil
  "The newest streamed chunk shown: a cell of the item's chunk list.")
(defvar-local agent-panel-follow--looked nil "When the source was last looked for, while not found.")
(defvar-local agent-panel-follow--mark ""
  "The source's 64 bytes before the offset, as read: a rewrite changes them.")

(defvar agent-panel-follow--window nil "The one window live buffers are shown in.")

(defconst agent-panel-follow-chunk 524288
  "Bytes read at most each tick.")

;; ====== RENDERING ======

(defun agent-panel-follow--insert (text &optional props)
  "Insert TEXT at the end with PROPS, keeping point where it was unless following."
  (let ((inhibit-read-only t))
    (save-excursion
      (goto-char (point-max))
      (insert (if props (apply #'propertize text props) text)))))

(defun agent-panel-follow--entry (header body &optional tool-id)
  "Insert an entry: HEADER, a dotted line, and BODY folded under it.
TOOL-ID names it, so its result can be put under it later."
  (agent-panel-follow--insert (concat "· " (string-trim-right header) "\n")
                              (list 'face 'shadow 'agent-panel-entry t 'agent-panel-tool-id tool-id))
  (when (and body (not (string-empty-p (string-trim body))))
    (agent-panel-follow--body (point-max) body)))

(defun agent-panel-follow--body (pos body)
  "Insert BODY at POS, folded."
  (let ((inhibit-read-only t)
        (text (concat (replace-regexp-in-string "^" "    " (string-trim-right body)) "\n")))
    (save-excursion
      (goto-char pos)
      (let ((start (point)))
        (insert text)
        (let ((ov (make-overlay start (point))))
          (overlay-put ov 'agent-panel-body t)
          (overlay-put ov 'invisible t)
          (overlay-put ov 'evaporate t))))))

(defun agent-panel-follow--result (tool-id text)
  "Put TEXT, the result of TOOL-ID, folded under its entry; else at the end."
  (let ((pos (save-excursion
               (goto-char (point-min))
               (when-let* ((match (text-property-search-forward 'agent-panel-tool-id tool-id #'equal)))
                 (goto-char (prop-match-end match))
                 ;; Past the entry's line and a body already under it.
                 (forward-line 0)
                 (forward-line 1)
                 (while (and (not (eobp)) (agent-panel-follow--body-at (point)))
                   (forward-line 1))
                 (point)))))
    (agent-panel-follow--body (or pos (point-max)) text)))

(defun agent-panel-follow--text (content)
  "The text of a message CONTENT: a string, or a list of parts."
  (cond ((stringp content) content)
        ((listp content)
         (mapconcat (lambda (part)
                      (let ((text (or (map-elt part 'text)
                                      (let ((c (map-elt part 'content)))
                                        (and c (agent-panel-follow--text c)))
                                      "")))
                        (if (stringp text) text "")))
                    content "\n"))
        (t "")))

(defun agent-panel-follow--summary (input keys)
  "A tool's INPUT in one line: the first of KEYS it has, else all of it."
  (let ((s (cond ((stringp input) input)
                 ((consp input)
                  (or (seq-some (lambda (k) (let ((v (map-elt input k))) (and (stringp v) v))) keys)
                      (json-encode input)))
                 (t ""))))
    (truncate-string-to-width (replace-regexp-in-string "[ \t\n]+" " " s) 160 nil nil "…")))

(defun agent-panel-follow--line (line)
  "Show LINE of the source; skip what can't be read.
A subagent's line is a JSON record its agent's extras show (`:record');
any other is output."
  (let ((item agent-panel-follow--item))
    (condition-case nil
        (if (eq (agent-panel-item-kind item) 'subagent)
            (when-let* ((record (agent-panel--read-json-line line)))
              (agent-panel--extras-call :record item record))
          (agent-panel-follow--insert (concat (ansi-color-apply line) "\n")))
      (error nil))))

(defun agent-panel-follow--find-source (item)
  "ITEM's source: its own, else the one its extras find late."
  (or (agent-panel-item-source item)
      (when-let* ((file (agent-panel--extras-call :source item)))
        (setf (agent-panel-item-source item) file))))

(defun agent-panel-follow--bytes (file beg end)
  "FILE's bytes from BEG to END, unibyte; \"\" when there are none."
  (setq beg (max 0 beg))
  (if (<= end beg)
      ""
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (ignore-error file-error (insert-file-contents-literally file nil beg end))
      (buffer-string))))

(defun agent-panel-follow--reset ()
  "Forget what was read: the buffer empty, the source read from its start."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (dolist (o (overlays-in (point-min) (point-max))) (delete-overlay o)))
  (setq agent-panel-follow--offset 0
        agent-panel-follow--partial ""
        agent-panel-follow--mark ""
        agent-panel-follow--state nil
        agent-panel-follow--shown nil))

(defun agent-panel-follow--read ()
  "Read what the source got since the last time.  Non-nil if anything came."
  (let* ((item agent-panel-follow--item)
         (file (or agent-panel-follow--source
                   ;; Finding it globs the agent's folders: every 5 s, not each tick.
                   (when (or (null agent-panel-follow--looked)
                             (>= (- (agent-panel--now) agent-panel-follow--looked) 5))
                     (setq agent-panel-follow--looked (agent-panel--now))
                     (setq agent-panel-follow--source (agent-panel-follow--find-source item))))))
    (cond
     ((and file (file-readable-p file))
      (let ((size (or (agent-panel--file-size file) 0)))
        ;; Rewritten under us (Claude rewrites a transcript as it runs):
        ;; what we read is no longer there, so read it all again.
        (unless (equal (agent-panel-follow--bytes file (- agent-panel-follow--offset 64)
                                                  agent-panel-follow--offset)
                       agent-panel-follow--mark)
          (agent-panel-follow--reset))
        (when (> size agent-panel-follow--offset)
          (let* ((end (min size (+ agent-panel-follow--offset agent-panel-follow-chunk)))
                 (bytes (concat agent-panel-follow--partial
                                (agent-panel-follow--bytes file agent-panel-follow--offset end)))
                 (lines (split-string bytes "\n")))
            (setq agent-panel-follow--offset end
                  agent-panel-follow--partial (car (last lines))
                  agent-panel-follow--mark (agent-panel-follow--bytes file (- end 64) end))
            (dolist (line (butlast lines))
              (agent-panel-follow--line (decode-coding-string line 'utf-8)))
            t))))
     ((and (null file) (memq (agent-panel-item-kind item) '(shell long)))
      ;; Output ACP streamed (Codex): the chunks after the last one shown.
      (let ((head (agent-panel-item-output item)))
        (unless (eq head agent-panel-follow--shown)
          (agent-panel-follow--insert
           (ansi-color-apply (agent-panel-streamed item agent-panel-follow--shown)))
          (setq agent-panel-follow--shown head)
          t))))))

(defun agent-panel-follow--tick (buffer)
  "Read BUFFER's source; follow; stop once its item ended and nothing came."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((came (agent-panel-follow--read)))
        (when came
          (setq agent-panel-follow--last-output (agent-panel--now))
          (when agent-panel-follow--follow
            (dolist (window (get-buffer-window-list buffer nil t))
              (set-window-point window (point-max)))))
        (force-mode-line-update)
        (when (and (not came) (not (eq (agent-panel-item-status agent-panel-follow--item) 'running)))
          (agent-panel-follow--tail-stop))))))

(defun agent-panel-follow--tail-stop ()
  "Stop tailing."
  (setq agent-panel-follow--timer (agent-panel--cancel agent-panel-follow--timer)))

(defun agent-panel-follow--tail-start ()
  "Tail the source each second."
  (unless (timerp agent-panel-follow--timer)
    (setq agent-panel-follow--timer (run-at-time 0 1 #'agent-panel-follow--tick (current-buffer)))))

(defconst agent-panel-follow-hint "]/[ items · TAB fold · s stop · a ask · q list · ? keys"
  "The keys shown at the right of a live buffer's header line.")

(defconst agent-panel-follow-keys
  "n/p  next/previous entry      TAB/S-TAB  open or fold output / all
]/[  next/previous item       /          search
RET  open the file at point   F          follow new output, or stop
s    stop it (asks y/n)       a          ask about it in the session
c    copy its id              o          open the file it reads
j    its row in the chat      q          back to the list"
  "Every key of a live buffer, as `?' shows them.")

(defun agent-panel-follow-help ()
  "Show every key of a live buffer."
  (interactive)
  (message "%s" agent-panel-follow-keys))

(defun agent-panel-follow--header ()
  "The header line: what it is, its status, its time."
  (let* ((item agent-panel-follow--item)
         (status (agent-panel-item-status item))
         (time (agent-panel-duration (agent-panel-item-elapsed item))))
    (concat " "
            (pcase status
              ('running (propertize "● running " 'face 'warning))
              ('failed (propertize "✗ failed " 'face 'error))
              ('stopped (propertize "■ stopped " 'face 'shadow))
              (_ (propertize "✓ done " 'face 'success)))
            (if (eq status 'running) time (concat "in " time))
            "   " (agent-panel-item-label-or-kind item) " · " (or (agent-panel-item-title item) "")
            (if (and (eq (agent-panel-item-kind item) 'shell) agent-panel-follow--last-output)
                (format "   last output %s ago"
                        (agent-panel-duration (- (agent-panel--now) agent-panel-follow--last-output)))
              "")
            (if agent-panel-follow--follow "" (propertize "   [not following: F]" 'face 'shadow))
            ;; The keys, at the right: where they work, not to be remembered.
            ;; Two spaces at least: the align collapses when the title is wider.
            "  " (propertize " " 'display `(space :align-to (- right ,(string-width agent-panel-follow-hint) 1)))
            (propertize agent-panel-follow-hint 'face 'shadow))))


;; ====== THE MODE ======

(declare-function evil-set-initial-state "ext:evil-core")
(declare-function evil-define-key* "ext:evil-core")

(defun agent-panel-follow-evil-keys (map)
  "Under evil, start this mode in normal state with MAP's keys there too.
Called from a mode's body, before evil sets the buffer's state.  One
list of keys: evil's normal state would shadow the plain ones.  Only
MAP's own keys: its parent, `special-mode-map', would bring `q' as
`quit-window'."
  (when (featurep 'evil)
    (evil-set-initial-state major-mode 'normal)
    (map-keymap-internal (lambda (key command)
                           ;; Evil keeps its state maps here too: keymaps, not commands.
                           (when (commandp command)
                             (evil-define-key* 'normal map (vector key) command)))
                map)))

(defvar-keymap agent-panel-follow-mode-map
  :doc "Keys of a live buffer."
  "n" #'agent-panel-follow-next-entry
  "p" #'agent-panel-follow-previous-entry
  "TAB" #'agent-panel-follow-toggle
  "<backtab>" #'agent-panel-follow-toggle-all
  "]" #'agent-panel-follow-next-item
  "[" #'agent-panel-follow-previous-item
  "/" #'isearch-forward
  "RET" #'agent-panel-follow-open-path
  "F" #'agent-panel-follow-toggle-follow
  "s" #'agent-panel-follow-stop-item
  "a" #'agent-panel-follow-ask
  "c" #'agent-panel-follow-copy-id
  "o" #'agent-panel-follow-open-raw
  "j" #'agent-panel-follow-jump
  "q" #'agent-panel-follow-quit
  "?" #'agent-panel-follow-help)

(define-derived-mode agent-panel-follow-mode special-mode "Agent-Panel"
  "The live view of a subagent or shell.
\\{agent-panel-follow-mode-map}"
  (setq-local header-line-format '(:eval (agent-panel-follow--header)))
  (setq-local truncate-lines nil)
  (add-hook 'post-command-hook #'agent-panel-follow--moved nil t)
  (add-hook 'kill-buffer-hook #'agent-panel-follow--tail-stop nil t)
  (agent-panel-follow-evil-keys agent-panel-follow-mode-map))


(defun agent-panel-follow--moved ()
  "Moving up stops following; reaching the end follows again."
  (when (eq (window-buffer) (current-buffer))
    (setq agent-panel-follow--follow (>= (point) (save-excursion (goto-char (point-max))
                                                                  (forward-line -1) (point))))))

(defun agent-panel-follow--buffer (item &optional create)
  "ITEM's live buffer; made with CREATE when it has none."
  (or (agent-panel--buffer-where 'agent-panel-follow--item item)
      (when create
        (with-current-buffer (generate-new-buffer
                              (format "*agent-panel: %s · %s*"
                                      (agent-panel-item-label-or-kind item)
                                      (truncate-string-to-width (or (agent-panel-item-title item) "") 40)))
          (agent-panel-follow-mode)
          (setq agent-panel-follow--item item)
          (agent-panel-follow--tail-start)
          (current-buffer)))))

(defun agent-panel-follow--display (buffer session)
  "Show BUFFER in the live window beside SESSION's; return the window."
  (let* ((from (or (get-buffer-window session) (selected-window)))
         ;; The panel's window of this frame only: never one in another.
         (window (if (and (window-live-p agent-panel-follow--window)
                          (eq (window-frame agent-panel-follow--window) (window-frame from))
                          (not (eq agent-panel-follow--window from)))
                     agent-panel-follow--window
                   (with-selected-window from
                     ;; A plain split when the user's fails.
                     (or (condition-case nil (funcall agent-panel-split-function) (error nil))
                         (split-window-right))))))
    (set-window-buffer window buffer)
    (set-window-dedicated-p window nil)
    (setq agent-panel-follow--window window)))

(defun agent-panel-follow-open (item)
  "Show ITEM's live buffer in the panel and select it.
Opened, a failed item leaves the strip."
  (let* ((session (agent-panel-item-session item))
         (window (agent-panel-follow--display (agent-panel-follow--buffer item t) session)))
    (unless (agent-panel-item-seen item)
      (setf (agent-panel-item-seen item) t)
      (when (buffer-live-p session)
        (with-current-buffer session (agent-panel--redraw))))
    (select-window window)))

(defun agent-panel-follow-notify (item)
  "ITEM was updated: its live buffer tails again if it stopped."
  (when-let* ((buffer (agent-panel-follow--buffer item)))
    (with-current-buffer buffer (agent-panel-follow--tail-start))))

(defun agent-panel-follow--of-session-p (buffer session)
  "Non-nil when BUFFER is a live buffer of SESSION's."
  (when-let* ((item (buffer-local-value 'agent-panel-follow--item buffer)))
    (eq (agent-panel-item-session item) session)))

(defun agent-panel-follow-refresh-headers (session)
  "Redraw the header lines of SESSION's live buffers shown."
  (dolist (window (window-list-1 nil 'nomini t))
    (let ((buffer (window-buffer window)))
      (when (agent-panel-follow--of-session-p buffer session)
        (with-current-buffer buffer (force-mode-line-update))))))

(defun agent-panel-follow-session-gone (session)
  "SESSION ended: its live buffers stop tailing, and keep their content."
  (dolist (buffer (buffer-list))
    (when (agent-panel-follow--of-session-p buffer session)
      (with-current-buffer buffer (agent-panel-follow--tail-stop)))))

;; ====== COMMANDS ======

(defun agent-panel-follow--item-or-error ()
  "The item of this live buffer, or of the panel list's line at point."
  (or agent-panel-follow--item
      (get-text-property (point) 'agent-panel-item)
      (user-error "No item here")))

(defun agent-panel-follow--to-entry (n forward)
  "Go to the Nth entry after point, or before it unless FORWARD."
  (dotimes (_ (or n 1))
    (when-let* ((m (save-excursion
                     (if forward
                         (progn (end-of-line) (text-property-search-forward 'agent-panel-entry t t))
                       (beginning-of-line)
                       (text-property-search-backward 'agent-panel-entry t t)))))
      (goto-char (prop-match-beginning m)))))

(defun agent-panel-follow-next-entry (&optional n)
  "Go to the next entry (a tool call, the prompt); N times."
  (interactive "p")
  (agent-panel-follow--to-entry n t))

(defun agent-panel-follow-previous-entry (&optional n)
  "Go to the previous entry; N times."
  (interactive "p")
  (agent-panel-follow--to-entry n nil))

(defun agent-panel-follow--body-at (pos)
  "The folded body overlay at POS, or nil."
  (seq-find (lambda (o) (overlay-get o 'agent-panel-body)) (overlays-at pos)))

(defun agent-panel-follow--body-after (pos)
  "The folded body under the entry at POS, or nil."
  (save-excursion
    (goto-char pos)
    (forward-line 1)
    (agent-panel-follow--body-at (point))))

(defun agent-panel-follow-toggle ()
  "Open or fold the output of the entry at point."
  (interactive)
  (when-let* ((body (agent-panel-follow--body-after (line-beginning-position))))
    (overlay-put body 'invisible (not (overlay-get body 'invisible)))))

(defun agent-panel-follow-toggle-all ()
  "Open every output, or fold them all when one is open."
  (interactive)
  (let* ((bodies (seq-filter (lambda (o) (overlay-get o 'agent-panel-body))
                             (overlays-in (point-min) (point-max))))
         (fold (seq-some (lambda (o) (not (overlay-get o 'invisible))) bodies)))
    (dolist (o bodies) (overlay-put o 'invisible fold))))

(defun agent-panel-follow--step (delta)
  "Show the item DELTA places from this one, in this window."
  (let* ((item (agent-panel-follow--item-or-error))
         (items (agent-panel-items (agent-panel-item-session item)))
         (index (seq-position items item #'eq))
         (next (and index (nth (+ index delta) items))))
    (if (not next)
        (message "No %s item" (if (> delta 0) "next" "previous"))
      (agent-panel-follow-open next))))

(defun agent-panel-follow-next-item ()
  "Show the session's next item."
  (interactive)
  (agent-panel-follow--step 1))

(defun agent-panel-follow-previous-item ()
  "Show the session's previous item."
  (interactive)
  (agent-panel-follow--step -1))

(defun agent-panel-follow-open-path ()
  "Open the file named at point."
  (interactive)
  (require 'ffap)
  (if-let* ((file (ffap-file-at-point)))
      (find-file-other-window file)
    (user-error "No file at point")))

(defun agent-panel-follow-toggle-follow ()
  "Follow new output, or stop following."
  (interactive)
  (setq agent-panel-follow--follow (not agent-panel-follow--follow))
  (when agent-panel-follow--follow (goto-char (point-max)))
  (message "%s" (if agent-panel-follow--follow "Following" "Not following")))

(defun agent-panel-follow--id (item)
  "The id a Stop or a question names for ITEM."
  (or (agent-panel-item-task-id item) (agent-panel-item-id item)))

(defun agent-panel-follow--session (item)
  "ITEM's session buffer; an error when it is gone."
  (let ((session (agent-panel-item-session item)))
    (unless (buffer-live-p session) (user-error "Its session is gone"))
    session))

(defun agent-panel-follow-stop-item ()
  "Ask the session's agent to stop this item, after a y/n.
Steered into the session (an idle one gets it as a prompt).  Best effort:
an agent that can't stop it leaves it running."
  (interactive)
  (let* ((item (agent-panel-follow--item-or-error))
         (id (agent-panel-follow--id item)))
    (unless (eq (agent-panel-item-status item) 'running)
      (user-error "It is not running"))
    (let ((session (agent-panel-follow--session item)))
      (when (y-or-n-p (format "Ask the agent to stop %s (%s)? " (agent-panel-item-title item) id))
        (require 'agent-shell-prompt-queue)
        (with-current-buffer session
          (agent-shell-prompt-steer (format "Stop task %s." id)))
        (setf (agent-panel-item-stop-asked item) t)
        (message "Asked the agent to stop %s" id)))))

(defun agent-panel-follow-ask ()
  "Start a question about this item in the session's input; send nothing."
  (interactive)
  (let ((item (agent-panel-follow--item-or-error)))
    (agent-shell-insert :text (format "About %s (id %s): " (agent-panel-item-title item)
                                      (agent-panel-follow--id item))
                        :shell-buffer (agent-panel-follow--session item))))

(defun agent-panel-follow-copy-id ()
  "Copy this item's id."
  (interactive)
  (let ((id (agent-panel-follow--id (agent-panel-follow--item-or-error))))
    (kill-new id)
    (message "Copied %s" id)))

(defun agent-panel-follow-open-raw ()
  "Open the file this buffer reads."
  (interactive)
  (if-let* ((file (or agent-panel-follow--source
                      (agent-panel-follow--find-source (agent-panel-follow--item-or-error)))))
      (find-file-other-window file)
    (user-error "It reads no file")))

(defun agent-panel-follow--row (session id)
  "Where tool call ID's row starts in SESSION's chat, or nil.
The second private read, guarded: agent-shell's `agent-shell-ui-state'
text property, whose `:qualified-id' holds the tool-call id."
  (with-current-buffer session
    (save-excursion
      (goto-char (point-min))
      (condition-case nil
          (when-let* ((m (text-property-search-forward
                          'agent-shell-ui-state id
                          (lambda (id state)
                            (and (consp state)
                                 (string-search id (format "%s" (map-elt state :qualified-id))))))))
            (prop-match-beginning m))
        (error nil)))))

(defun agent-panel-follow-jump ()
  "Go to this item's row in the session's chat."
  (interactive)
  (let* ((item (agent-panel-follow--item-or-error))
         (session (agent-panel-follow--session item))
         (pos (agent-panel-follow--row session (agent-panel-item-id item))))
    (agent-panel-follow--to-session session)
    (if pos (goto-char pos) (message "Its row is not in the chat"))))

(defun agent-panel-follow--to-session (session)
  "Select SESSION's window, or show SESSION here."
  (if-let* ((window (get-buffer-window session)))
      (select-window window)
    (switch-to-buffer session)))

(defun agent-panel-follow-quit ()
  "Up one level: back to the panel's list, on this item."
  (interactive)
  (let* ((item (agent-panel-follow--item-or-error))
         (session (agent-panel-item-session item)))
    (if (buffer-live-p session)
        (agent-panel-list-show session item)
      (quit-window))))

(provide 'agent-panel-follow)
;;; agent-panel-follow.el ends here
