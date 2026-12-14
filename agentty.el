;;; agentty.el --- Obsolete names for xibe-mode (formerly agentty-mode)  -*- lexical-binding: t; -*-

;; Copyright (C) 2025 Ayush Bhat
;; Author: Ayush Bhat <tfeayush@gmail.com>
;; URL: https://github.com/xibe-ai/xibe-mode
;; Version: 0.2.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, convenience, project

;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;;
;; The terminal coding agent agentty is now named xibe, and this package
;; was renamed from agentty-mode to xibe-mode (see xibe.el).  This file
;; keeps existing configurations working:
;;
;;   (require 'agentty)             ; loads xibe and provides `agentty'
;;   (use-package agentty ...)      ; likewise
;;   M-x agentty / (agentty-mode 1) ; obsolete aliases of `xibe' / `xibe-mode'
;;
;; The public commands, user options, faces, and the main keymap keep
;; their old `agentty-' names as obsolete aliases.  Internal helpers are
;; NOT aliased.  Please migrate to the `xibe-' names.
;;
;; The variable aliases are defined BEFORE xibe is loaded, so a value set
;; with (setq agentty-foo ...) ahead of (require 'agentty) carries over to
;; `xibe-foo'.

;;; Code:

;;;; user options ---------------------------------------------------------------

(dolist (pair
         '(;; xibe.el
           (agentty-open-explorer-on-start . xibe-open-explorer-on-start)
           (agentty-open-agent-on-start    . xibe-open-agent-on-start)
           (agentty-auto-reveal            . xibe-auto-reveal)
           (agentty-mode                   . xibe-mode)
           (agentty-mode-map               . xibe-mode-map)
           ;; xibe-agent.el
           (agentty-program                . xibe-program)
           (agentty-args                   . xibe-args)
           (agentty-sandbox                . xibe-sandbox)
           (agentty-boundary               . xibe-boundary)
           (agentty-follow-along           . xibe-follow-along)
           (agentty-follow-along-events    . xibe-follow-along-events)
           (agentty-follow-along-pulse     . xibe-follow-along-pulse)
           (agentty-follow-along-steal-point . xibe-follow-along-steal-point)
           (agentty-follow-along-confine   . xibe-follow-along-confine)
           (agentty-buffer-name            . xibe-buffer-name)
           ;; xibe-install.el
           (agentty-version                . xibe-version)
           (agentty-repo                   . xibe-repo)
           (agentty-install-dir            . xibe-install-dir)
           (agentty-verify                 . xibe-verify)
           ;; xibe-layout.el
           (agentty-explorer-width         . xibe-explorer-width)
           (agentty-width                  . xibe-width)
           (agentty-explorer-side          . xibe-explorer-side)
           (agentty-side                   . xibe-side)
           ;; xibe-explorer.el
           (agentty-explorer-ignore        . xibe-explorer-ignore)
           (agentty-explorer-guide-char    . xibe-explorer-guide-char)
           (agentty-explorer-auto-refresh  . xibe-explorer-auto-refresh)
           ;; xibe-colors.el
           (agentty-color-theme            . xibe-color-theme)
           (agentty-colors-theme-agentty-pane . xibe-colors-theme-xibe-pane)
           ;; xibe-grid.el
           (agentty-grid-timer-delay       . xibe-grid-timer-delay)
           ;; xibe-lines.el
           (agentty-lines-mode             . xibe-lines-mode)
           (agentty-lines-relative         . xibe-lines-relative)
           (agentty-editor-truncate-lines  . xibe-editor-truncate-lines)
           (agentty-editor-text-scale      . xibe-editor-text-scale)
           (agentty-lines-exclude-modes    . xibe-lines-exclude-modes)
           ;; xibe-nav.el
           (agentty-find-file-limit        . xibe-find-file-limit)
           ;; xibe-search.el
           (agentty-search-rg-args         . xibe-search-rg-args)
           ;; xibe-theme.el
           (agentty-tabs                   . xibe-tabs)
           (agentty-minimal-modeline       . xibe-minimal-modeline)
           (agentty-block-cursor           . xibe-block-cursor)
           (agentty-ui-font-scale          . xibe-ui-font-scale)))
  (define-obsolete-variable-alias (car pair) (cdr pair) "0.2.0"))

;;;; faces ----------------------------------------------------------------------

(dolist (pair
         '((agentty-follow-mutate-face   . xibe-follow-mutate-face)
           (agentty-follow-read-face     . xibe-follow-read-face)
           (agentty-explorer-dir         . xibe-explorer-dir)
           (agentty-explorer-file        . xibe-explorer-file)
           (agentty-explorer-chevron     . xibe-explorer-chevron)
           (agentty-explorer-guide       . xibe-explorer-guide)
           (agentty-explorer-modified    . xibe-explorer-modified)
           (agentty-explorer-untracked   . xibe-explorer-untracked)
           (agentty-explorer-ignored     . xibe-explorer-ignored)
           (agentty-explorer-hover       . xibe-explorer-hover)
           (agentty-explorer-root        . xibe-explorer-root)
           (agentty-lines-current        . xibe-lines-current)
           (agentty-lines-shadow         . xibe-lines-shadow)
           (agentty-search-file          . xibe-search-file)
           (agentty-search-line-number   . xibe-search-line-number)
           (agentty-search-match         . xibe-search-match)
           (agentty-search-count         . xibe-search-count)))
  (define-obsolete-face-alias (car pair) (cdr pair) "0.2.0"))

;;;; commands -------------------------------------------------------------------

;;;###autoload
(define-obsolete-function-alias 'agentty #'xibe "0.2.0")
;;;###autoload
(define-obsolete-function-alias 'agentty-mode #'xibe-mode "0.2.0")

(dolist (pair
         '(;; xibe-agent.el
           (agentty-show                 . xibe-show)
           (agentty-toggle               . xibe-toggle)
           (agentty-restart              . xibe-restart)
           (agentty-send-region          . xibe-send-region)
           (agentty-send-defun           . xibe-send-defun)
           (agentty-send-buffer          . xibe-send-buffer)
           (agentty-follow-along-toggle  . xibe-follow-along-toggle)
           (agentty-follow-visit-last    . xibe-follow-visit-last)
           ;; xibe-install.el
           (agentty-install-agentty      . xibe-install-binary)
           (agentty-installed-p          . xibe-installed-p)
           (agentty-update               . xibe-update)
           (agentty-which                . xibe-which)
           ;; xibe-workspace.el
           (agentty-workspace-open       . xibe-workspace-open)
           ;; xibe-explorer.el
           (agentty-explorer-show        . xibe-explorer-show)
           (agentty-explorer-toggle      . xibe-explorer-toggle)
           (agentty-explorer-reveal      . xibe-explorer-reveal)
           (agentty-explorer-refresh     . xibe-explorer-refresh)
           ;; xibe-nav.el
           (agentty-find-file            . xibe-find-file)
           (agentty-switch-buffer        . xibe-switch-buffer)
           (agentty-goto-symbol          . xibe-goto-symbol)
           (agentty-palette              . xibe-palette)
           ;; xibe-search.el
           (agentty-search               . xibe-search)
           ;; xibe-colors.el
           (agentty-theme-pick           . xibe-theme-pick)
           (agentty-theme-next           . xibe-theme-next)
           (agentty-theme-previous       . xibe-theme-previous)
           (agentty-theme-random         . xibe-theme-random)
           ;; xibe-lines.el
           (agentty-lines-mode           . xibe-lines-mode)
           (agentty-lines-toggle-relative . xibe-lines-toggle-relative)
           (agentty-goto-line-hybrid     . xibe-goto-line-hybrid)
           ;; xibe-grid.el
           (agentty-grid-stats           . xibe-grid-stats)))
  (define-obsolete-function-alias (car pair) (cdr pair) "0.2.0"))

(require 'xibe)

(provide 'agentty)
;;; agentty.el ends here
