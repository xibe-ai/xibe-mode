;;; zenith-keys.el --- The one place keybindings live  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Zed-style keymap for `zenith-mode'.  Single owner of Zenith bindings.

;;; Code:

(defvar zenith-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "C-p")       #'zenith-find-file)          ; Zed: Cmd-P
    (define-key m (kbd "C-S-p")     #'zenith-palette)            ; Zed: Cmd-Shift-P
    (define-key m (kbd "C-b")       #'zenith-explorer-toggle)    ; Zed: Cmd-B
    (define-key m (kbd "C-\\")      #'zenith-agent-toggle)       ; agent panel
    (define-key m (kbd "C-S-e")     #'zenith-explorer-reveal)    ; reveal in tree
    (define-key m (kbd "C-c a a")   #'zenith-agent-toggle)
    (define-key m (kbd "C-c a r")   #'zenith-agent-restart)
    (define-key m (kbd "C-c a s")   #'zenith-agent-send-region)
    (define-key m (kbd "C-c a d")   #'zenith-agent-send-defun)
    (define-key m (kbd "C-c a f")   #'zenith-agent-send-buffer)
    (define-key m (kbd "C-c o")     #'zenith-workspace-open)
    m)
  "Keymap for `zenith-mode'.")

(provide 'zenith-keys)
;;; zenith-keys.el ends here
