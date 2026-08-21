;;; agentty-theme.el --- Modeline + face polish for the Zed feel  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Small, optional cosmetic layer: a minimal modeline and clean editor tabs so
;; the frame reads like Zed.  No color theme is imposed -- it inherits the
;; user's, only tightening chrome.  Toggled by `agentty-theme-apply' /
;; `agentty-theme-restore', which `agentty-mode' calls.

;;; Code:

(require 'tab-line nil t)

(defcustom agentty-tabs t
  "When non-nil, show Zed-style editor tabs via `tab-line-mode'."
  :type 'boolean :group 'agentty)

(defcustom agentty-minimal-modeline t
  "When non-nil, use a compact agentty modeline in editor buffers."
  :type 'boolean :group 'agentty)

(defvar agentty-theme--saved nil "Saved settings for restore.")

(defun agentty-theme--branch ()
  "Current git branch, cached per buffer (cheap modeline)."
  (or (and (boundp 'agentty-theme--branch-cache) agentty-theme--branch-cache)
      (setq-local agentty-theme--branch-cache
                  (or (when-let* ((f (or buffer-file-name default-directory))
                                  (b (ignore-errors
                                       (car (process-lines
                                             "git" "-C"
                                             (file-name-directory (expand-file-name f))
                                             "rev-parse" "--abbrev-ref" "HEAD")))))
                        (concat " " b))   ; git-branch glyph if font has it
                      ""))))

(defun agentty-theme--breadcrumb ()
  "Workspace-relative path of the current file (Zed's breadcrumb)."
  (if-let* ((f buffer-file-name)
            (root (and (boundp 'agentty-workspace-root)
                       agentty-workspace-root)))
      (if (string-prefix-p root (expand-file-name f))
          (string-join (split-string (file-relative-name f root) "/") " › ")
        (buffer-name))
    (buffer-name)))

(defun agentty-theme--mode-line ()
  "A compact Zed-ish modeline: ● name › path • branch • ln:col • mode."
  '("%e" " "
    (:eval (if (buffer-modified-p) (propertize "● " 'face 'warning) "  "))
    (:eval (propertize (agentty-theme--breadcrumb) 'face 'mode-line-buffer-id))
    "  "
    (:eval (propertize (agentty-theme--branch) 'face 'shadow))
    "  "
    (:eval (propertize (format "%d:%d" (line-number-at-pos) (current-column))
                       'face 'shadow))
    "  "
    (:eval (propertize (format-mode-line mode-name) 'face 'shadow))
    "  "
    (:eval (when (fboundp 'agentty-workspace-name)
             (when-let ((n (agentty-workspace-name)))
               (propertize (concat " " n) 'face 'shadow))))))

(defun agentty-theme-apply ()
  "Apply agentty cosmetic tweaks."
  (unless agentty-theme--saved
    (setq agentty-theme--saved
          (list :tab-line global-tab-line-mode
                :ml (default-value 'mode-line-format))))
  (when (and agentty-tabs (fboundp 'global-tab-line-mode))
    (global-tab-line-mode 1))
  (when agentty-minimal-modeline
    (setq-default mode-line-format (agentty-theme--mode-line))))

(defun agentty-theme-restore ()
  "Undo agentty cosmetic tweaks."
  (when agentty-theme--saved
    (when (fboundp 'global-tab-line-mode)
      (global-tab-line-mode (if (plist-get agentty-theme--saved :tab-line) 1 -1)))
    (setq-default mode-line-format (plist-get agentty-theme--saved :ml))
    (setq agentty-theme--saved nil)))

(provide 'agentty-theme)
;;; agentty-theme.el ends here
