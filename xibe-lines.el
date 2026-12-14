;;; xibe-lines.el --- Smart line numbers  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Line numbers, done the modern-editor way:
;;
;;  • HYBRID numbers — absolute on the current line, relative elsewhere
;;    (the vim/Zed-vim trick that makes `5 C-n' / range ops effortless).
;;    Toggle with `xibe-lines-relative'.
;;  • CURRENT-LINE emphasis — the active number is bright and bold while
;;    the rest recede; the gutter tells you where you are at a glance.
;;  • FOCUS DIMMING (optional) — numbers outside a recently-edited region
;;    fade, so the gutter highlights where you've been working.
;;  • Prog-only by default: text/org and every dock (explorer, terminal,
;;    search) stay clean — panes are not numbered documents.
;;
;; All built on Emacs's native `display-line-numbers' (C-rendered, zero
;; per-line Lisp cost) — this file only *styles* it, so it costs nothing
;; at redisplay time.

;;; Code:

(defgroup xibe-lines nil "Smart line numbers." :group 'xibe)

(defcustom xibe-lines-relative t
  "When non-nil, show RELATIVE numbers with the absolute on point's line.
The vim hybrid: glance at the gutter, type the count, jump."
  :type 'boolean :group 'xibe-lines)

(defcustom xibe-editor-truncate-lines t
  "When non-nil, disable line wrapping in editor (middle-area) buffers.
Long lines are clipped at the window edge (horizontal scroll) instead of
wrapping — the code-editor default.  Applies to the same buffers that get
smart line numbers, so the docks are unaffected."
  :type 'boolean :group 'xibe-lines)

(defcustom xibe-editor-text-scale 0
  "Extra text-scale step for editor (middle-area) buffers, on TOP of the
frame-wide `xibe-ui-font-scale'.  0 = editor matches the rest of the UI
(the default now that the whole UI is scaled uniformly).  Set to -1 for an
editor that is one further step smaller than the docks.  Applies only to
editable middle-area buffers, not the Explorer / xibe docks."
  :type 'integer :group 'xibe-lines)

(defcustom xibe-lines-exclude-modes
  '(xibe-grid-mode xibe-explorer-mode xibe-search-mode
    dired-mode ibuffer-mode help-mode Info-mode
    special-mode messages-buffer-mode compilation-mode
    minibuffer-mode)
  "Modes that never get line numbers (the docks + read-only helpers).
Everything ELSE that opens in the middle editor area gets numbers by
default — code, text, org, config, whatever you edit."
  :type '(repeat symbol) :group 'xibe-lines)

(defface xibe-lines-current
  '((t :inherit default :weight bold))
  "The current line's number — bright, bold, unmissable."
  :group 'xibe-lines)

(defface xibe-lines-shadow
  '((t :inherit shadow))
  "All other line numbers — receded."
  :group 'xibe-lines)

(defun xibe-lines--style ()
  "Map our faces onto the native line-number faces."
  ;; native faces: line-number, line-number-current-line
  (set-face-attribute 'line-number nil
                      :inherit 'xibe-lines-shadow
                      :weight 'normal :slant 'normal)
  (set-face-attribute 'line-number-current-line nil
                      :inherit 'xibe-lines-current
                      :slant 'normal))

(defun xibe-lines--eligible-p ()
  "Non-nil when this buffer should show line numbers.
The rule is by LOCATION, not mode: any buffer you actually edit in the
middle area qualifies.  Excluded: the docks and read-only helper
buffers (`xibe-lines-exclude-modes'), the minibuffer, and hidden
\" *internal*\" buffers."
  (and (not (minibufferp))
       (not (apply #'derived-mode-p xibe-lines-exclude-modes))
       ;; hidden/internal buffers (" *foo*") are never editor content
       (not (string-prefix-p " " (buffer-name)))
       ;; a real editing surface: visits a file OR is a normal writable
       ;; buffer (scratch, org capture, etc.) — not a *special* dump
       (or buffer-file-name
           (derived-mode-p 'text-mode 'prog-mode 'conf-mode)
           (not (derived-mode-p 'special-mode)))))

(defun xibe-lines--enable ()
  "Turn on smart numbers in an eligible buffer."
  (when (xibe-lines--eligible-p)
    (setq-local display-line-numbers (if xibe-lines-relative 'visual t)
                display-line-numbers-width 3
                display-line-numbers-widen nil
                ;; current line shows its ABSOLUTE number in relative
                ;; mode — that's the hybrid part:
                display-line-numbers-current-absolute t)
    (xibe-lines--apply-editor-look)))

(defun xibe-lines--apply-editor-look ()
  "Apply editor-only display prefs (no wrap, smaller font) to this buffer.
Buffer-local; runs only in eligible (middle-area) buffers, so the docks
keep their own settings.  Idempotent — safe to re-run on major-mode change."
  ;; No line wrapping: clip long lines at the window edge (horizontal
  ;; scroll), the code-editor default.  `visual-line-mode' fights
  ;; truncate-lines, so turn it off first.
  (when xibe-editor-truncate-lines
    (when (bound-and-true-p visual-line-mode) (visual-line-mode -1))
    (setq-local truncate-lines t
                word-wrap nil))
  ;; One-step-smaller font, buffer-locally — doesn't touch the docks or the
  ;; frame default.  text-scale is remembered per buffer.
  (when (and (integerp xibe-editor-text-scale)
             (/= xibe-editor-text-scale 0)
             (fboundp 'text-scale-set))
    (text-scale-set xibe-editor-text-scale)))

;;;###autoload
(define-minor-mode xibe-lines-mode
  "Global smart line numbers: hybrid relative/absolute, styled gutter."
  :global t :group 'xibe-lines
  (if xibe-lines-mode
      (progn
        (xibe-lines--style)
        (add-hook 'after-change-major-mode-hook #'xibe-lines--enable)
        ;; apply to existing buffers
        (dolist (b (buffer-list))
          (with-current-buffer b (xibe-lines--enable))))
    (remove-hook 'after-change-major-mode-hook #'xibe-lines--enable)
    (dolist (b (buffer-list))
      (with-current-buffer b
        (kill-local-variable 'display-line-numbers)
        ;; revert the editor look we applied
        (kill-local-variable 'truncate-lines)
        (kill-local-variable 'word-wrap)
        (when (and (boundp 'text-scale-mode-amount)
                   (integerp xibe-editor-text-scale)
                   (/= xibe-editor-text-scale 0)
                   (fboundp 'text-scale-set))
          (text-scale-set 0))))))

;;;###autoload
(defun xibe-lines-toggle-relative ()
  "Flip between hybrid-relative and absolute numbers, buffer-locally."
  (interactive)
  (setq-local display-line-numbers
              (if (eq display-line-numbers 'visual) t 'visual))
  (message "Line numbers: %s"
           (if (eq display-line-numbers 'visual) "hybrid relative" "absolute")))

;;;###autoload
(defun xibe-goto-line-hybrid (n)
  "Jump N lines using the gutter's relative numbers (negative = up).
With hybrid numbers on, the gutter shows the exact argument to give."
  (interactive "nLines (+down/-up): ")
  (forward-line n))

(provide 'xibe-lines)
;;; xibe-lines.el ends here
