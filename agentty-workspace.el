;;; agentty-workspace.el --- Workspace/project root model  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Single source of truth for "what project are we in".  Every other agentty
;; module reads `agentty-workspace-root'; none re-derives it.  Built on the
;; standard project.el so it honours the user's existing project setup.

;;; Code:

(require 'project)

(defvar agentty-workspace-root nil
  "Absolute path of the active agentty workspace, or nil.
Owned here; read-only elsewhere.  Always ends in a slash.")

(defvar agentty-workspace-change-hook nil
  "Run (with no args) after `agentty-workspace-root' changes.")

(defun agentty-workspace--detect (&optional dir)
  "Best-effort project root for DIR (default `default-directory')."
  (let* ((dir (or dir default-directory))
         (pr (project-current nil dir)))
    (cond
     (pr (expand-file-name (project-root pr)))
     ((and dir (file-directory-p dir)) (expand-file-name dir))
     (t (expand-file-name default-directory)))))

(defun agentty-workspace-set (root)
  "Set the active workspace to ROOT and notify listeners."
  (let ((root (file-name-as-directory (expand-file-name root))))
    (unless (equal root agentty-workspace-root)
      (setq agentty-workspace-root root)
      (run-hooks 'agentty-workspace-change-hook)))
  agentty-workspace-root)

(defun agentty-workspace-ensure ()
  "Return the active workspace, detecting one if unset."
  (or agentty-workspace-root
      (agentty-workspace-set (agentty-workspace--detect))))

(defun agentty-workspace-open (dir)
  "Open DIR as the active workspace (interactive: prompt for a directory)."
  (interactive "DOpen workspace: ")
  (agentty-workspace-set (agentty-workspace--detect dir)))

(defun agentty-workspace-name ()
  "Short display name of the active workspace."
  (when agentty-workspace-root
    (file-name-nondirectory (directory-file-name agentty-workspace-root))))

(provide 'agentty-workspace)
;;; agentty-workspace.el ends here
