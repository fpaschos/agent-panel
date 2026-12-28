;;; agent-panel.el --- Running subagents and shells under the agent-shell input -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Fotis Paschos

;; Author: Fotis Paschos <https://github.com/fpaschos>
;; URL: https://github.com/fpaschos/agent-panel
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (agent-shell "1.0.8"))
;; Keywords: tools, convenience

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

;; With `agent-panel-mode' on, a one-line strip under each agent-shell
;; session's input shows its running subagents and background shells, and
;; `C-c C-j' opens a panel beside it: their list, then per item a
;; read-only live buffer of its work (agent-panel-follow.el); `q' goes back
;; up.  Loading the package changes nothing until the mode is on.
;;
;;   (with-eval-after-load 'agent-shell (agent-panel-mode 1))
;;
;; It only looks: it subscribes to agent-shell's events
;; (`agent-shell-subscribe-to'), declares no client capability, adds
;; nothing to `agent-shell-incoming-notification-functions', and changes
;; nothing that agent-shell draws; the mode adds one key to its map.  Two
;; private reads, both guarded: the adapter's process, for the ps scan that
;; tells a background shell's end, and a tool call's row in the chat, for
;; `j'.  See `agent-panel-split-function' and `agent-panel-key-hint' to fit
;; it to a setup.

;;; Code:

(require 'agent-panel-track)
(require 'agent-panel-claude)
(require 'agent-panel-codex)
(require 'agent-panel-follow)

(require 'agent-shell)

(declare-function agent-shell-unsubscribe "agent-shell")
(defvar agent-shell--state)
(defvar agent-shell-mode-map)

(defface agent-panel-running '((t :inherit warning))
  "The dot of a running item."
  :group 'agent-panel)

(defface agent-panel-done '((t :inherit success))
  "The mark of a finished item."
  :group 'agent-panel)

(defface agent-panel-failed '((t :inherit error))
  "The mark of a failed item."
  :group 'agent-panel)

(defface agent-panel-dim '((t :inherit shadow))
  "The strip's text."
  :group 'agent-panel)

(defcustom agent-panel-done-seconds 10
  "Seconds a finished item stays on the strip."
  :type 'natnum
  :group 'agent-panel)

(defcustom agent-panel-key-hint "C-c C-j"
  "The key the mode line names after its count, or nil for none.
Set it to the key you open the panel with, as \"SPC m p\"."
  :type '(choice (const :tag "None" nil) string)
  :group 'agent-panel)

(defconst agent-panel--mode-line-entry '(:eval (agent-panel--mode-line))
  "What a session's `mode-line-misc-info' gets.")

(defconst agent-panel-poll-every '(3 10 30)
  "Seconds between polls for the ends ACP never sends.
Slower while nothing changes.")

(defvar-local agent-panel--token nil "This session's subscription.")
(defvar-local agent-panel--overlay nil "The strip's overlay.")
(defvar-local agent-panel--tick nil "The timer redrawing the strip each second.")
(defvar-local agent-panel--poll nil "The timer of the next poll.")
(defvar-local agent-panel--poll-step 0 "How many polls in a row changed nothing.")
(defvar-local agent-panel--ps nil "The ps process of a poll, running.")
(defvar-local agent-panel--sizes nil "The waiting items' file sizes at the last poll.")
(defvar-local agent-panel-list--session nil "In a panel list: the session it shows.")

;; ====== THE STRIP ======

(defun agent-panel--mark (item)
  "ITEM's mark: a dot, a tick, a cross."
  (pcase (agent-panel-item-status item)
    ('running (propertize "●" 'face 'agent-panel-running))
    ('failed (propertize "✗" 'face 'agent-panel-failed))
    ('stopped (propertize "■" 'face 'agent-panel-dim))
    (_ (propertize "✓" 'face 'agent-panel-done))))

(defun agent-panel-item-label-or-kind (item)
  "What ITEM is, in a word: its label, else its kind."
  (or (agent-panel-item-label item)
      (pcase (agent-panel-item-kind item)
        ('subagent "agent") ('shell "shell")
        (_ (or (agent-panel-item-tool item) (agent-panel-item-raw-kind item) "tool")))))

(defun agent-panel--strip-items (items now)
  "The ITEMS the strip shows at NOW.
Failed ones not opened, running ones, and the ended ones for
`agent-panel-done-seconds' seconds."
  (seq-filter (lambda (item)
                (pcase (and (not (agent-panel-item-earlier item)) (agent-panel-item-status item))
                  ('nil nil)
                  ('running t)
                  ('failed (not (agent-panel-item-seen item)))
                  (_ (< (- now (agent-panel-item-ended item)) agent-panel-done-seconds))))
              items))

(defun agent-panel--entry (item now)
  "ITEM on the strip, at NOW."
  (concat (agent-panel--mark item) " "
          (propertize (concat (agent-panel-item-label-or-kind item) " · "
                              (truncate-string-to-width (or (agent-panel-item-title item) "") 40 nil nil "…"))
                      'face 'agent-panel-dim)
          (if (eq (agent-panel-item-status item) 'running)
              (propertize (concat " " (agent-panel-duration (agent-panel-item-elapsed item now)))
                          'face 'agent-panel-dim)
            "")))

(defun agent-panel--count (n one)
  "N things called ONE, as \"2 agents\"."
  (format "%d %s%s" n one (if (= n 1) "" "s")))

(defun agent-panel-strip (items width &optional now)
  "The strip's text for ITEMS in WIDTH columns at NOW, or nil when empty.
Each item by name while they fit; else counts, a failed one still by name."
  (let* ((now (or now (agent-panel--now)))
         (shown (agent-panel--strip-items items now))
         (failed (seq-filter (lambda (i) (eq (agent-panel-item-status i) 'failed)) shown))
         (others (seq-remove (lambda (i) (eq (agent-panel-item-status i) 'failed)) shown))
         (sep "   "))
    (when shown
      (let ((full (mapconcat (lambda (i) (agent-panel--entry i now)) (append failed others) sep)))
        (if (<= (string-width full) width)
            full
          (let* ((running (seq-filter (lambda (i) (eq (agent-panel-item-status i) 'running)) others))
                 (agents (seq-count (lambda (i) (eq (agent-panel-item-kind i) 'subagent)) running))
                 (shells (seq-count (lambda (i) (eq (agent-panel-item-kind i) 'shell)) running))
                 (calls (- (length running) agents shells))
                 (ended (- (length others) (length running)))
                 (counts (string-join
                          (delq nil (list (and (> agents 0) (agent-panel--count agents "agent"))
                                          (and (> shells 0) (agent-panel--count shells "shell"))
                                          (and (> calls 0) (agent-panel--count calls "call"))))
                          " · ")))
            (truncate-string-to-width
             (string-join
              (delq nil (append (mapcar (lambda (i) (agent-panel--entry i now)) failed)
                                (list (and running (concat (propertize "●" 'face 'agent-panel-running)
                                                           " " (propertize counts 'face 'agent-panel-dim)))
                                      (and (> ended 0) (concat (propertize "✓" 'face 'agent-panel-done)
                                                               " " (propertize (format "%d done" ended)
                                                                               'face 'agent-panel-dim))))))
              (propertize " · " 'face 'agent-panel-dim))
             width nil nil "…")))))))

(defun agent-panel--width ()
  "The width of the session's window, or 80."
  (let ((window (get-buffer-window (current-buffer) t)))
    (max 20 (- (if window (window-max-chars-per-line window) 80) 4))))

(defun agent-panel--draw ()
  "Draw the strip under the input, or take it away."
  (let ((text (agent-panel-strip (agent-panel-items) (agent-panel--width))))
    (if (not text)
        (when (overlayp agent-panel--overlay)
          (delete-overlay agent-panel--overlay)
          (setq agent-panel--overlay nil))
      (unless (and (overlayp agent-panel--overlay) (overlay-buffer agent-panel--overlay))
        ;; Empty, both ends advancing: it stays at the end, after the input.
        (setq agent-panel--overlay (make-overlay (point-max) (point-max) nil t t))
        (overlay-put agent-panel--overlay 'agent-panel t)
        (overlay-put agent-panel--overlay 'priority 100))
      (unless (= (overlay-start agent-panel--overlay) (point-max))
        (move-overlay agent-panel--overlay (point-max) (point-max)))
      ;; The cursor on the space: on the input's line, not after the strip
      ;; (Emacs draws none on an overlay string's newline).
      (let ((string (concat (propertize " " 'cursor t) "\n  " text)))
        (unless (equal (overlay-get agent-panel--overlay 'after-string) string)
          (overlay-put agent-panel--overlay 'after-string string))))
    (setq agent-panel--changed nil)
    (force-mode-line-update)
    (agent-panel-follow-refresh-headers (current-buffer))
    (agent-panel-list-refresh (current-buffer))))

(defun agent-panel--mode-line ()
  "The mode line's \"● N\" and `agent-panel-key-hint' while N items run."
  (let ((n (seq-count (lambda (i) (eq (agent-panel-item-status i) 'running)) (agent-panel-items))))
    (when (> n 0)
      (concat (propertize (concat (format "● %d" n)
                                  (and agent-panel-key-hint (concat " " agent-panel-key-hint)))
                          'face 'agent-panel-running
                          'help-echo "Running subagents and shells: `agent-panel-open' shows them")
              " "))))

;; ====== TIMERS ======

(defun agent-panel--needs-tick-p ()
  "Non-nil while the strip has a time to count or a candidate runs.
A failed item stays shown until opened, with no time: no tick for it."
  (or (seq-some (lambda (i) (not (eq (agent-panel-item-status i) 'failed)))
                (agent-panel--strip-items (agent-panel-items) (agent-panel--now)))
      (agent-panel-track-candidates-p)))

(defun agent-panel--tick (buffer)
  "Each second in BUFFER: promote long calls, redraw, stop when idle."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (agent-panel-track-promote)
      (agent-panel--draw)
      (unless (agent-panel--needs-tick-p)
        (agent-panel--stop-tick)))))

(defun agent-panel--stop-tick ()
  "Stop the strip's timer."
  (setq agent-panel--tick (agent-panel--cancel agent-panel--tick)))

(defun agent-panel--redraw ()
  "The items changed: redraw, run the timers they need."
  (agent-panel--draw)
  (when (and (null agent-panel--tick) (agent-panel--needs-tick-p))
    (setq agent-panel--tick (run-at-time 1 1 #'agent-panel--tick (current-buffer))))
  (agent-panel--schedule-poll))

(defun agent-panel--schedule-poll (&optional reset)
  "Poll later, if an item waits on a poll; RESET starts again at 3 s."
  (when reset (setq agent-panel--poll-step 0))
  (cond ((not (agent-panel-track-waiting))
         (agent-panel--stop-poll))
        ((or reset (null agent-panel--poll))
         (agent-panel--cancel agent-panel--poll)
         (setq agent-panel--poll
               (run-at-time (nth (min agent-panel--poll-step (1- (length agent-panel-poll-every)))
                                 agent-panel-poll-every)
                            nil #'agent-panel--poll (current-buffer))))))

(defun agent-panel--stop-poll ()
  "Stop polling."
  (setq agent-panel--poll (agent-panel--cancel agent-panel--poll)))

(defun agent-panel--adapter-pid ()
  "The pid of the session's adapter process, or nil.
The one private read (agent-shell has no public accessor)."
  (when-let* (((boundp 'agent-shell--state))
              (process (ignore-error cl-no-applicable-method
                         (map-elt (map-elt agent-shell--state :client) :process)))
              ((processp process))
              ((process-live-p process)))
    (process-id process)))

(defun agent-panel--ps-under (text pid)
  "The command lines of the processes under PID, from ps's TEXT."
  (let ((children (make-hash-table)) (args (make-hash-table)) under)
    (dolist (line (split-string text "\n" t))
      (when (string-match "\\`\\s-*\\([0-9]+\\)\\s-+\\([0-9]+\\)\\s-+\\(.*\\)\\'" line)
        (let ((p (string-to-number (match-string 1 line))))
          (push p (gethash (string-to-number (match-string 2 line)) children))
          (puthash p (match-string 3 line) args))))
    (let ((queue (gethash pid children)) seen)
      (while queue
        (let ((p (pop queue)))
          (unless (memq p seen)
            (push p seen)
            (push (gethash p args) under)
            (setq queue (append (gethash p children) queue))))))
    under))

(defun agent-panel--poll-with (buffer context)
  "Poll BUFFER's waiting items with CONTEXT; schedule the next."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq agent-panel--poll nil)
      (let ((changed (agent-panel-track-poll context))
            (sizes (agent-panel--source-sizes)))
        ;; Output still coming is a change too: keep looking often.
        (if (or changed (not (equal sizes agent-panel--sizes)))
            (setq agent-panel--poll-step 0)
          (cl-incf agent-panel--poll-step))
        (setq agent-panel--sizes sizes)
        (if changed (agent-panel--redraw) (agent-panel--schedule-poll))))))

(defun agent-panel--source-sizes ()
  "The sizes of the waiting items' files, a list."
  (mapcar (lambda (item)
            (when-let* ((file (agent-panel-item-source item)))
              (agent-panel--file-size file)))
          (agent-panel-track-waiting)))

(defun agent-panel--poll (buffer)
  "Look for the ends ACP never sends in BUFFER: files, then processes."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((pid (agent-panel--adapter-pid)))
        (if (not (and pid (seq-some (lambda (i) (eq (agent-panel-item-kind i) 'shell))
                                    (agent-panel-track-waiting))))
            (agent-panel--poll-with buffer nil)
          (unless (process-live-p agent-panel--ps)
            (let ((out (generate-new-buffer " *agent-panel-ps*"))
                  (default-directory temporary-file-directory))
              (setq agent-panel--ps
                    (make-process
                     :name "agent-panel-ps" :buffer out :noquery t :connection-type 'pipe
                     :command '("ps" "-A" "-o" "pid=" "-o" "ppid=" "-o" "command=")
                     :sentinel
                     (lambda (process _event)
                       (unless (process-live-p process)
                         (let ((text (with-current-buffer out (buffer-string))))
                           (kill-buffer out)
                           (agent-panel--poll-with
                            buffer (list :ps t :under (agent-panel--ps-under text pid)))))))))))))))

;; ====== EVENTS ======

(defun agent-panel--on-event (event)
  "Track agent-shell's EVENT in its session buffer."
  (let ((data (map-elt event :data)))
    (pcase (map-elt event :event)
      ('tool-call-update
       (let ((item (agent-panel-track-update (map-elt data :tool-call-id)
                                             (map-elt data :tool-call)
                                             (map-elt data :meta))))
         (when (and agent-panel--changed (eq (agent-panel-item-owner item) 'poll))
           (agent-panel--schedule-poll t))
         ;; A new candidate needs the timer too: it may become a long call.
         (when (or agent-panel--changed
                   (and (null agent-panel--tick) (agent-panel-track-candidates-p)))
           (agent-panel--redraw))
         (agent-panel-follow-notify item)))
      ('turn-complete
       (agent-panel-track-turn-complete)
       (when agent-panel--changed (agent-panel--redraw)))
      ('input-submitted
       (agent-panel-track-prompt)
       (when agent-panel--changed (agent-panel--redraw)))
      ('clean-up (agent-panel--clean-up)))))

(defun agent-panel--clean-up ()
  "Drop this session's items, stop its timers and its live buffers."
  (agent-panel--stop-tick)
  (agent-panel--stop-poll)
  (when (process-live-p agent-panel--ps) (delete-process agent-panel--ps))
  (when (overlayp agent-panel--overlay) (delete-overlay agent-panel--overlay))
  (agent-panel-follow-session-gone (current-buffer))
  (when agent-panel--token
    (condition-case nil (agent-shell-unsubscribe :subscription agent-panel--token) (error nil)))
  (setq agent-panel--items nil agent-panel--overlay nil agent-panel--token nil))

(defun agent-panel--install ()
  "Follow this `agent-shell' session."
  (unless agent-panel--token
    (setq agent-panel--token
          (agent-shell-subscribe-to :shell-buffer (current-buffer) :on-event #'agent-panel--on-event))
    (setq-local mode-line-misc-info (cons agent-panel--mode-line-entry mode-line-misc-info))
    (add-hook 'kill-buffer-hook #'agent-panel--clean-up nil t)))

(defun agent-panel--uninstall ()
  "Stop following this `agent-shell' session."
  (agent-panel--clean-up)
  (setq-local mode-line-misc-info (remove agent-panel--mode-line-entry mode-line-misc-info))
  (remove-hook 'kill-buffer-hook #'agent-panel--clean-up t))

(defun agent-panel--session ()
  "The session of the current buffer: itself, or a panel buffer's."
  (cond ((derived-mode-p 'agent-shell-mode) (current-buffer))
        (agent-panel-follow--item (agent-panel-item-session agent-panel-follow--item))
        (agent-panel-list--session)
        (t (user-error "Not in an agent-shell session"))))

;; ====== THE PANEL: A LIST, THEN AN ITEM ======

;; One window beside the session.  Level 1 lists the session's items; RET
;; opens one there (level 2, its live buffer).  `q' goes up a level: the
;; item back to the list, the list closes the window, back at the agent.

(defconst agent-panel-list-hint "RET open · s stop · a ask · / filter · q close · ? keys"
  "The keys shown at the right of the list's header line.")

(defconst agent-panel-list-keys
  "RET  open its live view       n/p  next/previous line
s    stop it (asks y/n)       a    ask about it in the session
c    copy its id              o    open the file it reads
/    filter, previewing       q    close the panel"
  "Every key of the panel's list, as `?' shows them.")

(defun agent-panel-list-help ()
  "Show every key of the panel's list."
  (interactive)
  (message "%s" agent-panel-list-keys))

(defun agent-panel-list--header ()
  "The list's header line: its session, and its keys."
  (concat " " (propertize "Agent panel" 'face 'bold) " · "
          (if (buffer-live-p agent-panel-list--session) (buffer-name agent-panel-list--session) "session gone")
          ;; Two spaces at least: the align collapses when the title is wider.
          "  " (propertize " " 'display `(space :align-to (- right ,(string-width agent-panel-list-hint) 1)))
          (propertize agent-panel-list-hint 'face 'shadow)))

(defvar-keymap agent-panel-list-mode-map
  :doc "Keys of the panel's list."
  "RET" #'agent-panel-list-open
  "n" #'next-line
  "p" #'previous-line
  "s" #'agent-panel-follow-stop-item
  "a" #'agent-panel-follow-ask
  "c" #'agent-panel-follow-copy-id
  "o" #'agent-panel-follow-open-raw
  "/" #'agent-panel-pick
  "q" #'agent-panel-list-quit
  "?" #'agent-panel-list-help)

(define-derived-mode agent-panel-list-mode special-mode "Agent-Panel-List"
  "The panel's list of a session's subagents and shells.
\\{agent-panel-list-mode-map}"
  (setq-local header-line-format '(:eval (agent-panel-list--header)))
  (setq-local truncate-lines t)
  (hl-line-mode 1)
  (agent-panel-follow-evil-keys agent-panel-list-mode-map))


(defun agent-panel-list--buffer (session)
  "SESSION's list buffer, made when it has none."
  (or (agent-panel--buffer-where 'agent-panel-list--session session)
      (with-current-buffer (generate-new-buffer (format "*agent-panel: %s*" (buffer-name session)))
        (agent-panel-list-mode)
        (setq agent-panel-list--session session)
        (current-buffer))))

(defun agent-panel-list--render (&optional item)
  "Draw the list again, the cursor on ITEM, else on the item it was on."
  (let* ((item (or item (get-text-property (point) 'agent-panel-item)))
         (items (and (buffer-live-p agent-panel-list--session)
                     (agent-panel-items agent-panel-list--session)))
         (inhibit-read-only t)
         (column (current-column)))
    (erase-buffer)
    (if (not items)
        (insert (propertize "  Nothing has run in this session yet.\n" 'face 'shadow))
      ;; This prompt's items, oldest first; then the earlier ones, newest
      ;; first, dimmed.
      (let ((add (lambda (i &rest props)
                   (insert (apply #'propertize (concat (agent-panel--line i) "\n")
                                  'agent-panel-item i props)))))
        (dolist (i (seq-remove #'agent-panel-item-earlier items))
          (funcall add i))
        (when-let* ((earlier (reverse (seq-filter #'agent-panel-item-earlier items))))
          (insert (propertize " ── earlier ──\n" 'face 'shadow))
          (dolist (i earlier)
            (funcall add i 'face 'shadow)))))
    (goto-char (point-min))
    (when-let* ((match (and item (text-property-search-forward 'agent-panel-item item #'eq))))
      (goto-char (prop-match-beginning match)))
    (move-to-column column)
    (dolist (window (get-buffer-window-list (current-buffer) nil t))
      (set-window-point window (point)))))

(defun agent-panel-list-refresh (session)
  "Draw SESSION's list again, if it is shown."
  (when-let* ((buffer (agent-panel--buffer-where 'agent-panel-list--session session))
              ((get-buffer-window buffer t)))
    (with-current-buffer buffer (agent-panel-list--render))))

(defun agent-panel-list-show (session &optional item)
  "Show SESSION's list in the panel window, select it, the cursor on ITEM."
  (let* ((buffer (agent-panel-list--buffer session))
         (window (agent-panel-follow--display buffer session)))
    (with-current-buffer buffer (agent-panel-list--render item))
    (select-window window)))

;;;###autoload
(defun agent-panel-open ()
  "Open the panel beside this session: the list of its subagents and shells."
  (interactive)
  (agent-panel-list-show (agent-panel--session)))

(defun agent-panel-list-open ()
  "Open the item at point in the panel: its live buffer."
  (interactive)
  (agent-panel-follow-open (agent-panel-follow--item-or-error)))

(defun agent-panel-list-quit ()
  "Close the panel and go back to the agent."
  (interactive)
  (let ((session agent-panel-list--session)
        (window (selected-window)))
    (when (and (window-live-p window) (not (one-window-p)))
      (delete-window window))
    (when (buffer-live-p session)
      (agent-panel-follow--to-session session))))

(defun agent-panel--line (item)
  "ITEM as a line of the list and the filter."
  (format " %s %-8s %-16s %-44s %7s  %s"
          (agent-panel--mark item)
          (agent-panel-item-kind item)
          (truncate-string-to-width (agent-panel-item-label-or-kind item) 16)
          (truncate-string-to-width (or (agent-panel-item-title item) "") 44 nil nil "…")
          (agent-panel-duration (agent-panel-item-elapsed item))
          (agent-panel-item-status item)))

(declare-function consult--read "ext:consult")

(defun agent-panel-pick ()
  "Filter the session's items by typing; moving previews one in the panel.
RET opens it; quitting leaves the list as it was.  The live buffers made
only for a preview go when it ends."
  (interactive)
  (let* ((session (agent-panel--session))
         (items (reverse (agent-panel-items session)))
         (table (mapcar (lambda (i) (cons (agent-panel--line i) i)) items))
         (window (selected-window))
         (shown (window-buffer window))
         made item)
    (unless items (user-error "Nothing has run in this session yet"))
    (unwind-protect
        (let ((choice (if (require 'consult nil t)
                          (consult--read table :prompt "Agent panel: " :sort nil :require-match t
                                         :state (lambda (action cand)
                                                  (when-let* (((eq action 'preview))
                                                              (i (cdr (assoc cand table)))
                                                              ((window-live-p window)))
                                                    (set-window-buffer
                                                     window
                                                     (or (agent-panel-follow--buffer i)
                                                         (car (push (agent-panel-follow--buffer i t) made)))))))
                        (completing-read "Agent panel: " table nil t))))
          (setq item (cdr (assoc choice table))))
      ;; Quit or done: the window shows what it showed, then the choice.
      (when (and (window-live-p window) (buffer-live-p shown))
        (set-window-buffer window shown))
      (dolist (buffer made)
        (unless (and item (eq buffer (agent-panel-follow--buffer item)))
          (kill-buffer buffer))))
    (when item (agent-panel-follow-open item))))

;; ====== THE MODE ======

(defun agent-panel--setup (on)
  "Follow every `agent-shell' session when ON, else none.
ON also binds `agent-panel-open' in `agent-shell-mode-map'."
  (define-key agent-shell-mode-map (kbd "C-c C-j") (and on #'agent-panel-open))
  (if on
      (add-hook 'agent-shell-mode-hook #'agent-panel--install)
    (remove-hook 'agent-shell-mode-hook #'agent-panel--install))
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'agent-shell-mode)
        (if on (agent-panel--install) (agent-panel--uninstall))))))

;;;###autoload
(define-minor-mode agent-panel-mode
  "Show what `agent-shell' sessions run in the background.
On, each session gets a strip under its input with its running
subagents and shells, and \\<agent-shell-mode-map>\\[agent-panel-open] opens their panel beside it."
  :global t
  :group 'agent-panel
  (agent-panel--setup agent-panel-mode))

(provide 'agent-panel)
;;; agent-panel.el ends here
