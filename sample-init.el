;;; init.el --- minimal Zenith bootstrap  -*- lexical-binding: t; -*-

;; No splash / scratch message fighting Zenith's layout on startup.
(setq inhibit-startup-screen t
      initial-scratch-message nil
      inhibit-startup-echo-area-message (user-login-name))

;; Frame quality: resize by pixel, not by whole character cells.  Without this
;; the frame height rarely divides evenly by the line height, so the terminal/WM
;; clips the LAST line -- which is the minibuffer/echo area (the "message strip
;; gets cut off" symptom).  Pixelwise resize lets the minibuffer always fit.
(setq frame-resize-pixelwise t
      window-resize-pixelwise t)
(setq-default line-spacing nil)

;; Package archives (for vterm, the agent panel's terminal).
(require 'package)
(add-to-list 'package-archives '("melpa" . "https://melpa.org/packages/") t)
(package-initialize)

;; Zenith: a clean, Zed-like IDE powered by agentty.
(add-to-list 'load-path (expand-file-name "zenith" user-emacs-directory))
(require 'zenith)

;; Fleury theme (warm bronze/amber, by Ayush Bhat) -- 1ay1/fleury-emacs-theme.
(add-to-list 'custom-theme-load-path
             (expand-file-name "themes/fleury" user-emacs-directory))
(load-theme 'fleury t)

;; Enable AFTER startup finishes, so Emacs's own startup window setup doesn't
;; clobber Zenith's docks.  `emacs-startup-hook' runs after the frame + initial
;; buffers are in place.
(add-hook 'emacs-startup-hook
          (lambda ()
            (zenith-mode 1)
            ;; Keep point in the Explorer (file tree) on startup.
            (when-let ((w (zenith-layout-window 'explorer)))
              (select-window w))))

;;; init.el ends here
