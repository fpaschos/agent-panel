;;; agent-panel-claude.el --- Claude Code extras for the agent panel -*- lexical-binding: t; -*-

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

;; What claude-agent-acp's `_meta.claudeCode' adds to standard ACP:
;; `toolName' (Agent, Task, Bash), `parentToolUseId' on the calls a
;; subagent makes, and `toolResponse', Claude Code's own result: a
;; background subagent's `agentId' and `outputFile' (a link to its
;; transcript), a background shell's `backgroundTaskId' and
;; `backgroundOutputPath'.  Their ends ACP never sends: a subagent's is in
;; the `.meta.json' beside its transcript (`finished', `stoppedByUser'), a
;; shell's in the last line of its output (`[exited with code N]'), else
;; its process gone.  A missing field makes the live view poorer, never an
;; error.

;;; Code:

(require 'agent-panel-track)
(require 'agent-panel-follow)

(declare-function agent-shell-session-id "agent-shell")

(defconst agent-panel-claude-subagent-tools '("Agent" "Task")
  "Claude Code's tools that start a subagent.")

(defconst agent-panel-claude-shell-marker "shell-snapshots/snapshot-"
  "Text in the command line of every shell Claude Code runs.")

(defun agent-panel-claude--update (item tool-call meta)
  "Note what Claude's META says of ITEM; TOOL-CALL its merged state."
  (when-let* ((cc (map-elt meta 'claudeCode)))
    (setf (agent-panel-item-agent item) 'claude)
    (when-let* ((name (map-elt cc 'toolName)))
      (setf (agent-panel-item-tool item) name))
    (when-let* ((parent (map-elt cc 'parentToolUseId)))
      (setf (agent-panel-item-parent item) parent))
    (let ((response (map-elt cc 'toolResponse)))
      (when (consp response)
        (when-let* ((id (map-elt response 'agentId)))
          (setf (agent-panel-item-task-id item) id))
        (when-let* ((file (map-elt response 'outputFile)))
          (setf (agent-panel-item-source item) file))
        (when (equal (map-elt response 'status) "async_launched")
          (setf (agent-panel-item-owner item) 'poll))
        (when-let* ((id (map-elt response 'backgroundTaskId)))
          (setf (agent-panel-item-task-id item) id
                (agent-panel-item-owner item) 'poll))
        (when-let* ((file (map-elt response 'backgroundOutputPath)))
          (setf (agent-panel-item-source item) file)))))
  (when (eq (agent-panel-item-agent item) 'claude)
    (let ((input (map-elt tool-call :raw-input)))
      (when (consp input)
        (when-let* ((command (map-elt input 'command)))
          (setf (agent-panel-item-command item) command))
        (when-let* ((type (map-elt input 'subagent_type)))
          (setf (agent-panel-item-label item) type))
        (when (eq (map-elt input 'run_in_background) t)
          (setf (agent-panel-item-owner item) 'poll)))))
  (agent-panel-claude--stops item meta))

(defconst agent-panel-claude-stop-tools '("TaskStop" "KillShell" "KillBash")
  "Claude Code's tools that stop a background task.")

(defun agent-panel-claude--stops (item meta)
  "The task a stop tool, ITEM, stopped, from its META's response: ((ID . stopped)).
The `.meta.json' of a subagent the agent stopped says nothing; this does."
  (when-let* (((member (agent-panel-item-tool item) agent-panel-claude-stop-tools))
              (response (map-nested-elt meta '(claudeCode toolResponse)))
              ((consp response))
              ((string-match-p "stopped\\|killed" (downcase (format "%s" (map-elt response 'message)))))
              (task (or (map-elt response 'task_id) (map-elt response 'shell_id))))
    (list (cons task 'stopped))))

(defun agent-panel-claude--classify (item _tool-call _meta)
  "ITEM's kind, when Claude's tools say: a subagent or a background shell."
  (let ((tool (agent-panel-item-tool item)))
    (cond ((member tool agent-panel-claude-subagent-tools) 'subagent)
          ((and (equal tool "Bash") (eq (agent-panel-item-owner item) 'poll)) 'shell))))

(defun agent-panel-claude--meta-file (item)
  "The `.meta.json' beside ITEM's transcript, or nil."
  (when-let* ((source (agent-panel-item-source item))
              (file (file-truename source))
              ((string-suffix-p ".jsonl" file)))
    (concat (string-remove-suffix ".jsonl" file) ".meta.json")))

(defun agent-panel-claude--read-json (file)
  "FILE's JSON object, or nil."
  (when (and file (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (agent-panel--read-json-line (buffer-string)))))

(defun agent-panel-claude--shell-exit (item)
  "ITEM's status from the end of its shell's output, or nil."
  (when-let* ((source (agent-panel-item-source item))
              (tail (agent-panel--file-tail source 200))
              ((string-match "\\[\\(?:exited with code \\([0-9]+\\)\\|killed\\)\\]\\s-*\\'" tail)))
    ;; Ended when the file was last written, not when the poll saw it.
    (cons (pcase (match-string 1 tail)
            ('nil 'stopped)
            ("0" 'done)
            (_ 'failed))
          (agent-panel--file-mtime source))))

(defun agent-panel-claude--squash (text)
  "TEXT, quotes, backslashes and space dropped: how a ps line is matched."
  (replace-regexp-in-string "[\"'\\\\[:space:]]+" "" text))

(defun agent-panel-claude--command-key (command)
  "COMMAND's start, squashed, to find it in a ps line."
  (let ((key (agent-panel-claude--squash (or command ""))))
    (string-limit key 40)))

(defun agent-panel-claude--shell-alive (item context)
  "Whether ITEM's shell runs, from CONTEXT's ps: t, nil, or `unknown'."
  (let ((under (plist-get context :under))
        (key (agent-panel-claude--command-key (agent-panel-item-command item))))
    (if (or (not (plist-get context :ps)) (string-empty-p key))
        'unknown
      (and (seq-some (lambda (args)
                       (and (string-search agent-panel-claude-shell-marker args)
                            (string-search key (agent-panel-claude--squash args))))
                     under)
           t))))

(defun agent-panel-claude--poll (item context)
  "ITEM's end, if it came: from its `.meta.json' or its shell, with CONTEXT."
  (pcase (agent-panel-item-kind item)
    ('subagent
     (when-let* ((meta (agent-panel-claude--read-json (agent-panel-claude--meta-file item))))
       (cond ((map-elt meta 'stoppedByUser) 'stopped)
             ((map-elt meta 'finished) 'done))))
    ('shell
     (or (agent-panel-claude--shell-exit item)
         (pcase (agent-panel-claude--shell-alive item context)
           ('t (setf (agent-panel-item-alive-seen item) t) nil)
           ;; Gone, once seen: never before, a quoting we can't match.
           ('nil (when (agent-panel-item-alive-seen item) 'done)))))))

(defun agent-panel-claude--session-dir (item)
  "The directory of ITEM's Claude session, or nil."
  (when-let* ((buffer (agent-panel-item-session item))
              ((buffer-live-p buffer))
              ;; No id yet while the session starts.
              (id (condition-case nil (agent-shell-session-id :shell-buffer buffer) (error nil))))
    (car (file-expand-wildcards
          (expand-file-name (concat "projects/*/" id)
                            (or (getenv "CLAUDE_CONFIG_DIR") "~/.claude"))))))

(defun agent-panel-claude--source (item)
  "ITEM's transcript, when it is a foreground subagent: by its tool-call id."
  (when (eq (agent-panel-item-kind item) 'subagent)
    (when-let* ((dir (agent-panel-claude--session-dir item)))
      (seq-some (lambda (meta-file)
                  (when (equal (map-elt (agent-panel-claude--read-json meta-file) 'toolUseId)
                               (agent-panel-item-id item))
                    (concat (string-remove-suffix ".meta.json" meta-file) ".jsonl")))
                (file-expand-wildcards (expand-file-name "subagents/*.meta.json" dir))))))

(defconst agent-panel-claude--summary-keys '(command description file_path pattern path query url prompt)
  "The input fields that name a Claude tool call, the first one present.")

(defun agent-panel-claude--prompt (text)
  "Show TEXT, a user message: the first is the prompt; skip system tags."
  (cond ((string-prefix-p "<" text))
        ((= (buffer-size) 0) (agent-panel-follow--entry "prompt" text))
        (t (agent-panel-follow--insert (concat text "\n")))))

(defun agent-panel-claude--record (_item record)
  "Show RECORD, a line of a subagent's transcript."
  (let ((content (map-nested-elt record '(message content))))
    (pcase (map-elt record 'type)
      ("user"
       (if (stringp content)
           (agent-panel-claude--prompt content)
         (dolist (part content)
           (pcase (map-elt part 'type)
             ("tool_result"
              (agent-panel-follow--result (map-elt part 'tool_use_id)
                                          (agent-panel-follow--text (map-elt part 'content))))
             ("text" (agent-panel-claude--prompt (map-elt part 'text)))))))
      ("assistant"
       (dolist (part (if (listp content) content))
         (pcase (map-elt part 'type)
           ("text" (agent-panel-follow--insert (concat (string-trim (map-elt part 'text)) "\n\n")))
           ("tool_use"
            (agent-panel-follow--entry
             (concat (map-elt part 'name) "  "
                     (agent-panel-follow--summary (map-elt part 'input) agent-panel-claude--summary-keys))
             nil (map-elt part 'id)))))))))

(setf (alist-get 'claude agent-panel-extras)
      (list :update #'agent-panel-claude--update
            :classify #'agent-panel-claude--classify
            :poll #'agent-panel-claude--poll
            :source #'agent-panel-claude--source
            :record #'agent-panel-claude--record))

(provide 'agent-panel-claude)
;;; agent-panel-claude.el ends here
