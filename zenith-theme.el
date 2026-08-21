;;; zenith-theme.el --- Modeline + face polish for the Zed feel  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Small, optional cosmetic layer: a minimal modeline and clean editor tabs so
;; the frame reads like Zed.  No color theme is imposed -- it inherits the
;; user's, only tightening chrome.  Toggled by `zenith-theme-apply' /
;; `zenith-theme-restore', which `zenith-mode' calls.

;;; Code:

(require 'tab-line nil t)

(defcustom zenith-tabs t
  "When non-nil, show Zed-style editor tabs via `tab-line-mode'."
  :type 'boolean :group 'zenith)

(defcustom zenith-minimal-modeline t
  "When non-nil, use a compact Zenith modeline in editor buffers."
  :type 'boolean :group 'zenith)

(defvar zenith-theme--saved nil "Saved settings for restore.")

(defun zenith-theme--mode-line ()
  "A compact Zed-ish modeline format."
  '("%e" " "
    (:eval (if (buffer-modified-p) "● " "  "))
    mode-line-buffer-identification
    "  "
    (:eval (when (fboundp 'zenith-workspace-name)
             (when-let ((n (zenith-workspace-name)))
               (propertize (concat "  " n) 'face 'shadow))))
    "  " mode-name))

(defun zenith-theme-apply ()
  "Apply Zenith cosmetic tweaks."
  (unless zenith-theme--saved
    (setq zenith-theme--saved
          (list :tab-line global-tab-line-mode
                :ml (default-value 'mode-line-format))))
  (when (and zenith-tabs (fboundp 'global-tab-line-mode))
    (global-tab-line-mode 1))
  (when zenith-minimal-modeline
    (setq-default mode-line-format (zenith-theme--mode-line))))

(defun zenith-theme-restore ()
  "Undo Zenith cosmetic tweaks."
  (when zenith-theme--saved
    (when (fboundp 'global-tab-line-mode)
      (global-tab-line-mode (if (plist-get zenith-theme--saved :tab-line) 1 -1)))
    (setq-default mode-line-format (plist-get zenith-theme--saved :ml))
    (setq zenith-theme--saved nil)))

(provide 'zenith-theme)
;;; zenith-theme.el ends here
