;;; agentty.el --- A clean, Zed-like IDE for Emacs, powered by agentty  -*- lexical-binding: t; -*-

;; Copyright (C) 2025 Ayush Bhat
;; Author: Ayush Bhat <tfeayush@gmail.com>
;; URL: https://github.com/1ay1/agentty-mode
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, convenience, project

;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;;
;; agentty turns Emacs into a clean, Zed-like IDE.  Three docks:
;;
;;   +-----------+----------------------+-----------------+
;;   | Explorer  |        Editor        |  Agent (agentty)|
;;   | file tree |      your buffers    |  agentty TUI    |
;;   +-----------+----------------------+-----------------+
;;
;; Built entirely on standard Emacs libraries.  The Agent dock renders
;; agentty's animated TUI natively from binary grid frames (agentty-grid.el
;; + a small dynamic module) -- no vterm, no external terminal dependency.
;; When the agent touches a file it emits a private OSC that we intercept to
;; open the file natively -- follow-along, not a chat box.
;;
;; Usage:
;;   (require 'agentty)
;;   (agentty-mode 1)        ; global; opens the Explorer + agentty on the project
;;
;; Keys (Zed-like): C-p find file, C-S-p palette, C-b toggle Explorer,
;; C-\\ toggle Agent, C-S-e reveal file in Explorer.

;;; Code:

(require 'agentty-workspace)
(require 'agentty-install)
(require 'agentty-layout)
(require 'agentty-explorer)
(require 'agentty-agent)
(require 'agentty-nav)
(require 'agentty-search)
(require 'agentty-lines)
(require 'agentty-theme)
(require 'agentty-colors)
(require 'agentty-keys)

(defgroup agentty nil
  "A clean, Zed-like IDE for Emacs, powered by agentty."
  :group 'tools :prefix "agentty-")

(defcustom agentty-open-explorer-on-start t
  "When non-nil, `agentty-mode' opens the Explorer dock."
  :type 'boolean :group 'agentty)

(defcustom agentty-open-agent-on-start t
  "When non-nil, `agentty-mode' opens the agentty (Agent) dock on start."
  :type 'boolean :group 'agentty)

(defcustom agentty-auto-reveal t
  "When non-nil, keep the Explorer selection synced to the current file."
  :type 'boolean :group 'agentty)

(defvar agentty--file-notify nil "Filenotify handle for tree auto-refresh.")

(defun agentty--after-find-file ()
  "Keep the Explorer in sync when the user opens a file."
  (when (and agentty-auto-reveal
             (buffer-file-name)
             (agentty-layout-visible-p 'explorer))
    (ignore-errors (agentty-explorer-reveal))))

(defun agentty--watch-workspace ()
  "Watch the workspace root so the tree refreshes on external changes."
  (when agentty--file-notify
    (ignore-errors (file-notify-rm-watch agentty--file-notify))
    (setq agentty--file-notify nil))
  (when-let ((root agentty-workspace-root))
    (setq agentty--file-notify
          (ignore-errors
            (file-notify-add-watch
             root '(change)
             (lambda (_ev) (ignore-errors (agentty-explorer-refresh))))))))

;;;###autoload
(define-minor-mode agentty-mode
  "Global minor mode: a clean, Zed-like IDE layout powered by agentty."
  :global t
  :lighter " agentty"
  :keymap agentty-mode-map
  (if agentty-mode
      (progn
        (agentty-workspace-ensure)
        (agentty-theme-apply)
        (when agentty-color-theme (agentty-colors-apply))
        (agentty-lines-mode 1)
        (add-hook 'find-file-hook #'agentty--after-find-file)
        (add-hook 'agentty-workspace-change-hook #'agentty--watch-workspace)
        (agentty--watch-workspace)
        (when agentty-open-explorer-on-start
          (agentty-explorer-show))
        (when agentty-open-agent-on-start
          (ignore-errors (agentty-show))))
    (remove-hook 'find-file-hook #'agentty--after-find-file)
    (remove-hook 'agentty-workspace-change-hook #'agentty--watch-workspace)
    (when agentty--file-notify
      (ignore-errors (file-notify-rm-watch agentty--file-notify))
      (setq agentty--file-notify nil))
    (agentty-layout-hide 'explorer)
    (agentty-layout-hide 'agent)
    (agentty-lines-mode -1)
    (agentty-colors-restore)
    (agentty-theme-restore)))

;;;###autoload
(defun agentty (&optional dir)
  "Open agentty on DIR (or the current project) and enable `agentty-mode'."
  (interactive)
  (when dir (agentty-workspace-open dir))
  (agentty-mode 1)
  (agentty-explorer-show))

(provide 'agentty)
;;; agentty.el ends here
