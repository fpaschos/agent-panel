;;; agent-panel-codex.el --- Codex extras for the agent panel -*- lexical-binding: t; -*-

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

;; What codex-acp adds to standard ACP: a subagent's start and end as tool
;; calls of their own ("Start subagent NAME", "Complete subagent NAME"),
;; whose `rawInput' has `agentThreadId', `agentPath' and `activityKind';
;; and a command's output streamed in `_meta.terminal_output_delta'.  A
;; subagent's live view reads its rollout, ~/.codex/sessions/**/
;; rollout-*-THREAD.jsonl.  Commands still running are shells by the base
;; (an `execute' call running 10 s).

;;; Code:

(require 'agent-panel-track)
(require 'agent-panel-follow)

(defun agent-panel-codex--end-status (activity)
  "The status a subagent's ACTIVITY (not \"started\") ends it with."
  (cond ((string-match-p "fail\\|error" activity) 'failed)
        ((string-match-p "interrupt\\|cancel\\|shut\\|clos\\|stop" activity) 'stopped)
        (t 'done)))

(defun agent-panel-codex--update (item tool-call meta)
  "Note what Codex's TOOL-CALL and META say of ITEM.
Return the subagent task this call ends, as ((THREAD . STATUS))."
  (when-let* ((delta (map-nested-elt meta '(terminal_output_delta data)))
              ((stringp delta)))
    (setf (agent-panel-item-agent item) 'codex)
    (push delta (agent-panel-item-output item)))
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
        (list (cons thread (agent-panel-codex--end-status activity)))))))

(defun agent-panel-codex--classify (item _tool-call _meta)
  "ITEM's kind: a subagent when Codex started one."
  (when (and (eq (agent-panel-item-owner item) 'event)
             (agent-panel-item-task-id item))
    'subagent))

(defun agent-panel-codex--source (item)
  "ITEM's rollout, when it is a subagent: by its thread id."
  (when-let* (((eq (agent-panel-item-kind item) 'subagent))
              (thread (agent-panel-item-task-id item))
              ((string-match-p "\\`[[:xdigit:]-]+\\'" thread)))
    (car (last (file-expand-wildcards
                (expand-file-name (concat "sessions/*/*/*/rollout-*-" thread ".jsonl")
                                  (or (getenv "CODEX_HOME") "~/.codex")))))))

(defconst agent-panel-codex--summary-keys '(command cmd path query url)
  "The input fields that name a Codex tool call, the first one present.")

(defun agent-panel-codex--record (item record)
  "Show RECORD, a line of ITEM's rollout.
The rollout starts with the parent's context: the child's own work
begins at its `thread_settings_applied'."
  (let ((payload (map-elt record 'payload)))
    (if (not (plist-get agent-panel-follow--state :started))
        (when (and (equal (map-elt payload 'type) "thread_settings_applied")
                   (equal (map-elt payload 'thread_id) (agent-panel-item-task-id item)))
          (setq agent-panel-follow--state (plist-put agent-panel-follow--state :started t)))
      (agent-panel-codex--show payload))))

(defun agent-panel-codex--show (payload)
  "Show PAYLOAD, a record of the child's own work."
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
              (agent-panel-follow--summary (or (map-elt payload 'input) (map-elt payload 'arguments))
                                           agent-panel-codex--summary-keys))
      nil (map-elt payload 'call_id)))
    ((or "custom_tool_call_output" "function_call_output")
     (let ((out (map-elt payload 'output)))
       (agent-panel-follow--result (map-elt payload 'call_id)
                                   (if (stringp out) out (agent-panel-follow--text out)))))
    ("task_complete"
     (agent-panel-follow--insert "— task complete —\n" '(face shadow)))))

(setf (alist-get 'codex agent-panel-extras)
      (list :update #'agent-panel-codex--update
            :classify #'agent-panel-codex--classify
            :source #'agent-panel-codex--source
            :record #'agent-panel-codex--record))

(provide 'agent-panel-codex)
;;; agent-panel-codex.el ends here
