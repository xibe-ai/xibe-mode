;;; xibe-keys.el --- The one place keybindings live  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Zed-style keymap for `xibe-mode'.  Single owner of xibe bindings.

;;; Code:

(defvar xibe-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "C-p")       #'xibe-find-file)          ; Zed: Cmd-P
    (define-key m (kbd "C-S-p")     #'xibe-palette)            ; Zed: Cmd-Shift-P
    (define-key m (kbd "C-S-f")     #'xibe-search)             ; Zed: Cmd-Shift-F
    (define-key m (kbd "C-S-o")     #'xibe-goto-symbol)        ; Zed: Cmd-Shift-O
    (define-key m (kbd "C-S-b")     #'xibe-switch-buffer)      ; buffer switcher
    (define-key m (kbd "C-c a l")   #'xibe-lines-toggle-relative) ; hybrid↔absolute
    (define-key m (kbd "C-c a T")   #'xibe-theme-pick)         ; pick a color theme
    (define-key m (kbd "C-c a ]")   #'xibe-theme-next)         ; next theme
    (define-key m (kbd "C-c a [")   #'xibe-theme-previous)     ; previous theme
    (define-key m (kbd "C-c a R")   #'xibe-theme-random)       ; surprise me
    (define-key m (kbd "C-b")       #'xibe-explorer-toggle)    ; Zed: Cmd-B
    (define-key m (kbd "C-\\")      #'xibe-toggle)       ; agent panel
    (define-key m (kbd "C-S-e")     #'xibe-explorer-reveal)    ; reveal in tree
    (define-key m (kbd "C-c a a")   #'xibe-toggle)
    (define-key m (kbd "C-c a r")   #'xibe-restart)
    (define-key m (kbd "C-c a t")   #'xibe-follow-along-toggle)
    (define-key m (kbd "C-c a g")   #'xibe-follow-visit-last)
    (define-key m (kbd "C-c a s")   #'xibe-send-region)
    (define-key m (kbd "C-c a d")   #'xibe-send-defun)
    (define-key m (kbd "C-c a f")   #'xibe-send-buffer)
    (define-key m (kbd "C-c o")     #'xibe-workspace-open)
    m)
  "Keymap for `xibe-mode'.")

(provide 'xibe-keys)
;;; xibe-keys.el ends here
