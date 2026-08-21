;;; agentty-nav.el --- File finder, command palette, buffer nav  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Zed-style navigation built on `completing-read', so it rides whatever
;; completion UI the user already has (vertico / fido / icomplete / plain).
;; Nothing bespoke -- just workspace-scoped candidate sets.

;;; Code:

(require 'agentty-workspace)
(require 'agentty-install)
(require 'project)
(require 'subr-x)

(defcustom agentty-find-file-limit 20000
  "Max files scanned for the fuzzy file finder." :type 'integer :group 'agentty)

(defun agentty-nav--files (root)
  "Workspace files under ROOT, project-aware, capped."
  (let ((pr (project-current nil root)))
    (if pr
        (project-files pr)
      ;; fallback: a bounded recursive walk honouring the Explorer ignores
      (let ((default-directory root))
        (split-string
         (with-output-to-string
           (ignore-errors
             (call-process "git" nil standard-output nil
                           "-C" root "ls-files" "--cached" "--others"
                           "--exclude-standard")))
         "\n" t)))))

(defun agentty-find-file ()
  "Fuzzy-find a file in the workspace and open it (Zed's C-p)."
  (interactive)
  (let* ((root (agentty-workspace-ensure))
         (files (agentty-nav--files root)))
    (unless files (user-error "No files found in %s" root))
    (let ((choice (completing-read
                   (format "Find file [%s]: " (agentty-workspace-name))
                   files nil t)))
      (when (and choice (not (string-empty-p choice)))
        (find-file (expand-file-name choice root))))))

(defun agentty-switch-buffer ()
  "Switch among workspace buffers (Zed-ish buffer switcher)."
  (interactive)
  (switch-to-buffer (read-buffer "Switch buffer: " nil t)))

;;;; command palette -----------------------------------------------------------

(defvar agentty-palette-commands
  '(("Find file"                    . agentty-find-file)
    ("Switch buffer"                . agentty-switch-buffer)
    ("Reveal in Explorer"           . agentty-explorer-reveal)
    ("Toggle Explorer"              . agentty-explorer-toggle)
    ("Toggle Agent"                 . agentty-toggle)
    ("Agent: restart"               . agentty-restart)
    ("Agent: install/update binary" . agentty-update)
    ("Agent: which agentty"         . agentty-which)
    ("Agent: send region"           . agentty-send-region)
    ("Agent: send definition"       . agentty-send-defun)
    ("Agent: reference this file"   . agentty-send-buffer)
    ("Open workspace"               . agentty-workspace-open)
    ("Refresh Explorer"             . agentty-explorer-refresh))
  "Named entries for the agentty command palette.")

(defun agentty-palette ()
  "Zed-style command palette over agentty actions (C-S-p)."
  (interactive)
  (let* ((names (mapcar #'car agentty-palette-commands))
         (pick (completing-read "agentty: " names nil t)))
    (when-let ((cmd (cdr (assoc pick agentty-palette-commands))))
      (call-interactively cmd))))

(provide 'agentty-nav)
;;; agentty-nav.el ends here
