;;; agent-panel-track.el --- The items of a session, from ACP events -*- lexical-binding: t; -*-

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
  (output "")     ; streamed output, for a shell with no file
  (acp-status "pending")
  raw-kind        ; the ACP kind
  tool            ; the agent's own tool name (Claude's toolName)
  label           ; what it is, shown before its title (Explore, shell)
  alive-seen      ; non-nil once a shell's process was seen running
  permission      ; non-nil while it waits on a permission
  stop-asked      ; non-nil once a Stop was steered
  earlier         ; non-nil once a later prompt came: off the strip, kept in the list
  seen)           ; non-nil once its live buffer was opened

(defvar agent-panel-extras nil
  "The agent extras, each a plist of functions, tried in order.
:classify (ITEM TOOL-CALL META): a kind (subagent or shell) or nil,
  called while ITEM is a candidate; it may set ITEM's fields.
:update (ITEM TOOL-CALL META): on every update of a known ITEM; it may
  set fields, and return a list of (ID . STATUS) for other items it ends.
:poll (ITEM CONTEXT): ITEM's new status, or nil, for an item it owns;
  or (STATUS . TIME), TIME its end.
:source (ITEM): the file ITEM's live view reads, found late, or nil.")

(defconst agent-panel-long-after 10
  "Seconds a tool call runs before it gets an item as a long call.")

(defconst agent-panel-never-kinds '("read" "edit" "delete" "move" "search")
  "ACP kinds that never get an item.")

(defvar-local agent-panel--items nil
  "This session's entries: a hash table of tool-call id to item.")

(defvar-local agent-panel--changed nil
  "Non-nil when the items changed since the strip was drawn.")

(defun agent-panel--now ()
  "The time now, a `float-time'."
  (float-time))

(defun agent-panel--table ()
  "This session's table, made on first use."
  (or agent-panel--items
      (setq agent-panel--items (make-hash-table :test #'equal))))

(defun agent-panel-items (&optional buffer all)
  "BUFFER's items (default the current one), oldest first.
With ALL, candidates and ignored entries too."
  (with-current-buffer (or buffer (current-buffer))
    (let (items)
      (when agent-panel--items
        (maphash (lambda (_ item)
                   (when (or all (memq (agent-panel-item-kind item) '(subagent shell long)))
                     (push item items)))
                 agent-panel--items))
      (sort items (lambda (a b) (< (agent-panel-item-started a) (agent-panel-item-started b)))))))

(defun agent-panel--acp-status (status)
  "The item status for ACP STATUS."
  (pcase status
    ("completed" 'done)
    ("failed" 'failed)
    (_ 'running)))

(defun agent-panel--set-status (item status &optional when)
  "Set ITEM's STATUS, noting its end (WHEN, else now); non-nil if it changed."
  (unless (eq (agent-panel-item-status item) status)
    (when (and (eq status 'done) (agent-panel-item-stop-asked item))
      (setq status 'stopped))
    (setf (agent-panel-item-status item) status)
    (setf (agent-panel-item-ended item)
          (unless (eq status 'running) (or when (agent-panel--now))))
    (setq agent-panel--changed t)))

(defun agent-panel--title (tool-call)
  "A short title for TOOL-CALL."
  (let ((title (or (map-elt tool-call :description) (map-elt tool-call :title) "")))
    (string-trim (car (split-string title "\n")))))

(defun agent-panel--extras-call (key &rest args)
  "The first non-nil value of the extras' KEY function on ARGS."
  (seq-some (lambda (extras)
              (when-let* ((fn (plist-get extras key))) (apply fn args)))
            agent-panel-extras))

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
    (when status (setf (agent-panel-item-acp-status item) status))
    (when-let* ((kind (map-elt tool-call :kind))) (setf (agent-panel-item-raw-kind item) kind))
    (setf (agent-panel-item-permission item) (map-elt tool-call :permission-request-id))
    (unless (eq (agent-panel-item-kind item) 'ignored)
      (let ((title (agent-panel--title tool-call)))
        (unless (string-empty-p title)
          (setf (agent-panel-item-title item) title)))
      ;; Other items this update ends (Codex's "Complete subagent").
      (dolist (end (seq-mapcat (lambda (extras)
                                 (when-let* ((fn (plist-get extras :update)))
                                   (funcall fn item tool-call meta)))
                               agent-panel-extras))
        (when-let* ((other (gethash (car end) table)))
          (agent-panel--set-status other (cdr end))))
      (cond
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
  "Make items of the candidates running for `agent-panel-long-after' seconds.
A command becomes a shell, any other call a long one.  Non-nil if any."
  (let ((now (agent-panel--now)) promoted)
    (dolist (item (agent-panel-items nil t))
      (when (and (null (agent-panel-item-kind item))
                 (eq (agent-panel-item-status item) 'running)
                 (not (agent-panel-item-permission item))
                 (>= (- now (agent-panel-item-started item)) agent-panel-long-after))
        (setf (agent-panel-item-kind item)
              (if (equal (agent-panel-item-raw-kind item) "execute") 'shell 'long))
        (setq promoted t agent-panel--changed t)))
    promoted))

(defun agent-panel-track-candidates-p ()
  "Non-nil while a candidate runs: it may yet become a long call."
  (seq-some (lambda (item) (and (null (agent-panel-item-kind item))
                                (eq (agent-panel-item-status item) 'running)))
            (agent-panel-items nil t)))

(defun agent-panel-track-turn-complete ()
  "The turn ended: what only ACP could end is done."
  (dolist (item (agent-panel-items nil t))
    (when (and (eq (agent-panel-item-owner item) 'acp)
               (eq (agent-panel-item-status item) 'running))
      (agent-panel--set-status item 'done))))

(defconst agent-panel-history 100
  "How many items a session keeps, the oldest earlier ones dropped first.")

(defun agent-panel-track-prompt ()
  "A new prompt: the ended items become earlier ones, off the strip, kept
in the list; past `agent-panel-history' items, the oldest earlier ones go."
  (when agent-panel--items
    (maphash (lambda (_ item)
               (unless (or (eq (agent-panel-item-status item) 'running)
                           (agent-panel-item-earlier item))
                 (setf (agent-panel-item-earlier item) t)
                 (setq agent-panel--changed t)))
             agent-panel--items)
    ;; Candidates and ignored calls that ended are no use any more.
    (maphash (lambda (id item)
               (unless (or (memq (agent-panel-item-kind item) '(subagent shell long))
                           (eq (agent-panel-item-status item) 'running))
                 (remhash id agent-panel--items)))
             agent-panel--items)
    (let ((earlier (seq-filter #'agent-panel-item-earlier (agent-panel-items))))
      (dolist (item (seq-take earlier (max 0 (- (length (agent-panel-items)) agent-panel-history))))
        (remhash (agent-panel-item-id item) agent-panel--items)))))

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

(defun agent-panel--file-tail (file bytes)
  "The last BYTES of FILE, decoded, or nil when unreadable."
  (when-let* ((size (file-attribute-size (file-attributes file))))
    (with-temp-buffer
      (ignore-errors
        (insert-file-contents file nil (max 0 (- size bytes)) size)
        (buffer-string)))))

(provide 'agent-panel-track)
;;; agent-panel-track.el ends here
