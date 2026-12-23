;;; verify.el --- The verify harness, run inside the user's Emacs -*- lexical-binding: t; -*-

;;; Commentary:

;; Loaded by scripts/verify.sh through emacsclient.  `agent-panel-verify-start'
;; starts a throwaway agent-shell session (not displayed), sends the path's
;; prompt and returns at once; everything else runs on timers, so the user's
;; Emacs never blocks.  It writes into DIR: events.eld, strip.log, live-*.txt,
;; chat.txt, summary.json, and `done' last.  For the screenshot it opens a
;; frame of its own, writes `shot-request' (the frame's edges) and waits for
;; verify.sh to write `shot-done' or `shot-failed'.  No window of the user's
;; changes.

;;; Code:

(require 'agent-panel)
(require 'json)

(defvar agent-panel-verify--runs nil "The runs going on, plists.")

(defconst agent-panel-verify-prompts
  '((claude . "This is a test of a tool that tracks subagents. Without asking, in one go: (1) a FOREGROUND Agent (subagent_type Explore) described \"count el files\" that counts the .el files at the top of AGENT-SHELL; (2) a BACKGROUND Agent (general-purpose, run_in_background true) described \"summarise prompt queue\" that reads AGENT-SHELL/agent-shell-prompt-queue.el and summarises it in 3 lines; (3) the Bash command `for i in $(seq 1 40); do echo tick $i; sleep 1; done` with run_in_background true. Then wait for both background tasks and report in two lines.")
    (codex . "This is a test of a tool that tracks subagents. Without asking: (1) run the shell command `for i in $(seq 1 25); do echo tick $i; sleep 1; done`; (2) spawn one subagent that counts the .el files in AGENT-SHELL and reports; wait for it and report in one line.")
    (stop . "This is a test of stopping background work. Without asking: (1) start a BACKGROUND Agent (general-purpose, run_in_background true) described \"slow sleeper\" whose only job is to run the Bash command `sleep 150` and then say done; (2) run the Bash command `for i in $(seq 1 200); do echo tick $i; sleep 1; done` with run_in_background true. Do not wait for them: end your turn once both have started."))
  "The prompt each path sends; AGENT-SHELL stands for agent-shell's folder.")

(defun agent-panel-verify--prompt (path)
  "The prompt PATH sends, AGENT-SHELL replaced by agent-shell's folder."
  (string-replace "AGENT-SHELL"
                  (directory-file-name (file-name-directory (locate-library "agent-shell")))
                  (alist-get path agent-panel-verify-prompts)))

(defconst agent-panel-verify-timeout 300 "Seconds a run may take.")

(defun agent-panel-verify--write (run name text &optional append)
  "Write TEXT to NAME in RUN's folder; APPEND it with APPEND."
  (let ((coding-system-for-write 'utf-8))
    (write-region text nil (expand-file-name name (plist-get run :dir)) append 'silent)))

(defun agent-panel-verify--file (run name)
  "The path of NAME in RUN's folder."
  (expand-file-name name (plist-get run :dir)))

(defun agent-panel-verify--record (run event)
  "Append EVENT to RUN's events.eld: the events the panel reads."
  (when (memq (map-elt event :event) '(tool-call-update turn-complete input-submitted))
    (let ((print-length nil) (print-level nil))
      (agent-panel-verify--write
       run "events.eld"
       (concat (prin1-to-string (list (float-time) (map-elt event :event) (map-elt event :data))) "\n")
       t)))
  (pcase (map-elt event :event)
    ('init-finished (plist-put run :ready t))
    ('turn-complete (plist-put run :turns (1+ (or (plist-get run :turns) 0))))))

(defun agent-panel-verify--items (run)
  "RUN's session's items."
  (let ((buffer (plist-get run :buffer)))
    (and (buffer-live-p buffer) (agent-panel-items buffer))))

(defun agent-panel-verify--running (run)
  "RUN's running items."
  (seq-filter (lambda (i) (eq (agent-panel-item-status i) 'running)) (agent-panel-verify--items run)))

(defun agent-panel-verify--sample (run)
  "Note RUN's strip, mode line and items in strip.log."
  (with-current-buffer (plist-get run :buffer)
    (let* ((strip (and (overlayp agent-panel--overlay) (overlay-buffer agent-panel--overlay)
                       (string-trim (substring-no-properties
                                     (overlay-get agent-panel--overlay 'after-string)))))
           (mode (agent-panel--mode-line)))
      (when strip (plist-put run :strip-seen t))
      ;; Every item seen: a new prompt (a steered Stop) drops ended ones.
      (dolist (item (agent-panel-items))
        (unless (memq item (plist-get run :seen))
          (plist-put run :seen (cons item (plist-get run :seen)))))
      (plist-put run :last-strip strip)
      (agent-panel-verify--write
       run "strip.log"
       (format "%6.1f  strip: %s  | mode-line: %s | items: %s\n"
               (- (float-time) (plist-get run :started))
               (or strip "-") (string-trim (or (and mode (substring-no-properties mode)) "-"))
               (mapconcat (lambda (i) (format "%s/%s/%s/%s" (agent-panel-item-kind i)
                                              (agent-panel-item-label-or-kind i)
                                              (agent-panel-item-title i) (agent-panel-item-status i)))
                          (agent-panel-items) ", "))
       t))))

(defun agent-panel-verify--item-by (run kind)
  "RUN's first item of KIND."
  (seq-find (lambda (i) (eq (agent-panel-item-kind i) kind)) (agent-panel-verify--items run)))

(defun agent-panel-verify--stop (item)
  "Press `s' in ITEM's live buffer, answering its y/n with yes."
  (with-current-buffer (agent-panel-follow--buffer item t)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (agent-panel-follow-stop-item))))

(defun agent-panel-verify--shoot (run)
  "Open a frame of its own with the session and a live buffer; ask for a shot."
  (let* ((item (or (car (agent-panel-verify--running run)) (car (agent-panel-verify--items run))))
         (frame (make-frame '((name . "agent-panel-verify") (width . 170) (height . 48)
                              (left . 40) (top . 40)))))
    (plist-put run :frame frame)
    (plist-put run :old-frame (selected-frame))
    ;; In front for the shot: screencapture takes what is on top.
    (select-frame-set-input-focus frame)
    (with-selected-frame frame
      (delete-other-windows)
      (switch-to-buffer (plist-get run :buffer))
      (goto-char (point-max))
      (when item
        (let ((window (split-window-right)))
          (set-window-buffer window (agent-panel-follow--buffer item t)))))
    (redisplay t)
    (run-at-time 1.5 nil
                 (lambda ()
                   (when (frame-live-p frame)
                     (redisplay t)
                     (pcase-let ((`(,l ,top ,r ,b) (frame-edges frame 'outer-edges)))
                       (agent-panel-verify--write run "shot-request"
                                                  (format "%d,%d,%d,%d" l top (- r l) (- b top)))))))))

(defun agent-panel-verify--shot-resolved (run)
  "Non-nil once verify.sh answered the shot request; close its frame."
  (let ((done (file-exists-p (agent-panel-verify--file run "shot-done")))
        (failed (file-exists-p (agent-panel-verify--file run "shot-failed"))))
    (when (or done failed)
      (plist-put run :shot (if done t 'failed))
      (when (frame-live-p (plist-get run :frame)) (delete-frame (plist-get run :frame)))
      (when (frame-live-p (plist-get run :old-frame))
        (select-frame-set-input-focus (plist-get run :old-frame)))
      t)))

(defun agent-panel-verify--tick (run)
  "One step of RUN."
  (condition-case err
      (let ((elapsed (- (float-time) (plist-get run :started)))
            (path (plist-get run :path)))
        (cond
         ((not (buffer-live-p (plist-get run :buffer)))
          (agent-panel-verify--finish run "session buffer gone"))
         ((not (plist-get run :ready)) nil)
         ((not (plist-get run :sent))
          (plist-put run :sent t)
          (agent-shell-insert :text (agent-panel-verify--prompt path)
                              :submit t :no-focus t :shell-buffer (plist-get run :buffer)))
         (t
          (agent-panel-verify--sample run)
          ;; The shot: once two items run (one for Codex's quicker work).
          (when (and (not (plist-get run :frame))
                     (>= (length (agent-panel-verify--running run)) (if (eq path 'codex) 1 2)))
            (agent-panel-verify--shoot run))
          (when (plist-get run :frame) (agent-panel-verify--shot-resolved run))
          ;; Stop: the shell first, then the subagent, once the turn ended.
          (when (and (eq path 'stop) (plist-get run :shot) (> elapsed 20))
            (let ((shell (agent-panel-verify--item-by run 'shell))
                  (agent (agent-panel-verify--item-by run 'subagent)))
              (cond ((and shell (eq (agent-panel-item-status shell) 'running)
                          (not (agent-panel-item-stop-asked shell))
                          (plist-get run :shot))
                     (agent-panel-verify--stop shell))
                    ((and agent (eq (agent-panel-item-status agent) 'running)
                          (not (agent-panel-item-stop-asked agent))
                          shell (not (eq (agent-panel-item-status shell) 'running)))
                     (agent-panel-verify--stop agent)))))
          (let ((ended (and (plist-get run :shot)
                            (agent-panel-verify--items run)
                            (null (agent-panel-verify--running run)))))
            (if ended
                (unless (plist-get run :ended-at) (plist-put run :ended-at elapsed))
              (plist-put run :ended-at nil)))
          (cond
           ;; Past the strip's 10 s for the ended items: it should be gone.
           ((and (plist-get run :ended-at) (> (- elapsed (plist-get run :ended-at)) 12))
            (agent-panel-verify--finish run nil))
           ((> elapsed agent-panel-verify-timeout)
            (agent-panel-verify--finish run "timeout"))))))
    (error (agent-panel-verify--finish run (format "harness error: %S" err)))))

(defun agent-panel-verify--live (run)
  "Write each item's live buffer, its header and its text."
  (let ((n 0))
    (dolist (item (reverse (plist-get run :seen)))
      (cl-incf n)
      (with-current-buffer (agent-panel-follow--buffer item t)
        (while (agent-panel-follow--read))
        (agent-panel-verify--write
         run (format "live-%d-%s.txt" n (agent-panel-item-kind item))
         (concat "HEADER: " (substring-no-properties (agent-panel-follow--header)) "\n"
                 "SOURCE: " (format "%s" agent-panel-follow--source) "\n\n"
                 (buffer-substring-no-properties (point-min) (point-max))))))))

(defun agent-panel-verify--unbound-keys (run)
  "The live buffer keys another map takes, as (KEY . COMMAND): in the
user's Emacs, with evil and its minor modes as they are."
  (when-let* ((item (car (plist-get run :seen))))
    (with-current-buffer (agent-panel-follow--buffer item t)
      (seq-remove #'null
                  (mapcar (lambda (key)
                            (let ((command (key-binding (kbd key))))
                              (unless (and (symbolp command)
                                           (string-prefix-p "agent-panel-follow-" (symbol-name command)))
                                (cons key command))))
                          '("n" "p" "TAB" "]" "[" "RET" "F" "s" "a" "c" "o" "j" "q" "?"))))))

(defun agent-panel-verify--drill (run)
  "Walk the panel in a hidden frame: the list, an item, `q', `q'.
Nil if it went as it should, else what went wrong."
  (let ((session (plist-get run :buffer))
        (frame (make-frame '((visibility . nil))))
        steps)
    (unwind-protect
        (condition-case err
            (with-selected-frame frame
              (switch-to-buffer session)
              (delete-other-windows)
              (agent-panel-open)
              (push (list 'list (derived-mode-p 'agent-panel-list-mode) (length (window-list frame))) steps)
              (agent-panel-list-open)
              (push (list 'item (derived-mode-p 'agent-panel-follow-mode)) steps)
              (agent-panel-follow-quit)
              (push (list 'back (derived-mode-p 'agent-panel-list-mode)) steps)
              (agent-panel-list-quit)
              (push (list 'closed (length (window-list frame)) (eq (window-buffer) session)) steps)
              (unless (equal (reverse steps)
                             '((list agent-panel-list-mode 2) (item agent-panel-follow-mode)
                               (back agent-panel-list-mode) (closed 1 t)))
                (format "%S" (reverse steps))))
          (error (format "%S after %S" err (reverse steps))))
      (delete-frame frame))))

(defun agent-panel-verify--checks (run problem)
  "RUN's checks, with PROBLEM (a string) if it stopped early."
  (let* ((path (plist-get run :path))
         (items (reverse (plist-get run :seen)))
         (count (lambda (kind) (seq-count (lambda (i) (eq (agent-panel-item-kind i) kind)) items)))
         (want (pcase path ('claude '(subagent 2 shell 1)) (_ '(subagent 1 shell 1))))
         (messages (with-current-buffer (messages-buffer)
                     (buffer-substring-no-properties (min (point-max) (plist-get run :messages-start))
                                                     (point-max))))
         (fns (append (default-value 'agent-shell-incoming-notification-functions)
                      (buffer-local-value 'agent-shell-incoming-notification-functions
                                          (plist-get run :buffer))))
         (checks
          (list
           (list "run-completed" (null problem) (or problem "ended on its own"))
           (list "kinds-seen"
                 (and (>= (funcall count 'subagent) (plist-get want 'subagent))
                      (>= (funcall count 'shell) (plist-get want 'shell)))
                 (format "subagents %d, shells %d, long %d"
                         (funcall count 'subagent) (funcall count 'shell) (funcall count 'long)))
           (list "all-ended" (not (seq-some (lambda (i) (eq (agent-panel-item-status i) (quote running))) items))
                 (mapconcat (lambda (i) (format "%s: %s" (agent-panel-item-title i) (agent-panel-item-status i)))
                            items "; "))
           (list "no-read-edit-search"
                 (not (seq-some (lambda (i) (member (agent-panel-item-raw-kind i) agent-panel-never-kinds)) items))
                 "no item of kind read, edit, delete, move or search")
           (list "strip-shown" (and (plist-get run :strip-seen) t) "a sample had the strip")
           (list "strip-gone" (null (plist-get run :last-strip))
                 (format "last sample: %s" (or (plist-get run :last-strip) "no strip")))
           (list "no-errors" (not (string-match-p "agent-panel.*\\(error\\|Error\\)\\|Error.*agent-panel" messages))
                 "no agent-panel error in *Messages* since the start")
           (list "notification-fns-untouched"
                 (not (seq-some (lambda (f) (and (symbolp f) (string-prefix-p "agent-panel" (symbol-name f)))) fns))
                 (format "%S" fns))
           (let ((wrong (plist-get run :drill)))
             (list "panel-drill" (null wrong)
                   (or wrong "list → item → q list → q closed, back at the session")))
           (let ((unbound (agent-panel-verify--unbound-keys run)))
             (list "live-keys" (null unbound)
                   (if unbound (format "taken by others: %S" unbound) "every key runs its command")))
           (list "screenshot" (eq (plist-get run :shot) t)
                 (format "%s" (if (eq (plist-get run :shot) t) "frame.png" (plist-get run :shot)))))))
    (when (eq path 'stop)
      (setq checks (append checks
                           (list (list "stopped"
                                       (seq-every-p (lambda (i) (eq (agent-panel-item-status i) 'stopped))
                                                    (seq-filter (lambda (i) (memq (agent-panel-item-kind i) '(subagent shell))) items))
                                       "every subagent and shell ended stopped")))))
    checks))

(defun agent-panel-verify--finish (run problem)
  "End RUN: write its evidence, kill its session, write `done'.
PROBLEM, a string, if it stopped early."
  (cancel-timer (plist-get run :timer))
  (setq agent-panel-verify--runs (delq run agent-panel-verify--runs))
  (when (frame-live-p (plist-get run :frame)) (delete-frame (plist-get run :frame)))
  (let ((buffer (plist-get run :buffer)))
    (when (buffer-live-p buffer)
      (plist-put run :drill (agent-panel-verify--drill run))
      (ignore-errors (agent-panel-verify--live run))
      (agent-panel-verify--write
       run "chat.txt" (with-current-buffer buffer
                        (buffer-substring-no-properties (max 1 (- (point-max) 6000)) (point-max)))))
    (let* ((checks (agent-panel-verify--checks run problem))
           (pass (seq-every-p #'cadr checks)))
      (agent-panel-verify--write
       run "summary.json"
       (json-encode `((pass . ,(if pass t :json-false))
                      (checks . ,(vconcat (mapcar (lambda (c) `((name . ,(nth 0 c))
                                                                (ok . ,(if (nth 1 c) t :json-false))
                                                                (detail . ,(nth 2 c))))
                                                  checks)))))))
    (dolist (b (buffer-list))
      (when-let* ((item (buffer-local-value 'agent-panel-follow--item b))
                  ((eq (agent-panel-item-session item) buffer)))
        (kill-buffer b)))
    (when (buffer-live-p buffer)
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buffer))))
  (agent-panel-verify--write run "done" "done\n"))

(defun agent-panel-verify-start (path dir)
  "Start the verify run of PATH (claude, codex, stop), its evidence in DIR."
  (let* ((config (if (eq path 'codex)
                     (agent-shell-openai-make-codex-config)
                   (agent-shell-anthropic-make-claude-code-config)))
         (buffer (agent-shell-new-temp-shell :config config :no-display t))
         (run (list :path path :dir dir :buffer buffer :started (float-time)
                    :messages-start (with-current-buffer (messages-buffer) (point-max)))))
    (with-current-buffer buffer
      (agent-shell-subscribe-to :shell-buffer buffer
                                :on-event (lambda (event) (agent-panel-verify--record run event))))
    (plist-put run :timer (run-at-time 2 2 #'agent-panel-verify--tick run))
    (push run agent-panel-verify--runs)
    (buffer-name buffer)))

(provide 'agent-panel-verify)
;;; verify.el ends here
