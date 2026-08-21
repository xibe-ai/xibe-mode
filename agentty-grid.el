;;; agentty-grid.el --- agentty terminal for Emacs (C core)  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; A terminal for the agentty dock, built like `ansi-term' but speaking
;; agentty's BINARY GRID FRAMES instead of ANSI.  All the terminal work lives
;; in the C module (agentty-grid.so): frame decoding, the screen model, a
;; 10000-row scrollback ring, and rendering rows into text + face spans.
;;
;; This file is a thin host, and it does exactly what ansi-term does:
;;
;;   • scrollback is APPEND-ONLY text — once a row scrolls off the screen it is
;;     written to the buffer once and never touched again;
;;   • the SCREEN (the last N lines) is re-rendered whole on each repaint —
;;     N is small, so a plain delete+insert of that region is cheap and lands
;;     in one redisplay, which is why it does not flicker.
;;
;; No per-row diffing, no character-level patching, no scroll bookkeeping.
;; The buffer holds SCROLLBACK + SCREEN as real text, so Emacs's own scrolling,
;; isearch, yank and the scrollbar all work.

;;; Code:

(require 'cl-lib)

(defgroup agentty-grid nil
  "Terminal renderer for the agentty dock."
  :group 'agentty)

(defcustom agentty-grid-timer-delay 0.02
  "Seconds to coalesce output before repainting.
A burst of frames collapses into one repaint.  ansi-term repaints as chunks
arrive; we coalesce lightly so a flurry of animation frames is one redraw."
  :type 'number :group 'agentty-grid)

;;;; module --------------------------------------------------------------------

(defconst agentty-grid--dir
  (or (and load-file-name (file-name-directory load-file-name))
      (and buffer-file-name (file-name-directory buffer-file-name))
      (ignore-errors (file-name-directory (locate-library "agentty-grid.el"))))
  "Directory this file was loaded from (captured at load time).")

(defvar agentty-grid--module-loaded nil)

(defun agentty-grid-available-p ()
  "Non-nil when the C core is built and loadable."
  (or agentty-grid--module-loaded
      (let ((so (and agentty-grid--dir
                     (expand-file-name "agentty-grid.so" agentty-grid--dir))))
        (when (and so (file-exists-p so) (fboundp 'module-load))
          (condition-case err
              (progn (module-load so) (setq agentty-grid--module-loaded t))
            (error (message "agentty-grid: %s" err) nil))))))

(declare-function agentty-grid--new "agentty-grid.so")
(declare-function agentty-grid--free "agentty-grid.so")
(declare-function agentty-grid--feed "agentty-grid.so")
(declare-function agentty-grid--resize "agentty-grid.so")
(declare-function agentty-grid--scroll-len "agentty-grid.so")
(declare-function agentty-grid--screen-rows "agentty-grid.so")
(declare-function agentty-grid--evicted "agentty-grid.so")
(declare-function agentty-grid--render "agentty-grid.so")
(declare-function agentty-grid--damage "agentty-grid.so")

;;;; state ---------------------------------------------------------------------

(defvar-local agentty-grid--term nil "Handle of the C terminal.")
(defvar-local agentty-grid--proc nil "The agentty process.")
(defvar-local agentty-grid--cols 0)
(defvar-local agentty-grid--rows 0)
(defvar-local agentty-grid--pending nil "Coalesced-repaint timer.")
(defvar-local agentty-grid--follow nil
  "Optional function called with an OSC 5379 payload string.")

;;;; faces ---------------------------------------------------------------------

(defvar agentty-grid--face-cache (make-hash-table :test 'equal))

(defconst agentty-grid--ansi16
  ["black" "red3" "green3" "yellow3" "blue2" "magenta3" "cyan3" "gray90"
   "gray50" "red" "green" "yellow" "DeepSkyBlue1" "magenta" "cyan" "white"])

(defun agentty-grid--xterm256 (i)
  (cond
   ((< i 16) (aref agentty-grid--ansi16 i))
   ((< i 232)
    (let* ((n (- i 16)) (r (/ n 36)) (g (/ (% n 36) 6)) (b (% n 6))
           (v (lambda (c) (if (zerop c) 0 (+ 55 (* c 40))))))
      (format "#%02x%02x%02x" (funcall v r) (funcall v g) (funcall v b))))
   (t (let ((l (+ 8 (* (- i 232) 10)))) (format "#%02x%02x%02x" l l l)))))

(defun agentty-grid--color (spec)
  (cond ((null spec) nil)
        ((stringp spec) spec)
        ((integerp spec)
         (if (< spec 16) (aref agentty-grid--ansi16 (max 0 (min 15 spec)))
           (agentty-grid--xterm256 (- spec 256))))))

(defun agentty-grid--face (fg bg attrs)
  (let ((key (list fg bg attrs)))
    (or (gethash key agentty-grid--face-cache)
        (let* ((inv (/= 0 (logand attrs 32)))
               (fgc (agentty-grid--color fg))
               (bgc (agentty-grid--color bg))
               (f '()))
          (when inv (cl-rotatef fgc bgc))
          (when fgc (setq f (plist-put f :foreground fgc)))
          (when bgc (setq f (plist-put f :background bgc)))
          (when (/= 0 (logand attrs 1))  (setq f (plist-put f :weight 'bold)))
          (when (/= 0 (logand attrs 4))  (setq f (plist-put f :slant 'italic)))
          (when (/= 0 (logand attrs 8))  (setq f (plist-put f :underline t)))
          (when (/= 0 (logand attrs 16)) (setq f (plist-put f :strike-through t)))
          (when (and inv (null fgc) (null bgc))
            (setq f (plist-put f :inverse-video t)))
          (puthash key f agentty-grid--face-cache)
          f))))

(defun agentty-grid--apply-spans (base spans)
  "Apply flat SPANS [beg end fg bg attrs ...] as faces at buffer offset BASE."
  (let ((i 0) (n (length spans)))
    (while (< i n)
      (put-text-property (+ base (aref spans i))
                         (+ base (aref spans (1+ i)))
                         'face
                         (agentty-grid--face (aref spans (+ i 2))
                                             (aref spans (+ i 3))
                                             (aref spans (+ i 4))))
      (setq i (+ i 5)))))

;;;; rendering -----------------------------------------------------------------
;;
;; This is ansi-term's model exactly: the buffer holds SCROLLBACK (append-only)
;; then the SCREEN as `rows' fixed-width lines.  A frame's damage is a handful
;; of (row, text) overwrites; we go to each damaged line and replace ONLY that
;; line's characters in place — never the whole screen.  Point stays put, so
;; Emacs redraws just those lines and there is nothing to flicker.

(defvar-local agentty-grid--sb-drawn 0
  "Scrollback rows already written to the buffer.")
(defvar-local agentty-grid--sb-evicted 0
  "Value of the C ring's evicted counter at the last repaint.")
(defvar-local agentty-grid--screen-beg nil
  "Marker at the first character of the SCREEN region.")
(defvar-local agentty-grid--painted nil
  "Non-nil once the screen region has been laid out with `rows' lines.")

(defun agentty-grid--goto-screen-row (y)
  "Move point to the start of SCREEN row Y (0-based)."
  (goto-char (marker-position agentty-grid--screen-beg))
  (forward-line y))

(defun agentty-grid--paint-region (from count at)
  "Insert rendered rows [FROM, FROM+COUNT) at buffer position AT.
Returns nothing; leaves point after the inserted text."
  (let ((snap (agentty-grid--render agentty-grid--term from count)))
    (goto-char at)
    (when snap
      (let ((beg (point)))
        (insert (aref snap 0))
        (agentty-grid--apply-spans beg (aref snap 1))))))

(defun agentty-grid--full-screen ()
  "Lay out the SCREEN region as `rows' fixed-width lines from scratch."
  (let* ((term agentty-grid--term)
         (sb   (agentty-grid--scroll-len term))
         (srows (agentty-grid--screen-rows term))
         (beg  (marker-position agentty-grid--screen-beg)))
    (delete-region beg (point-max))
    (agentty-grid--paint-region sb srows beg)
    (set-marker agentty-grid--screen-beg beg)
    (setq agentty-grid--painted t)))

(defun agentty-grid--patch-row (y text spans)
  "Overwrite SCREEN row Y's characters in place with TEXT + face SPANS."
  (agentty-grid--goto-screen-row y)
  (let ((beg (point))
        (end (line-end-position)))
    ;; Replace only this line's content; keep its trailing newline.
    (delete-region beg end)
    (goto-char beg)
    (insert text)
    (agentty-grid--apply-spans beg spans)))

(defun agentty-grid--repaint ()
  "Apply the C core's damage to the buffer the way ansi-term does: append
new scrollback, then patch each damaged screen line in place."
  (when agentty-grid--term
    (let* ((term agentty-grid--term)
           (sb   (agentty-grid--scroll-len term))
           (evicted (agentty-grid--evicted term))
           (dmg  (agentty-grid--damage term))
           (inhibit-read-only t)
           (inhibit-modification-hooks t)
           (views (mapcar (lambda (w)
                            (list w (window-start w) (window-point w)
                                  (agentty-grid--at-tail-p w)))
                          (get-buffer-window-list (current-buffer) nil t))))
      (when dmg
        ;; One redisplay for the whole batch, like vterm/ansi-term.
        (let ((inhibit-redisplay t)
              (full     (aref dmg 0)))
          ;; Ring overflowed past 10000 rows: our buffer prefix is stale.
          (when (> evicted agentty-grid--sb-evicted)
            (setq agentty-grid--sb-evicted evicted
                  agentty-grid--sb-drawn 0
                  agentty-grid--screen-beg nil
                  agentty-grid--painted nil)
            (erase-buffer))
          ;; New scrollback: append once above the screen boundary.
          (when (> sb agentty-grid--sb-drawn)
            (let ((at (if agentty-grid--screen-beg
                          (marker-position agentty-grid--screen-beg)
                        (point-max))))
              (agentty-grid--paint-region agentty-grid--sb-drawn
                                          (- sb agentty-grid--sb-drawn) at)
              (insert "\n")
              (setq agentty-grid--sb-drawn sb)
              (when agentty-grid--screen-beg
                (set-marker agentty-grid--screen-beg (point)))))
          (unless agentty-grid--screen-beg
            (setq agentty-grid--screen-beg (copy-marker (point-max) nil)))
          (if (or full (not agentty-grid--painted))
              ;; Geometry/clear/scroll: re-render the (small) screen once.
              (agentty-grid--full-screen)
            ;; Steady state: patch only the handful of damaged lines.
            (let ((i 2) (n (length dmg)))
              (while (< i n)
                (let ((row (aref dmg i)))
                  (agentty-grid--patch-row (aref row 0) (aref row 1) (aref row 2)))
                (setq i (1+ i)))))))
      ;; Restore/track views outside `inhibit-redisplay'.
      (dolist (v views)
        (let ((win (nth 0 v)) (start (nth 1 v)) (pt (nth 2 v)) (tail (nth 3 v)))
          (when (window-live-p win)
            (if tail
                (let ((want (agentty-grid--tail-start win)))
                  (unless (eq (window-start win) want)
                    (set-window-start win want t))
                  (unless (eq (window-point win) (point-max))
                    (set-window-point win (point-max))))
              (unless (eq (window-start win) start)
                (set-window-start win (min start (point-max)) t)
                (set-window-point win (min pt (point-max)))))))))))

(defun agentty-grid--tail-start (win)
  "Buffer position a tail-following WIN should start at."
  (save-excursion
    (goto-char (point-max))
    (forward-line (- (1- (window-body-height win))))
    (point)))

(defun agentty-grid--at-tail-p (win)
  "Non-nil if WIN is parked at (or below) the bottom of the buffer.
Strict: if the user scrolled up we must NOT treat them as following, or the
view would snap back to the bottom on every frame."
  (>= (window-start win) (agentty-grid--tail-start win)))

;;;; process -------------------------------------------------------------------

(defun agentty-grid--filter (proc bytes)
  "Feed BYTES to the C core; schedule a coalesced repaint."
  (let ((buf (process-buffer proc)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (condition-case err
            (when agentty-grid--term
              (when (string-match-p "\e\\[6n" bytes)
                (process-send-string proc "\e[1;1R"))
              (agentty-grid--maybe-follow bytes)
              (when (agentty-grid--feed agentty-grid--term bytes)
                (unless agentty-grid--pending
                  (setq agentty-grid--pending
                        (run-with-timer agentty-grid-timer-delay nil
                                        #'agentty-grid--flush buf)))))
          (error (message "agentty-grid filter: %S" err)))))))

(defvar-local agentty-grid--osc-acc ""
  "Accumulator for an OSC 5379 payload split across chunks.")

(defun agentty-grid--maybe-follow (bytes)
  "Extract OSC 5379 payloads (ESC ] 5379 ; ... ST) and hand to the callback."
  (when agentty-grid--follow
    (setq agentty-grid--osc-acc (concat agentty-grid--osc-acc bytes))
    (let ((s agentty-grid--osc-acc))
      (while (string-match "\e]5379;\\(\\(?:[^\a\e]\\|\e[^\\\\]\\)*\\)\\(\a\\|\e\\\\\\)" s)
        (let ((payload (match-string 1 s)))
          (ignore-errors (funcall agentty-grid--follow payload)))
        (setq s (substring s (match-end 0))))
      ;; keep only a possibly-unfinished trailing OSC
      (setq agentty-grid--osc-acc
            (if (string-match "\e]5379;" s) (substring s (match-beginning 0)) "")))))

(defun agentty-grid--flush (buf)
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq agentty-grid--pending nil)
      (condition-case err (agentty-grid--repaint)
        (error (message "agentty-grid repaint: %S" err))))))

(defun agentty-grid--sentinel (proc _event)
  (unless (process-live-p proc)
    (let ((buf (process-buffer proc)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (goto-char (point-max))
            (insert "\n[agentty exited]\n")))))))

;;;; input ---------------------------------------------------------------------

(defun agentty-grid--key->bytes (k)
  "Encode key event K to terminal bytes.  Never throws."
  (cond
   ((integerp k)
    (let* ((mods (event-modifiers k)) (basic (event-basic-type k)))
      (cond
       ((and (memq 'control mods) (integerp basic))
        (let* ((up (if (and (>= basic ?a) (<= basic ?z)) (- basic 32) basic))
               (ctl (cond ((eq basic ?/) 31)
                          ((and (>= up 64) (<= up 95)) (logand up #x1f))
                          ((eq basic ?\s) 0))))
          (if ctl (string ctl) (if (characterp basic) (string basic) ""))))
       ((and (memq 'meta mods) (characterp basic)) (concat "\e" (string basic)))
       ((characterp k) (string k))
       ((characterp basic) (string basic))
       (t ""))))
   ((symbolp k)
    (pcase k
      ('return "\r") ('newline "\n") ('tab "\t") ('backtab "\e[Z")
      ('backspace (string 127)) ('delete "\e[3~") ('escape "\e")
      ('up "\e[A") ('down "\e[B") ('right "\e[C") ('left "\e[D")
      ('home "\e[H") ('end "\e[F") ('prior "\e[5~") ('next "\e[6~")
      ('insert "\e[2~") (_ "")))
   (t "")))

(defun agentty-grid--send-key ()
  (interactive)
  (when (process-live-p agentty-grid--proc)
    (let ((out ""))
      (cl-loop for k across (this-command-keys-vector) do
               (setq out (concat out (agentty-grid--key->bytes k))))
      (when (> (length out) 0)
        (process-send-string agentty-grid--proc out)))))

(defun agentty-grid--send-cx ()
  "Send a literal C-x (C-x is the Emacs prefix here)."
  (interactive)
  (when (process-live-p agentty-grid--proc)
    (process-send-string agentty-grid--proc (string 24))))

(defvar agentty-grid-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map [t] #'agentty-grid--send-key)
    (dotimes (i 128)
      (unless (= i 24) (define-key map (vector i) #'agentty-grid--send-key)))
    (dolist (sym '(return tab backtab backspace delete escape
                   up down left right home end prior next insert C-return))
      (define-key map (vector sym) #'agentty-grid--send-key))
    ;; Mouse and wheel must reach Emacs so scrolling works.
    (dolist (ev '(wheel-up wheel-down wheel-left wheel-right
                  mouse-1 mouse-2 mouse-3 mouse-4 mouse-5
                  double-mouse-1 triple-mouse-1 drag-mouse-1 down-mouse-1
                  C-wheel-up C-wheel-down S-wheel-up S-wheel-down))
      (define-key map (vector ev) nil))
    (dolist (ev '(mouse-1 mouse-2 mouse-3 down-mouse-1 drag-mouse-1
                  wheel-up wheel-down))
      (define-key map (vector 'vertical-scroll-bar ev) nil))
    (define-key map (kbd "C-x o") #'other-window)
    (define-key map (kbd "C-x b") #'switch-to-buffer)
    (define-key map (kbd "C-x C-x") #'agentty-grid--send-cx)
    map)
  "Keymap for `agentty-grid-mode'.")

;;;; mode ----------------------------------------------------------------------

(defun agentty-grid--apply-scroll-bars ()
  "Give windows showing this buffer a right-hand scroll bar (idempotent)."
  (dolist (win (get-buffer-window-list (current-buffer) nil t))
    (when (and (window-live-p win)
               (not (eq (nth 2 (window-scroll-bars win)) 'right)))
      (ignore-errors (set-window-scroll-bars win nil 'right nil nil t)))))

(define-derived-mode agentty-grid-mode special-mode "agentty:grid"
  "Major mode for an agentty session rendered from binary grid frames."
  (setq-local truncate-lines t
              buffer-read-only t
              cursor-in-non-selected-windows nil
              show-trailing-whitespace nil
              cursor-type nil            ; agentty draws its own caret cell
              global-hl-line-mode nil)
  ;; Scroll like a terminal: never recenter (that repaints the whole window),
  ;; and do not chase point horizontally.
  (setq-local scroll-conservatively 101
              scroll-margin 0
              scroll-step 1
              auto-window-vscroll nil
              auto-hscroll-mode nil
              fast-but-imprecise-scrolling t
              redisplay-skip-fontification-on-input t)
  (buffer-disable-undo)
  (setq-local vertical-scroll-bar 'right)
  (agentty-grid--apply-scroll-bars)
  (add-hook 'kill-buffer-hook #'agentty-grid--on-kill nil t)
  (add-hook 'window-size-change-functions #'agentty-grid--on-size nil t))

(defun agentty-grid--on-kill ()
  (when (process-live-p agentty-grid--proc)
    (ignore-errors (delete-process agentty-grid--proc)))
  (when agentty-grid--term
    (ignore-errors (agentty-grid--free agentty-grid--term))
    (setq agentty-grid--term nil))
  (setq agentty-grid--proc nil))

(defun agentty-grid--on-size (frame-or-win)
  (when-let ((win (get-buffer-window (current-buffer) t)))
    (when (or (eq frame-or-win (window-frame win)) (eq frame-or-win win))
      (agentty-grid--sync-size win))))

(defun agentty-grid--sync-size (win)
  "Push WIN's body size to the pty and the C terminal."
  (when (and (window-live-p win) (process-live-p agentty-grid--proc))
    (let ((cols (window-body-width win)) (rows (window-body-height win)))
      (when (and (> cols 0) (> rows 0)
                 (or (/= cols agentty-grid--cols) (/= rows agentty-grid--rows)))
        (setq agentty-grid--cols cols agentty-grid--rows rows)
        (when agentty-grid--term
          (ignore-errors (agentty-grid--resize agentty-grid--term cols rows)))
        (ignore-errors (set-process-window-size agentty-grid--proc rows cols))))))

;;;; entry point ---------------------------------------------------------------

(defun agentty-grid-spawn (buf program args cwd win)
  "Run agentty in BUF with the C terminal core."
  (unless (agentty-grid-available-p)
    (error "agentty-grid: module not built (run: gcc -std=c11 -O2 -fPIC -shared agentty-grid.c -o agentty-grid.so)"))
  (with-current-buffer buf
    (agentty-grid-mode)
    (let* ((cols (max 20 (window-body-width win)))
           (rows (max 4 (window-body-height win)))
           (process-connection-type t)
           (default-directory (or (and cwd (file-name-as-directory cwd))
                                  default-directory))
           (process-environment
            (append (list "AGENTTY_HOST=emacs" "TERM=xterm-256color")
                    process-environment)))
      (setq agentty-grid--term (agentty-grid--new cols rows)
            agentty-grid--cols cols
            agentty-grid--rows rows
            agentty-grid--sb-drawn 0
            agentty-grid--sb-evicted 0
            agentty-grid--screen-beg nil)
      (let ((proc (make-process
                   :name "agentty" :buffer buf
                   :command (cons program args)
                   :connection-type 'pty
                   :coding 'binary
                   :noquery t
                   :filter #'agentty-grid--filter
                   :sentinel #'agentty-grid--sentinel)))
        (setq agentty-grid--proc proc)
        (set-process-query-on-exit-flag proc nil)
        (set-process-coding-system proc 'binary 'binary)
        (ignore-errors (set-process-window-size proc rows cols)))
      buf)))

(defun agentty-grid-send-string (buf string)
  "Type STRING into BUF's agentty session."
  (with-current-buffer buf
    (when (process-live-p agentty-grid--proc)
      (process-send-string agentty-grid--proc string))))

(defun agentty-grid-live-p (buf)
  "Non-nil if BUF has a live agentty process."
  (and (buffer-live-p buf)
       (process-live-p (buffer-local-value 'agentty-grid--proc buf))))

(provide 'agentty-grid)
;;; agentty-grid.el ends here
