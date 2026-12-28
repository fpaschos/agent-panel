;;; agent-panel-track.el --- The items of a session, from ACP events -*- lexical-binding: t; -*-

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

;; The model: one table per session buffer, keyed by tool-call id.  Every
;; tool call gets an entry; it is an item (shown) once classified as a
;; subagent, a shell or a long call.  Generic ACP (`kind', `status') is the
;; base; each agent's extras (agent-panel-claude.el, agent-panel-codex.el)
;; classify their own tools, find their files and own the ends ACP never
;; sends.  Nothing here touches agent-shell's state.

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'subr-x)

(cl-defstruct (agent-panel-item (:constructor agent-panel-item--make))
  "A tool call followed by the panel."
  id              ; tool-call id
  session         ; the session buffer
  agent           ; claude, codex or other
  kind            ; subagent, shell, long; nil while a candidate; ignored
  title
  started ended   ; `float-time's
  status          ; running, done, failed, stopped
  source          ; a file the live view reads, or nil
  parent          ; the tool call it runs inside, or nil
  (owner 'acp)    ; who tells its end: acp, poll or event
  task-id         ; the id a Stop names (agent id, shell id, thread id)
  command         ; a shell's command line
  output          ; streamed output chunks, newest first, for a shell with no file
  raw-kind        ; the ACP kind
  tool            ; the agent's own tool name (Claude's toolName)
  label           ; what it is, shown before its title (Explore, shell)
  alive-seen      ; non-nil once a shell's process was seen running
  permission      ; non-nil while it waits on a permission
  stop-asked      ; non-nil once a Stop was steered
  earlier         ; non-nil once a later prompt came: off the strip, kept in the list
  seen)           ; non-nil once its live buffer was opened

(defvar agent-panel-extras nil
  "Each agent's extras: an alist of AGENT (a symbol) to a plist of functions.
:update (ITEM TOOL-CALL META) runs for every agent, on every update of
  a known ITEM: it sets ITEM's `agent' when the update is its agent's,
  may set other fields, and may return a list of (TASK-ID . STATUS):
  this call ends its agent's items of that task, and is no item itself.
The others run for ITEM's own agent only:
:classify (ITEM TOOL-CALL META): a kind (subagent or shell) or nil,
  called while ITEM is a candidate; it may set ITEM's fields.
:poll (ITEM CONTEXT): ITEM's new status, or nil, for an item it owns;
  or (STATUS . TIME), TIME its end.
:source (ITEM): the file ITEM's live view reads, found late, or nil.
:record (ITEM RECORD): show RECORD, a parsed line of ITEM's source, in
  its live buffer (current).")

(defgroup agent-panel nil
  "Running subagents and shells of `agent-shell' sessions."
  :group 'tools)

(defcustom agent-panel-long-call-seconds 10
  "Seconds any other tool call runs before it is shown as a long call."
  :type 'natnum
  :group 'agent-panel)

(defconst agent-panel-never-kinds '("read" "edit" "delete" "move" "search")
  "ACP kinds that never get an item.")

(defvar-local agent-panel--items nil
  "This session's entries: a hash table of tool-call id to item.")

(defvar-local agent-panel--changed nil
  "Non-nil when the items changed since the strip was drawn.")

(defun agent-panel--now ()
  "The time now, a `float-time'."
  (float-time))

(defun agent-panel--cancel (timer)
  "Cancel TIMER, if one; nil, to store back."
  (when (timerp timer) (cancel-timer timer))
  nil)

(defun agent-panel--buffer-where (var value)
  "The live buffer whose local VAR is VALUE, or nil."
  (seq-find (lambda (b) (eq (buffer-local-value var b) value)) (buffer-list)))

(defun agent-panel--table ()
  "This session's table, made on first use."
  (or agent-panel--items
      (setq agent-panel--items (make-hash-table :test #'equal))))

(defun agent-panel--shown-p (item)
  "Non-nil when ITEM is shown: a subagent, a shell or a long call."
  (memq (agent-panel-item-kind item) '(subagent shell long)))

(defun agent-panel--candidate-p (item)
  "Non-nil while ITEM is an unclassified call still running: it may yet be shown."
  (and (null (agent-panel-item-kind item))
       (eq (agent-panel-item-status item) 'running)))

(defun agent-panel-items (&optional buffer all)
  "BUFFER's items (default the current one), oldest first.
With ALL, candidates and ignored entries too."
  (with-current-buffer (or buffer (current-buffer))
    (when agent-panel--items
      (sort (seq-filter (lambda (item) (or all (agent-panel--shown-p item)))
                        (hash-table-values agent-panel--items))
            (lambda (a b) (< (agent-panel-item-started a) (agent-panel-item-started b)))))))

(defun agent-panel--acp-status (status)
  "The item status for ACP STATUS."
  (pcase status
    ("completed" 'done)
    ("failed" 'failed)
    (_ 'running)))

(defun agent-panel--set-status (item status &optional when)
  "Set ITEM's STATUS, noting its end (WHEN, else now); non-nil if it changed.
Done after a Stop was asked is stopped."
  (when (and (eq status 'done) (agent-panel-item-stop-asked item))
    (setq status 'stopped))
  (unless (eq (agent-panel-item-status item) status)
    (setf (agent-panel-item-status item) status)
    (setf (agent-panel-item-ended item)
          (unless (eq status 'running) (or when (agent-panel--now))))
    (setq agent-panel--changed t)))

(defun agent-panel--title (tool-call)
  "A short title for TOOL-CALL."
  (let ((title (or (map-elt tool-call :description) (map-elt tool-call :title) "")))
    (string-trim (car (split-string title "\n")))))

(defun agent-panel--extras-call (key item &rest args)
  "Call KEY of ITEM's agent's extras on ITEM and ARGS; nil when it has none."
  (when-let* ((fn (plist-get (alist-get (agent-panel-item-agent item) agent-panel-extras) key)))
    (apply fn item args)))

(defun agent-panel--end-tasks (item ends)
  "ENDS, a list of (TASK-ID . STATUS) ITEM's call tells: end those tasks.
They are ITEM's agent's other items with that task id; ITEM is no item."
  (setf (agent-panel-item-kind item) 'ignored)
  (dolist (other (agent-panel-items))
    (dolist (end ends)
      (when (and (not (eq other item))
                 (eq (agent-panel-item-agent other) (agent-panel-item-agent item))
                 (equal (agent-panel-item-task-id other) (car end)))
        (agent-panel--set-status other (cdr end))))))

(defun agent-panel-track-update (id tool-call meta)
  "Track the update of tool call ID: TOOL-CALL and its META.
In the session buffer.  Return the item."
  (let* ((table (agent-panel--table))
         (item (or (gethash id table)
                   (puthash id (agent-panel-item--make
                                :id id :session (current-buffer) :agent 'other
                                :started (agent-panel--now) :status 'running)
                            table)))
         (status (map-elt tool-call :status)))
    (when-let* ((kind (map-elt tool-call :kind))) (setf (agent-panel-item-raw-kind item) kind))
    (setf (agent-panel-item-permission item) (map-elt tool-call :permission-request-id))
    (unless (eq (agent-panel-item-kind item) 'ignored)
      (let ((title (agent-panel--title tool-call)))
        (unless (string-empty-p title)
          (setf (agent-panel-item-title item) title)))
      ;; Tasks this call ends (Codex's "Complete subagent", Claude's TaskStop).
      (when-let* ((ends (seq-mapcat (lambda (entry)
                                      (when-let* ((fn (plist-get (cdr entry) :update)))
                                        (funcall fn item tool-call meta)))
                                    agent-panel-extras)))
        (agent-panel--end-tasks item ends))
      (cond
       ((eq (agent-panel-item-kind item) 'ignored))
       ((agent-panel-item-parent item) (setf (agent-panel-item-kind item) 'ignored))
       ((member (agent-panel-item-raw-kind item) agent-panel-never-kinds)
        (setf (agent-panel-item-kind item) 'ignored))
       ((null (agent-panel-item-kind item))
        (when-let* ((kind (agent-panel--extras-call :classify item tool-call meta)))
          (setf (agent-panel-item-kind item) kind)
          (setq agent-panel--changed t))))
      (when (eq (agent-panel-item-owner item) 'acp)
        (agent-panel--set-status item (agent-panel--acp-status status)))
      ;; A launch that failed fails the item, whoever owns its end.
      (when (equal status "failed")
        (agent-panel--set-status item 'failed)))
    item))

(defun agent-panel-track-promote ()
  "Show the candidates that ran `agent-panel-long-call-seconds' as items.
A command becomes a shell, any other call a long one."
  (let ((now (agent-panel--now)))
    (dolist (item (agent-panel-items nil t))
      (when (and (agent-panel--candidate-p item)
                 (not (agent-panel-item-permission item))
                 (>= (- now (agent-panel-item-started item)) agent-panel-long-call-seconds))
        (setf (agent-panel-item-kind item)
              (if (equal (agent-panel-item-raw-kind item) "execute") 'shell 'long))
        (setq agent-panel--changed t)))))

(defun agent-panel-track-candidates-p ()
  "Non-nil while a candidate runs: it may yet become a long call."
  (seq-some #'agent-panel--candidate-p (agent-panel-items nil t)))

(defun agent-panel-track-turn-complete ()
  "The turn ended: what only ACP could end is done."
  (dolist (item (agent-panel-items nil t))
    (when (and (eq (agent-panel-item-owner item) 'acp)
               (eq (agent-panel-item-status item) 'running))
      (agent-panel--set-status item 'done))))

(defcustom agent-panel-history 100
  "How many items a session's panel keeps; the oldest earlier ones go first."
  :type 'natnum
  :group 'agent-panel)

(defun agent-panel-track-prompt ()
  "Make the ended items earlier ones on a new prompt.
They leave the strip and stay in the list; ended calls that are no
items go; past `agent-panel-history' items, the oldest earlier ones go."
  (when agent-panel--items
    (maphash (lambda (id item)
               (cond ((eq (agent-panel-item-status item) 'running))
                     ((not (agent-panel--shown-p item)) (remhash id agent-panel--items))
                     ((not (agent-panel-item-earlier item))
                      (setf (agent-panel-item-earlier item) t)
                      (setq agent-panel--changed t))))
             agent-panel--items)
    (let* ((items (agent-panel-items))
           (extra (- (length items) agent-panel-history)))
      (when (> extra 0)
        (dolist (item (seq-take (seq-filter #'agent-panel-item-earlier items) extra))
          (remhash (agent-panel-item-id item) agent-panel--items))))))

(defun agent-panel-track-waiting ()
  "The running items whose end a poll tells."
  (seq-filter (lambda (item) (and (eq (agent-panel-item-owner item) 'poll)
                                  (eq (agent-panel-item-status item) 'running)
                                  (memq (agent-panel-item-kind item) '(subagent shell))))
              (agent-panel-items)))

(defun agent-panel-track-poll (context)
  "Ask the extras about each waiting item, with CONTEXT (a plist).
Non-nil if a status changed."
  (let (changed)
    (dolist (item (agent-panel-track-waiting))
      (when-let* ((status (agent-panel--extras-call :poll item context)))
        (when (if (consp status)
                  (agent-panel--set-status item (car status) (cdr status))
                (agent-panel--set-status item status))
          (setq changed t))))
    changed))

(defun agent-panel-streamed (item &optional since)
  "The output ACP streamed for ITEM, a string.
With SINCE, a cell of its chunk list, only the chunks that came after it."
  (let ((chunks (agent-panel-item-output item)) new)
    (while (and chunks (not (eq chunks since)))
      (push (car chunks) new)
      (setq chunks (cdr chunks)))
    (apply #'concat new)))

(defun agent-panel-item-elapsed (item &optional now)
  "ITEM's run time in seconds, up to its end or NOW."
  (- (or (agent-panel-item-ended item) now (agent-panel--now))
     (agent-panel-item-started item)))

(defun agent-panel-duration (seconds)
  "SECONDS as \"45s\", \"1m12s\" or \"1h3m\"."
  (let ((s (max 0 (floor seconds))))
    (cond ((< s 60) (format "%ds" s))
          ((< s 3600) (format "%dm%02ds" (/ s 60) (% s 60)))
          (t (format "%dh%dm" (/ s 3600) (/ (% s 3600) 60))))))

(defun agent-panel--read-json-line (line)
  "LINE parsed as JSON (symbol keys, lists), or nil when it isn't."
  (condition-case nil
      (json-parse-string line :object-type 'alist :array-type 'list
                         :null-object nil :false-object nil)
    (error nil)))

(defun agent-panel--file-size (file)
  "FILE's size in bytes, through a link, or nil."
  (file-attribute-size (file-attributes (file-truename file))))

(defun agent-panel--file-mtime (file)
  "When FILE was last written, through a link, a `float-time'; or nil."
  (when-let* ((attributes (file-attributes (file-truename file))))
    (float-time (file-attribute-modification-time attributes))))

(defun agent-panel--file-tail (file bytes)
  "The last BYTES of FILE, decoded, or nil when unreadable."
  (when-let* ((size (agent-panel--file-size file)))
    (with-temp-buffer
      (ignore-error file-error
        (insert-file-contents file nil (max 0 (- size bytes)) size)
        (buffer-string)))))

(provide 'agent-panel-track)
;;; agent-panel-track.el ends here
