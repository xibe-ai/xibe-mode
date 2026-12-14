;;; xibe.el --- A clean, Zed-like IDE for Emacs, powered by xibe  -*- lexical-binding: t; -*-

;; Copyright (C) 2025 Ayush Bhat
;; Author: Ayush Bhat <tfeayush@gmail.com>
;; URL: https://github.com/xibe-ai/xibe-mode
;; Version: 0.2.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, convenience, project

;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;;
;; xibe turns Emacs into a clean, Zed-like IDE.  Three docks:
;;
;;   +-----------+----------------------+-----------------+
;;   | Explorer  |        Editor        |  Agent (xibe)|
;;   | file tree |      your buffers    |  xibe TUI    |
;;   +-----------+----------------------+-----------------+
;;
;; Built entirely on standard Emacs libraries.  The Agent dock renders
;; xibe's animated TUI natively from binary grid frames (xibe-grid.el
;; + a small dynamic module) -- no vterm, no external terminal dependency.
;; When the agent touches a file it emits a private OSC that we intercept to
;; open the file natively -- follow-along, not a chat box.
;;
;; Usage:
;;   (require 'xibe)
;;   (xibe-mode 1)        ; global; opens the Explorer + xibe on the project
;;
;; Keys (Zed-like): C-p find file, C-S-p palette, C-b toggle Explorer,
;; C-\\ toggle Agent, C-S-e reveal file in Explorer.
;;
;; This package was formerly agentty-mode (xibe was formerly agentty).
;; agentty.el keeps `(require \='agentty)' and the old `agentty-*' command
;; and option names working as obsolete aliases.

;;; Code:

(require 'xibe-workspace)
(require 'xibe-install)
(require 'xibe-layout)
(require 'xibe-explorer)
(require 'xibe-agent)
(require 'xibe-nav)
(require 'xibe-search)
(require 'xibe-lines)
(require 'xibe-theme)
(require 'xibe-colors)
(require 'xibe-keys)

(defgroup xibe nil
  "A clean, Zed-like IDE for Emacs, powered by xibe."
  :group 'tools :prefix "xibe-")

(defcustom xibe-open-explorer-on-start t
  "When non-nil, `xibe-mode' opens the Explorer dock."
  :type 'boolean :group 'xibe)

(defcustom xibe-open-agent-on-start t
  "When non-nil, `xibe-mode' opens the xibe (Agent) dock on start."
  :type 'boolean :group 'xibe)

(defcustom xibe-auto-reveal t
  "When non-nil, keep the Explorer selection synced to the current file."
  :type 'boolean :group 'xibe)

(defvar xibe--file-notify nil "Filenotify handle for tree auto-refresh.")

(defun xibe--after-find-file ()
  "Keep the Explorer in sync when the user opens a file."
  (when (and xibe-auto-reveal
             (buffer-file-name)
             (xibe-layout-visible-p 'explorer))
    (ignore-errors (xibe-explorer-reveal))))

(defun xibe--watch-workspace ()
  "Watch the workspace root so the tree refreshes on external changes."
  (when xibe--file-notify
    (ignore-errors (file-notify-rm-watch xibe--file-notify))
    (setq xibe--file-notify nil))
  (when-let ((root xibe-workspace-root))
    (setq xibe--file-notify
          (ignore-errors
            (file-notify-add-watch
             root '(change)
             (lambda (_ev) (ignore-errors (xibe-explorer-refresh))))))))

;;;###autoload
(define-minor-mode xibe-mode
  "Global minor mode: a clean, Zed-like IDE layout powered by xibe."
  :global t
  :lighter " xibe"
  :keymap xibe-mode-map
  (if xibe-mode
      (progn
        (xibe-workspace-ensure)
        (xibe-theme-apply)
        (when xibe-color-theme (xibe-colors-apply))
        (xibe-lines-mode 1)
        (add-hook 'find-file-hook #'xibe--after-find-file)
        (add-hook 'xibe-workspace-change-hook #'xibe--watch-workspace)
        (xibe--watch-workspace)
        (when xibe-open-explorer-on-start
          (xibe-explorer-show))
        (when xibe-open-agent-on-start
          (ignore-errors (xibe-show))))
    (remove-hook 'find-file-hook #'xibe--after-find-file)
    (remove-hook 'xibe-workspace-change-hook #'xibe--watch-workspace)
    (when xibe--file-notify
      (ignore-errors (file-notify-rm-watch xibe--file-notify))
      (setq xibe--file-notify nil))
    (xibe-layout-hide 'explorer)
    (xibe-layout-hide 'agent)
    (xibe-lines-mode -1)
    (xibe-colors-restore)
    (xibe-theme-restore)))

;;;###autoload
(defun xibe (&optional dir)
  "Open xibe on DIR (or the current project) and enable `xibe-mode'."
  (interactive)
  (when dir (xibe-workspace-open dir))
  (xibe-mode 1)
  (xibe-explorer-show))

(provide 'xibe)
;;; xibe.el ends here
