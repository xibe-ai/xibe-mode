;;; xibe-workspace.el --- Workspace/project root model  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Single source of truth for "what project are we in".  Every other xibe
;; module reads `xibe-workspace-root'; none re-derives it.  Built on the
;; standard project.el so it honours the user's existing project setup.

;;; Code:

(require 'project)

(defvar xibe-workspace-root nil
  "Absolute path of the active xibe workspace, or nil.
Owned here; read-only elsewhere.  Always ends in a slash.")

(defvar xibe-workspace-change-hook nil
  "Run (with no args) after `xibe-workspace-root' changes.")

(defun xibe-workspace--detect (&optional dir)
  "Best-effort project root for DIR (default `default-directory')."
  (let* ((dir (or dir default-directory))
         (pr (project-current nil dir)))
    (cond
     (pr (expand-file-name (project-root pr)))
     ((and dir (file-directory-p dir)) (expand-file-name dir))
     (t (expand-file-name default-directory)))))

(defun xibe-workspace-set (root)
  "Set the active workspace to ROOT and notify listeners."
  (let ((root (file-name-as-directory (expand-file-name root))))
    (unless (equal root xibe-workspace-root)
      (setq xibe-workspace-root root)
      (run-hooks 'xibe-workspace-change-hook)))
  xibe-workspace-root)

(defun xibe-workspace-ensure ()
  "Return the active workspace, detecting one if unset."
  (or xibe-workspace-root
      (xibe-workspace-set (xibe-workspace--detect))))

(defun xibe-workspace-open (dir)
  "Open DIR as the active workspace (interactive: prompt for a directory)."
  (interactive "DOpen workspace: ")
  (xibe-workspace-set (xibe-workspace--detect dir)))

(defun xibe-workspace-name ()
  "Short display name of the active workspace."
  (when xibe-workspace-root
    (file-name-nondirectory (directory-file-name xibe-workspace-root))))

(provide 'xibe-workspace)
;;; xibe-workspace.el ends here
