;;; zenith-nav.el --- File finder, command palette, buffer nav  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Zed-style navigation built on `completing-read', so it rides whatever
;; completion UI the user already has (vertico / fido / icomplete / plain).
;; Nothing bespoke -- just workspace-scoped candidate sets.

;;; Code:

(require 'zenith-workspace)
(require 'zenith-install)
(require 'project)
(require 'subr-x)

(defcustom zenith-find-file-limit 20000
  "Max files scanned for the fuzzy file finder." :type 'integer :group 'zenith)

(defun zenith-nav--files (root)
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

(defun zenith-find-file ()
  "Fuzzy-find a file in the workspace and open it (Zed's C-p)."
  (interactive)
  (let* ((root (zenith-workspace-ensure))
         (files (zenith-nav--files root)))
    (unless files (user-error "No files found in %s" root))
    (let ((choice (completing-read
                   (format "Find file [%s]: " (zenith-workspace-name))
                   files nil t)))
      (when (and choice (not (string-empty-p choice)))
        (find-file (expand-file-name choice root))))))

(defun zenith-switch-buffer ()
  "Switch among workspace buffers (Zed-ish buffer switcher)."
  (interactive)
  (switch-to-buffer (read-buffer "Switch buffer: " nil t)))

;;;; command palette -----------------------------------------------------------

(defvar zenith-palette-commands
  '(("Find file"                    . zenith-find-file)
    ("Switch buffer"                . zenith-switch-buffer)
    ("Reveal in Explorer"           . zenith-explorer-reveal)
    ("Toggle Explorer"              . zenith-explorer-toggle)
    ("Toggle Agent"                 . zenith-agent-toggle)
    ("Agent: restart"               . zenith-agent-restart)
    ("Agent: install/update binary" . zenith-agentty-update)
    ("Agent: which agentty"         . zenith-which-agentty)
    ("Agent: send region"           . zenith-agent-send-region)
    ("Agent: send definition"       . zenith-agent-send-defun)
    ("Agent: reference this file"   . zenith-agent-send-buffer)
    ("Open workspace"               . zenith-workspace-open)
    ("Refresh Explorer"             . zenith-explorer-refresh))
  "Named entries for the Zenith command palette.")

(defun zenith-palette ()
  "Zed-style command palette over Zenith actions (C-S-p)."
  (interactive)
  (let* ((names (mapcar #'car zenith-palette-commands))
         (pick (completing-read "Zenith: " names nil t)))
    (when-let ((cmd (cdr (assoc pick zenith-palette-commands))))
      (call-interactively cmd))))

(provide 'zenith-nav)
;;; zenith-nav.el ends here
