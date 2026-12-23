;;; agent-panel-follow.el --- The live buffer of a subagent or shell -*- lexical-binding: t; -*-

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

(declare-function agent-shell-prompt-steer "agent-shell-prompt-queue")
(declare-function agent-shell-insert "agent-shell")
(declare-function ffap-file-at-point "ffap")
(require 'json)
(declare-function agent-panel-item-label-or-kind "agent-panel")
(declare-function agent-panel-list-show "agent-panel")
(declare-function +my/tiling-split "tiling")
(defvar +my/focus-new-windows)

(defvar-local agent-panel-follow--item nil "The item this buffer shows.")
(defvar-local agent-panel-follow--offset 0 "Bytes of the source read so far.")
(defvar-local agent-panel-follow--partial "" "An incomplete last line, read again.")
(defvar-local agent-panel-follow--follow t "Non-nil while it follows new output.")
(defvar-local agent-panel-follow--timer nil "The tailing timer.")
(defvar-local agent-panel-follow--last-output nil "When output last came, a `float-time'.")
(defvar-local agent-panel-follow--started nil "Non-nil once a Codex child's own records began.")
(defvar-local agent-panel-follow--source nil "The file read.")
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
                 (while (and (not (eobp)) (seq-some (lambda (o) (overlay-get o 'agent-panel-body))
                                                    (overlays-at (point))))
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

(defun agent-panel-follow--summary (input)
  "A tool's INPUT in one line."
  (let ((s (cond ((stringp input) input)
                 ((consp input)
                  (or (seq-some (lambda (k) (let ((v (map-elt input k))) (and (stringp v) v)))
                                '(command description file_path pattern path query url prompt cmd))
                      (json-encode input)))
                 (t ""))))
    (truncate-string-to-width (replace-regexp-in-string "[ \t\n]+" " " s) 160 nil nil "…")))

(defun agent-panel-follow--claude-record (record)
  "Show a line of a Claude subagent's transcript, RECORD."
  (let ((content (map-nested-elt record '(message content))))
    (pcase (map-elt record 'type)
      ("user"
       (if (stringp content)
           (if (= (buffer-size) 0)
               (agent-panel-follow--entry "prompt" content)
             (unless (string-prefix-p "<" content)
               (agent-panel-follow--insert (concat content "\n"))))
         (dolist (part content)
           (pcase (map-elt part 'type)
             ("tool_result"
              (agent-panel-follow--result (map-elt part 'tool_use_id)
                                          (agent-panel-follow--text (map-elt part 'content))))
             ("text"
              (let ((text (map-elt part 'text)))
                (cond ((string-prefix-p "<" text))
                      ((= (buffer-size) 0) (agent-panel-follow--entry "prompt" text))
                      (t (agent-panel-follow--insert (concat text "\n"))))))))))
      ("assistant"
       (dolist (part (if (listp content) content))
         (pcase (map-elt part 'type)
           ("text" (agent-panel-follow--insert (concat (string-trim (map-elt part 'text)) "\n\n")))
           ("tool_use"
            (agent-panel-follow--entry
             (concat (map-elt part 'name) "  " (agent-panel-follow--summary (map-elt part 'input)))
             nil (map-elt part 'id)))))))))

(defun agent-panel-follow--codex-record (record thread)
  "Show a line of a Codex rollout, RECORD, once THREAD's own work began."
  (let ((payload (map-elt record 'payload)))
    (if (not agent-panel-follow--started)
        (when (and (equal (map-elt payload 'type) "thread_settings_applied")
                   (equal (map-elt payload 'thread_id) thread))
          (setq agent-panel-follow--started t))
      (pcase (map-elt payload 'type)
        ("agent_message"
         (agent-panel-follow--entry "prompt" (agent-panel-follow--text (map-elt payload 'content))))
        ("message"
         (when (equal (map-elt payload 'role) "assistant")
           (agent-panel-follow--insert
            (concat (string-trim (agent-panel-follow--text (map-elt payload 'content))) "\n\n"))))
        ((or "custom_tool_call" "function_call")
         (agent-panel-follow--entry
          (concat (map-elt payload 'name) "  "
                  (agent-panel-follow--summary (or (map-elt payload 'input) (map-elt payload 'arguments))))
          nil (map-elt payload 'call_id)))
        ((or "custom_tool_call_output" "function_call_output")
         (let ((out (map-elt payload 'output)))
           (agent-panel-follow--result (map-elt payload 'call_id)
                                       (if (stringp out) out (agent-panel-follow--text out)))))
        ("task_complete"
         (agent-panel-follow--insert "— task complete —\n" '(face shadow)))))))

(defun agent-panel-follow--line (line)
  "Show LINE of the source, by the item's kind; skip what can't be read."
  (let ((item agent-panel-follow--item))
    (condition-case nil
        (if (eq (agent-panel-item-kind item) 'subagent)
            (when-let* ((record (agent-panel--read-json-line line)))
              (if (eq (agent-panel-item-agent item) 'codex)
                  (agent-panel-follow--codex-record record (agent-panel-item-task-id item))
                (agent-panel-follow--claude-record record)))
          (agent-panel-follow--insert (concat (ansi-color-apply line) "\n")))
      (error nil))))

(defun agent-panel-follow--find-source (item)
  "ITEM's source: its own, else the one its extras find late."
  (or (agent-panel-item-source item)
      (when-let* ((file (seq-some (lambda (extras)
                                    (when-let* ((fn (plist-get extras :source))) (funcall fn item)))
                                  agent-panel-extras)))
        (setf (agent-panel-item-source item) file))))

(defun agent-panel-follow--bytes (file beg end)
  "FILE's bytes from BEG to END, unibyte; \"\" when there are none."
  (setq beg (max 0 beg))
  (if (<= end beg)
      ""
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (ignore-errors (insert-file-contents-literally file nil beg end))
      (buffer-string))))

(defun agent-panel-follow--reset ()
  "Forget what was read: the buffer empty, the source read from its start."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (dolist (o (overlays-in (point-min) (point-max))) (delete-overlay o)))
  (setq agent-panel-follow--offset 0
        agent-panel-follow--partial ""
        agent-panel-follow--mark ""
        agent-panel-follow--started nil))

(defun agent-panel-follow--read ()
  "Read what the source got since the last time.  Non-nil if anything came."
  (let* ((item agent-panel-follow--item)
         (file (or agent-panel-follow--source
                   (setq agent-panel-follow--source (agent-panel-follow--find-source item)))))
    (cond
     ((and file (file-readable-p file))
      (let ((size (or (file-attribute-size (file-attributes (file-truename file))) 0)))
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
      ;; Output ACP streamed (Codex): what came since the last time.
      (let ((output (agent-panel-item-output item)))
        (when (> (length output) agent-panel-follow--offset)
          (let ((inhibit-read-only t))
            (save-excursion
              (goto-char (point-max))
              (insert (ansi-color-apply (substring output agent-panel-follow--offset)))))
          (setq agent-panel-follow--offset (length output))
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
          (agent-panel-follow--stop))))))

(defun agent-panel-follow--stop ()
  "Stop tailing."
  (when (timerp agent-panel-follow--timer) (cancel-timer agent-panel-follow--timer))
  (setq agent-panel-follow--timer nil))

(defun agent-panel-follow--start ()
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
            (propertize " " 'display `(space :align-to (- right ,(string-width agent-panel-follow-hint) 1)))
            (propertize agent-panel-follow-hint 'face 'shadow))))


;; ====== THE MODE ======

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
  ;; evil-snipe's minor-mode map would take `s' before ours: off here.
  (when (fboundp 'evil-snipe-local-mode) (evil-snipe-local-mode -1))
  (add-hook 'post-command-hook #'agent-panel-follow--moved nil t)
  (add-hook 'kill-buffer-hook #'agent-panel-follow--stop nil t))

(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'agent-panel-follow-mode 'normal))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* 'normal agent-panel-follow-mode-map
      "n" #'agent-panel-follow-next-entry
      "p" #'agent-panel-follow-previous-entry
      (kbd "TAB") #'agent-panel-follow-toggle
      (kbd "<backtab>") #'agent-panel-follow-toggle-all
      "]" #'agent-panel-follow-next-item
      "[" #'agent-panel-follow-previous-item
      (kbd "RET") #'agent-panel-follow-open-path
      "F" #'agent-panel-follow-toggle-follow
      "s" #'agent-panel-follow-stop-item
      "a" #'agent-panel-follow-ask
      "c" #'agent-panel-follow-copy-id
      "o" #'agent-panel-follow-open-raw
      "j" #'agent-panel-follow-jump
      "q" #'agent-panel-follow-quit
  "?" #'agent-panel-follow-help)))

(defun agent-panel-follow--moved ()
  "Moving up stops following; reaching the end follows again."
  (when (eq (window-buffer) (current-buffer))
    (setq agent-panel-follow--follow (>= (point) (save-excursion (goto-char (point-max))
                                                                  (forward-line -1) (point))))))

(defun agent-panel-follow--buffer (item &optional create)
  "ITEM's live buffer; made with CREATE when it has none."
  (or (seq-find (lambda (b) (eq (buffer-local-value 'agent-panel-follow--item b) item))
                (buffer-list))
      (when create
        (with-current-buffer (generate-new-buffer
                              (format "*agent-panel: %s · %s*"
                                      (agent-panel-item-label-or-kind item)
                                      (truncate-string-to-width (or (agent-panel-item-title item) "") 40)))
          (agent-panel-follow-mode)
          (setq agent-panel-follow--item item)
          (agent-panel-follow--start)
          (current-buffer)))))

(defun agent-panel-follow--display (buffer session)
  "Show BUFFER in the live window beside SESSION's; return the window."
  (let* ((from (or (get-buffer-window session) (selected-window)))
         ;; The panel's window of this frame only: never one in another.
         (window (if (and (window-live-p agent-panel-follow--window)
                          (eq (window-frame agent-panel-follow--window) (window-frame from))
                          (not (eq agent-panel-follow--window from)))
                     agent-panel-follow--window
                   (progn
                    (with-selected-window from
                      (or (and (fboundp '+my/tiling-split)
                               (let ((+my/focus-new-windows nil))
                                 (ignore-errors (+my/tiling-split))))
                          (split-window-right)))))))
    (set-window-buffer window buffer)
    (set-window-dedicated-p window nil)
    (setq agent-panel-follow--window window)))

(defun agent-panel-follow-show (item)
  "Show ITEM's live buffer beside its session, not selecting it."
  (let ((buffer (agent-panel-follow--buffer item t)))
    (agent-panel-follow--display buffer (agent-panel-item-session item))
    buffer))

(defun agent-panel-follow-open (item)
  "Show ITEM's live buffer and select it; a failed one leaves the strip."
  (let ((window (agent-panel-follow--display (agent-panel-follow-show item)
                                             (agent-panel-item-session item))))
    (unless (agent-panel-item-seen item)
      (setf (agent-panel-item-seen item) t)
      (when (buffer-live-p (agent-panel-item-session item))
        (with-current-buffer (agent-panel-item-session item)
          (setq agent-panel--changed t))))
    (select-window window)))

(defun agent-panel-follow-notify (item)
  "ITEM was updated: its live buffer tails again if it stopped."
  (when-let* ((buffer (agent-panel-follow--buffer item)))
    (with-current-buffer buffer (agent-panel-follow--start))))

(defun agent-panel-follow-refresh-headers (session)
  "Redraw the header lines of SESSION's live buffers."
  (dolist (window (window-list-1 nil 'nomini t))
    (let ((buffer (window-buffer window)))
      (when-let* ((item (buffer-local-value 'agent-panel-follow--item buffer))
                  ((eq (agent-panel-item-session item) session)))
        (with-current-buffer buffer (force-mode-line-update))))))

(defun agent-panel-follow-session-gone (session)
  "SESSION ended: its live buffers stop tailing, and keep their content."
  (dolist (buffer (buffer-list))
    (when-let* ((item (buffer-local-value 'agent-panel-follow--item buffer))
                ((eq (agent-panel-item-session item) session)))
      (with-current-buffer buffer (agent-panel-follow--stop)))))

;; ====== COMMANDS ======

(defun agent-panel-follow--item-or-error ()
  "The item of this live buffer, or of the panel list's line at point."
  (or agent-panel-follow--item
      (get-text-property (point) 'agent-panel-item)
      (user-error "No item here")))

(defun agent-panel-follow-next-entry (&optional n)
  "Go to the next entry (a tool call, the prompt); N times."
  (interactive "p")
  (dotimes (_ (or n 1))
    (let ((pos (save-excursion
                 (end-of-line)
                 (when-let* ((m (text-property-search-forward 'agent-panel-entry t t)))
                   (prop-match-beginning m)))))
      (when pos (goto-char pos)))))

(defun agent-panel-follow-previous-entry (&optional n)
  "Go to the previous entry; N times."
  (interactive "p")
  (dotimes (_ (or n 1))
    (let ((pos (save-excursion
                 (beginning-of-line)
                 (when-let* ((m (text-property-search-backward 'agent-panel-entry t t)))
                   (prop-match-beginning m)))))
      (when pos (goto-char pos)))))

(defun agent-panel-follow--body-after (pos)
  "The folded body under the entry at POS, or nil."
  (save-excursion
    (goto-char pos)
    (forward-line 1)
    (seq-find (lambda (o) (overlay-get o 'agent-panel-body)) (overlays-at (point)))))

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

(defun agent-panel-follow-stop-item ()
  "Ask the session's agent to stop this item, after a y/n.
Steered into the session (an idle one gets it as a prompt).  Best effort:
an agent that can't stop it leaves it running."
  (interactive)
  (let* ((item (agent-panel-follow--item-or-error))
         (id (agent-panel-follow--id item))
         (session (agent-panel-item-session item)))
    (unless (eq (agent-panel-item-status item) 'running)
      (user-error "It is not running"))
    (unless (buffer-live-p session) (user-error "Its session is gone"))
    (when (y-or-n-p (format "Ask the agent to stop %s (%s)? " (agent-panel-item-title item) id))
      (require 'agent-shell-prompt-queue)
      (with-current-buffer session
        (agent-shell-prompt-steer (format "Stop task %s." id)))
      (setf (agent-panel-item-stop-asked item) t)
      (message "Asked the agent to stop %s" id))))

(defun agent-panel-follow-ask ()
  "Start a question about this item in the session's input; send nothing."
  (interactive)
  (let* ((item (agent-panel-follow--item-or-error))
         (session (agent-panel-item-session item)))
    (unless (buffer-live-p session) (user-error "Its session is gone"))
    (agent-shell-insert :text (format "About %s (id %s): " (agent-panel-item-title item)
                                      (agent-panel-follow--id item))
                        :shell-buffer session)))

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

(defun agent-panel-follow-jump ()
  "Go to this item's row in the session's chat."
  (interactive)
  (let* ((item (agent-panel-follow--item-or-error))
         (session (agent-panel-item-session item))
         (id (agent-panel-item-id item)))
    (unless (buffer-live-p session) (user-error "Its session is gone"))
    (let ((pos (with-current-buffer session
                 (save-excursion
                   (goto-char (point-min))
                   (when-let* ((m (text-property-search-forward
                                   'agent-shell-ui-state id
                                   (lambda (id state)
                                     (and (consp state)
                                          (string-search id (format "%s" (map-elt state :qualified-id))))))))
                     (prop-match-beginning m))))))
      (agent-panel-follow--to-session session)
      (if pos (goto-char pos) (message "Its row is not in the chat")))))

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
