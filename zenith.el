;;; zenith.el --- A clean, Zed-like IDE for Emacs, powered by agentty  -*- lexical-binding: t; -*-

;; Copyright (C) 2025 1ay1
;; Author: 1ay1
;; URL: https://github.com/1ay1/zenith
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, convenience, project

;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;;
;; Zenith turns Emacs into a clean, Zed-like IDE.  Three docks:
;;
;;   +-----------+----------------------+-----------------+
;;   | Explorer  |        Editor        |  Agent (agentty)|
;;   | file tree |      your buffers    |  agentty TUI    |
;;   +-----------+----------------------+-----------------+
;;
;; Built on standard Emacs libraries; vterm is used for the Agent dock only
;; (the one terminal that renders agentty's animated TUI faithfully).  When the
;; agent touches a file it emits a private OSC that Zenith intercepts to open
;; the file natively -- follow-along, not a chat box.
;;
;; Usage:
;;   (require 'zenith)
;;   (zenith-mode 1)        ; global; opens the Explorer on the current project
;;
;; Keys (Zed-like): C-p find file, C-S-p palette, C-b toggle Explorer,
;; C-\\ toggle Agent, C-S-e reveal file in Explorer.

;;; Code:

(require 'zenith-workspace)
(require 'zenith-install)
(require 'zenith-layout)
(require 'zenith-explorer)
(require 'zenith-agent)
(require 'zenith-nav)
(require 'zenith-theme)
(require 'zenith-keys)

(defgroup zenith nil
  "A clean, Zed-like IDE for Emacs, powered by agentty."
  :group 'tools :prefix "zenith-")

(defcustom zenith-open-explorer-on-start t
  "When non-nil, `zenith-mode' opens the Explorer dock."
  :type 'boolean :group 'zenith)

(defcustom zenith-auto-reveal t
  "When non-nil, keep the Explorer selection synced to the current file."
  :type 'boolean :group 'zenith)

(defvar zenith--file-notify nil "Filenotify handle for tree auto-refresh.")

(defun zenith--after-find-file ()
  "Keep the Explorer in sync when the user opens a file."
  (when (and zenith-auto-reveal
             (buffer-file-name)
             (zenith-layout-visible-p 'explorer))
    (ignore-errors (zenith-explorer-reveal))))

(defun zenith--watch-workspace ()
  "Watch the workspace root so the tree refreshes on external changes."
  (when zenith--file-notify
    (ignore-errors (file-notify-rm-watch zenith--file-notify))
    (setq zenith--file-notify nil))
  (when-let ((root zenith-workspace-root))
    (setq zenith--file-notify
          (ignore-errors
            (file-notify-add-watch
             root '(change)
             (lambda (_ev) (ignore-errors (zenith-explorer-refresh))))))))

;;;###autoload
(define-minor-mode zenith-mode
  "Global minor mode: a clean, Zed-like IDE layout powered by agentty."
  :global t
  :lighter " Zenith"
  :keymap zenith-mode-map
  (if zenith-mode
      (progn
        (zenith-workspace-ensure)
        (zenith-theme-apply)
        (add-hook 'find-file-hook #'zenith--after-find-file)
        (add-hook 'zenith-workspace-change-hook #'zenith--watch-workspace)
        (zenith--watch-workspace)
        (when zenith-open-explorer-on-start
          (zenith-explorer-show)))
    (remove-hook 'find-file-hook #'zenith--after-find-file)
    (remove-hook 'zenith-workspace-change-hook #'zenith--watch-workspace)
    (when zenith--file-notify
      (ignore-errors (file-notify-rm-watch zenith--file-notify))
      (setq zenith--file-notify nil))
    (zenith-layout-hide 'explorer)
    (zenith-layout-hide 'agent)
    (zenith-theme-restore)))

;;;###autoload
(defun zenith (&optional dir)
  "Open Zenith on DIR (or the current project) and enable `zenith-mode'."
  (interactive)
  (when dir (zenith-workspace-open dir))
  (zenith-mode 1)
  (zenith-explorer-show))

(provide 'zenith)
;;; zenith.el ends here
