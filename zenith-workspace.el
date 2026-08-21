;;; zenith-workspace.el --- Workspace/project root model  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Single source of truth for "what project are we in".  Every other Zenith
;; module reads `zenith-workspace-root'; none re-derives it.  Built on the
;; standard project.el so it honours the user's existing project setup.

;;; Code:

(require 'project)

(defvar zenith-workspace-root nil
  "Absolute path of the active Zenith workspace, or nil.
Owned here; read-only elsewhere.  Always ends in a slash.")

(defvar zenith-workspace-change-hook nil
  "Run (with no args) after `zenith-workspace-root' changes.")

(defun zenith-workspace--detect (&optional dir)
  "Best-effort project root for DIR (default `default-directory')."
  (let* ((dir (or dir default-directory))
         (pr (project-current nil dir)))
    (cond
     (pr (expand-file-name (project-root pr)))
     ((and dir (file-directory-p dir)) (expand-file-name dir))
     (t (expand-file-name default-directory)))))

(defun zenith-workspace-set (root)
  "Set the active workspace to ROOT and notify listeners."
  (let ((root (file-name-as-directory (expand-file-name root))))
    (unless (equal root zenith-workspace-root)
      (setq zenith-workspace-root root)
      (run-hooks 'zenith-workspace-change-hook)))
  zenith-workspace-root)

(defun zenith-workspace-ensure ()
  "Return the active workspace, detecting one if unset."
  (or zenith-workspace-root
      (zenith-workspace-set (zenith-workspace--detect))))

(defun zenith-workspace-open (dir)
  "Open DIR as the active workspace (interactive: prompt for a directory)."
  (interactive "DOpen workspace: ")
  (zenith-workspace-set (zenith-workspace--detect dir)))

(defun zenith-workspace-name ()
  "Short display name of the active workspace."
  (when zenith-workspace-root
    (file-name-nondirectory (directory-file-name zenith-workspace-root))))

(provide 'zenith-workspace)
;;; zenith-workspace.el ends here
