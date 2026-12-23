;;; agent-panel-tests.el --- Scenarios of agent-panel -*- lexical-binding: t; -*-

;;; Commentary:

;; Black-box scenarios: ACP traffic recorded from real sessions
;; (fixtures/*.eld) replayed through the subscription's handler, files on
;; disk faked in a temp folder, and what the user sees read back: the strip,
;; the items' states, a live buffer's text, the panel's windows.

;;; Code:

(require 'ert)
(require 'agent-shell)
(require 'agent-panel)

(defconst agent-panel-tests-dir
  (expand-file-name "fixtures" (file-name-directory (or load-file-name buffer-file-name))))

(defvar agent-panel-tests-now 0 "The replay's clock.")

(defvar agent-panel-tests-seen nil
  "Every item the replay showed, newest first: a new prompt drops ended ones.")

(defun agent-panel-tests-events (name)
  "The events of fixture NAME: (SECONDS EVENT DATA) each."
  (with-temp-buffer
    (insert-file-contents (expand-file-name name agent-panel-tests-dir))
    (goto-char (point-min))
    (let (events)
      (condition-case nil
          (while t (push (read (current-buffer)) events))
        (end-of-file nil))
      (nreverse events))))

(defmacro agent-panel-tests-with-clock (&rest body)
  "Run BODY with `agent-panel--now' reading `agent-panel-tests-now'."
  (declare (indent 0))
  `(cl-letf (((symbol-function 'agent-panel--now) (lambda () agent-panel-tests-now)))
     ,@body))

(defun agent-panel-tests-replay (name &optional until)
  "Replay fixture NAME into the current buffer, up to UNTIL seconds.
Each second between events, the strip's tick runs, as its timer would."
  (agent-panel-tests-with-clock
    (dolist (event (agent-panel-tests-events name))
      (pcase-let ((`(,seconds ,kind ,data) event))
        (when (or (null until) (<= seconds until))
          (while (< (1+ agent-panel-tests-now) seconds)
            (cl-incf agent-panel-tests-now)
            (agent-panel-track-promote))
          (setq agent-panel-tests-now seconds)
          (agent-panel--on-event (list (cons :event kind) (cons :data data)))
          (dolist (item (agent-panel-items))
            (cl-pushnew item agent-panel-tests-seen)))))))

(defmacro agent-panel-tests-session (&rest body)
  "Run BODY in a fresh session buffer, its clock at 0, cleaned up after."
  (declare (indent 0))
  `(let ((agent-panel-tests-now 0) (agent-panel-tests-seen nil))
     (with-temp-buffer
       (unwind-protect (progn ,@body)
         (agent-panel--on-event '((:event . clean-up)))))))

(defun agent-panel-tests-state ()
  "The items as (TITLE KIND STATUS), oldest first."
  (mapcar (lambda (i) (list (agent-panel-item-title i) (agent-panel-item-kind i) (agent-panel-item-status i)))
          (agent-panel-items)))

(defun agent-panel-tests-item (title)
  "The item whose title starts with TITLE."
  (seq-find (lambda (i) (string-prefix-p title (or (agent-panel-item-title i) ""))) (agent-panel-items)))

;; ====== 1. CLAUDE: WHAT IS AN ITEM, AND WHO ENDS IT ======

(ert-deftest agent-panel-claude-replay ()
  "A foreground subagent ends on ACP; background work outlives ACP's
`completed'; reads, edits and a subagent's own calls are never items."
  (agent-panel-tests-session
    (agent-panel-tests-replay "claude.eld")
    (should (equal (agent-panel-tests-state)
                   '(("count el files" subagent done)
                     ("summarise prompt queue" subagent running)
                     ("Print 40 ticks, one per second" shell running))))
    (let ((bg (agent-panel-tests-item "summarise")) (shell (agent-panel-tests-item "Print")))
      (should (eq (agent-panel-item-owner bg) 'poll))
      (should (string-suffix-p ".output" (agent-panel-item-source bg)))
      (should (eq (agent-panel-item-owner shell) 'poll))
      (should (agent-panel-item-task-id shell)))
    ;; Every other tool call stayed hidden: reads, a subagent's Bash.
    (should (seq-every-p (lambda (i) (memq (agent-panel-item-kind i) '(nil ignored subagent shell)))
                         (agent-panel-items nil t)))
    (should-not (seq-some (lambda (i) (and (member (agent-panel-item-raw-kind i) agent-panel-never-kinds)
                                           (memq (agent-panel-item-kind i) '(subagent shell long))))
                          (agent-panel-items nil t)))))

;; ====== 2. CLAUDE: ENDS ON DISK ======

(defun agent-panel-tests-poll-item (kind source &optional seen)
  "A Claude item of KIND waiting on a poll, reading SOURCE; SEEN its shell seen."
  (agent-panel-item--make :id "t" :session (current-buffer) :agent 'claude :kind kind
                          :owner 'poll :status 'running :started 0 :source source
                          :command "sleep 99" :alive-seen seen))

(ert-deftest agent-panel-claude-ends-on-disk ()
  "A subagent's .meta.json and a shell's last output line end them."
  (let* ((dir (make-temp-file "agent-panel" t))
         (file (lambda (name text) (let ((f (expand-file-name name dir))) (write-region text nil f) f))))
    (unwind-protect
        (agent-panel-tests-session
          (let ((cases
                 `((subagent "{\"finished\":true}" done)
                   (subagent "{\"stoppedByUser\":true}" stopped)
                   (subagent "{\"agentType\":\"x\"}" running)
                   (shell "tick 1\n\n[exited with code 0]\n" done)
                   (shell "tick 1\n\n[exited with code 2]\n" failed)
                   (shell "tick 1\n\n[killed]\n" stopped)
                   (shell "tick 1\n" running)))
                (n 0))
            (dolist (case cases)
              (pcase-let ((`(,kind ,text ,want) case))
                (cl-incf n)
                (let* ((source (if (eq kind 'subagent)
                                   (progn (funcall file (format "a%d.meta.json" n) text)
                                          (funcall file (format "a%d.jsonl" n) ""))
                                 (funcall file (format "s%d.output" n) text)))
                       (item (agent-panel-tests-poll-item kind source)))
                  (setq agent-panel--items (make-hash-table :test #'equal))
                  (puthash "t" item agent-panel--items)
                  (agent-panel-track-poll nil)
                  (should (equal (list kind text (agent-panel-item-status item))
                                 (list kind text want)))
                  ;; A shell's end is when its file was written, not when seen.
                  (when (and (eq kind 'shell) (not (eq want 'running)))
                    (should (= (floor (agent-panel-item-ended item))
                               (floor (float-time (file-attribute-modification-time
                                                   (file-attributes source))))))))))
            ;; With no end line: gone from ps once seen running is done.
            (let ((item (agent-panel-tests-poll-item 'shell (funcall file "s.output" "tick\n") t)))
              (setq agent-panel--items (make-hash-table :test #'equal))
              (puthash "t" item agent-panel--items)
              (agent-panel-track-poll (list :ps t :under '("zsh -c source shell-snapshots/snapshot-1 && eval 'sleep 99'")))
              (should (eq (agent-panel-item-status item) 'running))
              (agent-panel-track-poll (list :ps t :under '("/usr/bin/other")))
              (should (eq (agent-panel-item-status item) 'done)))))
      (delete-directory dir t))))

;; ====== 3. TASKSTOP ======

(ert-deftest agent-panel-taskstop-stops ()
  "A steered Stop: the agent's TaskStop response stops the subagent and
the shell, though Claude writes no end for them."
  (agent-panel-tests-session
    (agent-panel-tests-replay "stop.eld")
    (should (equal (mapcar (lambda (i) (list (agent-panel-item-kind i) (agent-panel-item-status i)))
                           (reverse agent-panel-tests-seen))
                   '((subagent stopped) (shell stopped))))))

;; ====== 4. CODEX ======

(ert-deftest agent-panel-codex-replay ()
  "A Codex command is a shell once it ran 10 s, its output from the deltas;
a subagent ends on \"Complete subagent\"."
  (agent-panel-tests-session
    (agent-panel-tests-replay "codex.eld" 12)
    ;; The command started at ~7 s: not an item before 10 s of running.
    (should (equal (agent-panel-tests-state) '(("count_el" subagent running))))
    (agent-panel-tests-replay "codex.eld")
    (should (equal (agent-panel-tests-state)
                   '(("for i in $(seq 1 25); do echo tick $i; sleep 1; done" shell done)
                     ("count_el" subagent done))))
    (let ((shell (agent-panel-tests-item "for i")))
      (should (string-match-p "tick 1\n\\(.\\|\n\\)*tick 25" (agent-panel-streamed shell))))))

(ert-deftest agent-panel-history ()
  "The next prompt clears the strip of ended items; the panel's list keeps
them, under \"earlier\", newest first."
  (agent-panel-tests-session
    (agent-panel-tests-replay "codex.eld")
    (agent-panel-tests-with-clock
      (setq agent-panel-tests-now 200)
      (agent-panel--on-event '((:event . input-submitted) (:data (:prompt . "next")))))
    (should-not (agent-panel-strip (agent-panel-items) 200 200))
    (should (equal (agent-panel-tests-state)
                   '(("for i in $(seq 1 25); do echo tick $i; sleep 1; done" shell done)
                     ("count_el" subagent done))))
    (let ((session (current-buffer)))
      (with-current-buffer (agent-panel-list--buffer session)
        (agent-panel-list--render)
        (should (string-match-p "\\`.*── earlier ──\n.*count_el.*\n.*tick.*\n\\'"
                                (buffer-substring-no-properties (point-min) (point-max))))
        (kill-buffer)))))

;; ====== 5. THE STRIP ======

(defun agent-panel-tests-make (title kind status &optional ended seen)
  "An item for the strip: TITLE, KIND, STATUS, ENDED (seconds), SEEN."
  (agent-panel-item--make :id title :title title :kind kind :status status :started 0
                          :ended ended :seen seen :label (if (eq kind 'shell) "shell" "Explore")))

(ert-deftest agent-panel-strip ()
  "By name while they fit, else counts; a failed one by name until seen;
an ended one for 10 s; nothing when nothing shows."
  (let ((a (agent-panel-tests-make "find the hooks" 'subagent 'running))
        (b (agent-panel-tests-make "run the tests" 'shell 'running))
        (c (agent-panel-tests-make "summarise" 'subagent 'done 50))
        (f (agent-panel-tests-make "lint" 'shell 'failed 10)))
    (should (equal (substring-no-properties (agent-panel-strip (list a) 80 72))
                   "● Explore · find the hooks 1m12s"))
    (should (equal (substring-no-properties (agent-panel-strip (list a b c) 30 55))
                   "● 1 agent · 1 shell · ✓ 1 done"))
    ;; The done one gone after 10 s.
    (should (equal (substring-no-properties (agent-panel-strip (list a b c) 30 61))
                   "● 1 agent · 1 shell"))
    (should (string-prefix-p "✗ shell · lint" (substring-no-properties (agent-panel-strip (list f a b) 30 61))))
    ;; Shown until seen, but with no time: no timer ticks for it alone.
    (with-temp-buffer
      (puthash "f" f (agent-panel--table))
      (should-not (agent-panel--needs-tick-p))
      (puthash "a" a (agent-panel--table))
      (should (agent-panel--needs-tick-p)))
    (setf (agent-panel-item-seen f) t)
    (should-not (agent-panel-strip (list f c) 80 61))
    (should-not (agent-panel-strip nil 80 0))))

;; ====== 6. THE LIVE VIEW ======

(defun agent-panel-tests-live (item)
  "ITEM's live buffer text, read to the end, its folded parts as shown."
  (with-current-buffer (agent-panel-follow--buffer item t)
    (agent-panel-follow--tail-stop)
    (while (agent-panel-follow--read))
    (prog1 (agent-panel-tests-visible)
      (kill-buffer))))

(defun agent-panel-tests-visible ()
  "The current buffer's text without its invisible parts."
  (let ((text "") (pos (point-min)))
    (while (< pos (point-max))
      (let ((next (next-char-property-change pos)))
        (unless (invisible-p pos) (setq text (concat text (buffer-substring-no-properties pos next))))
        (setq pos next)))
    text))

(ert-deftest agent-panel-live-claude ()
  "A Claude transcript: its prompt and results folded, its text and tool
calls shown, records it doesn't know skipped."
  (let ((item (agent-panel-item--make :id "t" :kind 'subagent :agent 'claude :status 'done :started 0
                                      :source (expand-file-name "claude-transcript.jsonl" agent-panel-tests-dir))))
    (should (equal (agent-panel-tests-live item)
                   "· prompt\nI'll count them.\n\n· Bash  ls *.el | wc -l\nThere are 56 files.\n\n"))))

(ert-deftest agent-panel-live-rewritten ()
  "A source rewritten under the reader is read again, never twice."
  (let* ((file (make-temp-file "agent-panel" nil ".output"))
         (item (agent-panel-item--make :id "t" :kind 'shell :agent 'claude :status 'running :started 0 :source file)))
    (unwind-protect
        (with-current-buffer (agent-panel-follow--buffer item t)
          (agent-panel-follow--tail-stop)
          (write-region "tick 1\ntick 2\n" nil file)
          (agent-panel-follow--read)
          (write-region "TICK 1\nTICK 2\nTICK 3\n" nil file)
          (while (agent-panel-follow--read))
          (should (equal (buffer-string) "TICK 1\nTICK 2\nTICK 3\n"))
          (kill-buffer))
      (delete-file file))))

(ert-deftest agent-panel-live-codex ()
  "A Codex rollout: only the child's own work, from its thread on."
  (let ((item (agent-panel-item--make :id "t" :kind 'subagent :agent 'codex :status 'done :started 0
                                      :task-id "child-1"
                                      :source (expand-file-name "codex-rollout.jsonl" agent-panel-tests-dir))))
    (should (equal (agent-panel-tests-live item)
                   (concat "· prompt\nCounting the test files.\n\n"
                           "· exec  find tests -name '*.el' | wc -l\nThere are 28.\n\n— task complete —\n")))))

;; ====== 7. THE PANEL ======

(ert-deftest agent-panel-drill ()
  "The panel: its list, an item opened in it, `q' up to the list on that
item, `q' again closed, back at the session."
  (agent-panel-tests-session
    (agent-panel-tests-replay "claude.eld")
    (let ((session (current-buffer)))
      (switch-to-buffer session)
      (delete-other-windows)
      (agent-panel-list-show session)
      (should (= (length (window-list)) 2))
      (should (derived-mode-p 'agent-panel-list-mode))
      (should (= (count-lines (point-min) (point-max)) 3))
      ;; The list knows its session (`/' filters it) and lists its keys.
      (should (eq (agent-panel--session) session))
      (should (eq (key-binding "?") #'agent-panel-list-help))
      (forward-line 1)
      (agent-panel-list-open)
      (should (derived-mode-p 'agent-panel-follow-mode))
      (should (equal (agent-panel-item-title agent-panel-follow--item) "summarise prompt queue"))
      (agent-panel-follow-next-item)
      (should (equal (agent-panel-item-title agent-panel-follow--item) "Print 40 ticks, one per second"))
      (agent-panel-follow-quit)
      (should (derived-mode-p 'agent-panel-list-mode))
      (should (equal (agent-panel-item-title (get-text-property (point) 'agent-panel-item))
                     "Print 40 ticks, one per second"))
      (agent-panel-list-quit)
      (should (= (length (window-list)) 1))
      (should (eq (window-buffer) session))
      (dolist (b (buffer-list))
        (when (with-current-buffer b (derived-mode-p 'agent-panel-follow-mode 'agent-panel-list-mode))
          (kill-buffer b))))))

;; ====== 8. HANDS OFF ======

(ert-deftest agent-panel-hands-off ()
  "Loaded, it adds nothing to agent-shell's notification functions."
  (should-not (seq-some (lambda (f) (and (symbolp f) (string-prefix-p "agent-panel" (symbol-name f))))
                        (default-value 'agent-shell-incoming-notification-functions))))

(ert-deftest agent-panel-mode-gates ()
  "Loaded, it changes nothing until `agent-panel-mode' is on; turned off,
it takes back the hook and the key it added."
  (let ((key (kbd "C-c C-j")))
    (should-not agent-panel-mode)
    (should-not (memq #'agent-panel--install agent-shell-mode-hook))
    (should-not (lookup-key agent-shell-mode-map key))
    (unwind-protect
        (progn
          (agent-panel-mode 1)
          (should (memq #'agent-panel--install agent-shell-mode-hook))
          (should (eq (lookup-key agent-shell-mode-map key) #'agent-panel-open)))
      (agent-panel-mode -1))
    (should-not (memq #'agent-panel--install agent-shell-mode-hook))
    (should-not (lookup-key agent-shell-mode-map key))))

(provide 'agent-panel-tests)
;;; agent-panel-tests.el ends here
