;;; agentty-keys.el --- The one place keybindings live  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Zed-style keymap for `agentty-mode'.  Single owner of agentty bindings.

;;; Code:

(defvar agentty-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "C-p")       #'agentty-find-file)          ; Zed: Cmd-P
    (define-key m (kbd "C-S-p")     #'agentty-palette)            ; Zed: Cmd-Shift-P
    (define-key m (kbd "C-S-f")     #'agentty-search)             ; Zed: Cmd-Shift-F
    (define-key m (kbd "C-S-o")     #'agentty-goto-symbol)        ; Zed: Cmd-Shift-O
    (define-key m (kbd "C-S-b")     #'agentty-switch-buffer)      ; buffer switcher
    (define-key m (kbd "C-c a l")   #'agentty-lines-toggle-relative) ; hybrid↔absolute
    (define-key m (kbd "C-c a T")   #'agentty-theme-pick)         ; pick a color theme
    (define-key m (kbd "C-c a ]")   #'agentty-theme-next)         ; next theme
    (define-key m (kbd "C-c a [")   #'agentty-theme-previous)     ; previous theme
    (define-key m (kbd "C-c a R")   #'agentty-theme-random)       ; surprise me
    (define-key m (kbd "C-b")       #'agentty-explorer-toggle)    ; Zed: Cmd-B
    (define-key m (kbd "C-\\")      #'agentty-toggle)       ; agent panel
    (define-key m (kbd "C-S-e")     #'agentty-explorer-reveal)    ; reveal in tree
    (define-key m (kbd "C-c a a")   #'agentty-toggle)
    (define-key m (kbd "C-c a r")   #'agentty-restart)
    (define-key m (kbd "C-c a t")   #'agentty-follow-along-toggle)
    (define-key m (kbd "C-c a g")   #'agentty-follow-visit-last)
    (define-key m (kbd "C-c a s")   #'agentty-send-region)
    (define-key m (kbd "C-c a d")   #'agentty-send-defun)
    (define-key m (kbd "C-c a f")   #'agentty-send-buffer)
    (define-key m (kbd "C-c o")     #'agentty-workspace-open)
    m)
  "Keymap for `agentty-mode'.")

(provide 'agentty-keys)
;;; agentty-keys.el ends here
