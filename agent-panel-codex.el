;;; agent-panel-codex.el --- Codex extras for the agent panel -*- lexical-binding: t; -*-

;;; Commentary:

;; What codex-acp adds to standard ACP: a subagent's start and end as tool
;; calls of their own ("Start subagent NAME", "Complete subagent NAME"),
;; whose `rawInput' has `agentThreadId', `agentPath' and `activityKind';
;; and a command's output streamed in `_meta.terminal_output_delta'.  A
;; subagent's live view reads its rollout, ~/.codex/sessions/**/
;; rollout-*-THREAD.jsonl.  Commands still running are shells by the base
;; (an `execute' call running 10 s).

;;; Code:

(require 'agent-panel-track)

(defun agent-panel-codex--end-status (activity)
  "The status a subagent's ACTIVITY (not \"started\") ends it with."
  (cond ((string-match-p "fail\\|error" activity) 'failed)
        ((string-match-p "interrupt\\|cancel\\|shut\\|clos\\|stop" activity) 'stopped)
        (t 'done)))

(defun agent-panel-codex--update (item tool-call meta)
  "Note what Codex's TOOL-CALL and META say of ITEM.
Return the ends of the subagents this update completes."
  (when-let* ((delta (map-nested-elt meta '(terminal_output_delta data))))
    (when (stringp delta)
      (setf (agent-panel-item-agent item) 'codex
            (agent-panel-item-output item) (concat (agent-panel-item-output item) delta))
      nil))
  (let* ((input (map-elt tool-call :raw-input))
         (thread (and (consp input) (map-elt input 'agentThreadId)))
         (activity (and thread (map-elt input 'activityKind))))
    (when (stringp activity)
      (setf (agent-panel-item-agent item) 'codex)
      (if (equal activity "started")
          (progn
            (setf (agent-panel-item-task-id item) thread
                  (agent-panel-item-owner item) 'event
                  (agent-panel-item-title item)
                  (file-name-nondirectory (or (map-elt input 'agentPath) thread)))
            nil)
        ;; This call is the end of another: it is no item itself.
        (setf (agent-panel-item-kind item) 'ignored)
        (let ((status (agent-panel-codex--end-status activity)))
          (delq nil (mapcar (lambda (other)
                              (when (and (equal (agent-panel-item-task-id other) thread)
                                         (eq (agent-panel-item-agent other) 'codex)
                                         (not (eq other item)))
                                (cons (agent-panel-item-id other) status)))
                            (agent-panel-items))))))))

(defun agent-panel-codex--classify (item _tool-call _meta)
  "ITEM's kind: a subagent when Codex started one."
  (when (and (eq (agent-panel-item-agent item) 'codex)
             (eq (agent-panel-item-owner item) 'event)
             (agent-panel-item-task-id item))
    'subagent))

(defun agent-panel-codex--source (item)
  "A Codex subagent's rollout, by its thread id."
  (when (and (eq (agent-panel-item-agent item) 'codex)
             (eq (agent-panel-item-kind item) 'subagent))
    (when-let* ((thread (agent-panel-item-task-id item))
                ((string-match-p "\\`[[:xdigit:]-]+\\'" thread)))
      (car (last (file-expand-wildcards
                  (expand-file-name (concat "sessions/*/*/*/rollout-*-" thread ".jsonl")
                                    (or (getenv "CODEX_HOME") "~/.codex"))))))))

(add-to-list 'agent-panel-extras
             (list :name 'codex
                   :update #'agent-panel-codex--update
                   :classify #'agent-panel-codex--classify
                   :source #'agent-panel-codex--source)
             t)

(provide 'agent-panel-codex)
;;; agent-panel-codex.el ends here
