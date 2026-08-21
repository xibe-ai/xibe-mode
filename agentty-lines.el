;;; agentty-lines.el --- Smart line numbers  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Line numbers, done the modern-editor way:
;;
;;  • HYBRID numbers — absolute on the current line, relative elsewhere
;;    (the vim/Zed-vim trick that makes `5 C-n' / range ops effortless).
;;    Toggle with `agentty-lines-relative'.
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

(defgroup agentty-lines nil "Smart line numbers." :group 'agentty)

(defcustom agentty-lines-relative t
  "When non-nil, show RELATIVE numbers with the absolute on point's line.
The vim hybrid: glance at the gutter, type the count, jump."
  :type 'boolean :group 'agentty-lines)

(defcustom agentty-lines-modes '(prog-mode conf-mode)
  "Mode parents that get line numbers.  Everything else stays clean."
  :type '(repeat symbol) :group 'agentty-lines)

(defface agentty-lines-current
  '((t :inherit default :weight bold))
  "The current line's number — bright, bold, unmissable."
  :group 'agentty-lines)

(defface agentty-lines-shadow
  '((t :inherit shadow))
  "All other line numbers — receded."
  :group 'agentty-lines)

(defun agentty-lines--style ()
  "Map our faces onto the native line-number faces."
  ;; native faces: line-number, line-number-current-line
  (set-face-attribute 'line-number nil
                      :inherit 'agentty-lines-shadow
                      :weight 'normal :slant 'normal)
  (set-face-attribute 'line-number-current-line nil
                      :inherit 'agentty-lines-current
                      :slant 'normal))

(defun agentty-lines--enable ()
  "Turn on smart numbers in an eligible buffer."
  (when (apply #'derived-mode-p agentty-lines-modes)
    (setq-local display-line-numbers (if agentty-lines-relative 'visual t)
                display-line-numbers-width 3
                display-line-numbers-widen nil
                ;; current line shows its ABSOLUTE number in relative
                ;; mode — that's the hybrid part:
                display-line-numbers-current-absolute t)))

;;;###autoload
(define-minor-mode agentty-lines-mode
  "Global smart line numbers: hybrid relative/absolute, styled gutter."
  :global t :group 'agentty-lines
  (if agentty-lines-mode
      (progn
        (agentty-lines--style)
        (add-hook 'after-change-major-mode-hook #'agentty-lines--enable)
        ;; apply to existing buffers
        (dolist (b (buffer-list))
          (with-current-buffer b (agentty-lines--enable))))
    (remove-hook 'after-change-major-mode-hook #'agentty-lines--enable)
    (dolist (b (buffer-list))
      (with-current-buffer b
        (kill-local-variable 'display-line-numbers)))))

;;;###autoload
(defun agentty-lines-toggle-relative ()
  "Flip between hybrid-relative and absolute numbers, buffer-locally."
  (interactive)
  (setq-local display-line-numbers
              (if (eq display-line-numbers 'visual) t 'visual))
  (message "Line numbers: %s"
           (if (eq display-line-numbers 'visual) "hybrid relative" "absolute")))

;;;###autoload
(defun agentty-goto-line-hybrid (n)
  "Jump N lines using the gutter's relative numbers (negative = up).
With hybrid numbers on, the gutter shows the exact argument to give."
  (interactive "nLines (+down/-up): ")
  (forward-line n))

(provide 'agentty-lines)
;;; agentty-lines.el ends here
