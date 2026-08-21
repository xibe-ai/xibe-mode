;;; agentty-grid.el --- fast agentty terminal for Emacs (C ANSI decoder)  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; A terminal for the agentty dock.  agentty runs in its inline/ANSI mode
;; (AGENTTY_EMACS_GRID=0) — the exact stream that renders perfectly in
;; ansi-term — and the C module (agentty-grid.so) decodes that ANSI FAST into a
;; compact list of buffer OPS.  This file just REPLAYS those ops at a cursor:
;;
;;   • we do NOT keep a screen model or scrollback ring;
;;   • the buffer simply GROWS as text arrives, and Emacs owns the scrolling;
;;   • agentty's only vertical motions are \n (append) and ESC[A (cursor up, to
;;     redraw the current block in place), so a redraw overwrites a few lines
;;     that are already in the buffer — like ansi-term, nothing flickers.
;;
;; All the parsing cost is in C; the host is a thin, allocation-light replayer.

;;; Code:

(require 'cl-lib)

(defgroup agentty-grid nil
  "Terminal renderer for the agentty dock."
  :group 'agentty)

(defcustom agentty-grid-timer-delay 0.0
  "Seconds to coalesce output before replaying.
0 means replay each process chunk as it arrives (what ansi-term does); a small
positive value batches bursts into one redisplay."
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

;;;; state ---------------------------------------------------------------------

(defvar-local agentty-grid--term nil "Handle of the C ANSI decoder.")
(defvar-local agentty-grid--proc nil "The agentty process.")
(defvar-local agentty-grid--cols 0)
(defvar-local agentty-grid--rows 0)
(defvar-local agentty-grid--cursor nil "Marker: the terminal cursor in the buffer.")
(defvar-local agentty-grid--follow nil
  "Optional function called with an OSC 5379 payload string.")
(defvar-local agentty-grid--pending nil "Coalesce timer, when timer-delay > 0.")
(defvar-local agentty-grid--queued [] "Ops awaiting a coalesced replay.")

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
        ((stringp spec) spec)                        ; "#rrggbb"
        ((integerp spec)
         (if (< spec 16) (aref agentty-grid--ansi16 (max 0 (min 15 spec)))
           (agentty-grid--xterm256 spec)))))

(defun agentty-grid--face (fg bg attrs)
  "Build (and cache) a face plist from a [fg bg attrs] triple."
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

;;;; op replay (ansi-term's home-marker model) --------------------------------
;;
;; agentty's inline output is NOT an append-only log: it redraws a FIXED-height
;; screen in place using relative moves (\n, ESC[A up, ESC[K) plus trailing pad,
;; assuming the bottom is anchored.  ansi-term makes that work with a
;; `home-marker': the screen is the `rows' lines starting at home; everything
;; above home is frozen SCROLLBACK.  Vertical motion is clamped to the screen,
;; and reaching the bottom advances home (the top line becomes scrollback) — no
;; existing scrollback is ever rewritten, so it doesn't flicker and the buffer
;; grows naturally for Emacs to scroll.
;;
;; State: `home' marker at screen row 0; `row' = cursor's screen row [0,rows).

(defvar-local agentty-grid--home nil  "Marker at screen row 0 (top of the live screen).")
(defvar-local agentty-grid--row 0     "Cursor's row within the screen [0, rows).")

(defun agentty-grid--goto-row (r)
  "Move point to the start of screen row R (clamped to [0, rows)).
Creates blank screen lines at eob so the screen always has `rows' lines."
  (setq r (max 0 (min r (1- agentty-grid--rows))))
  (goto-char (marker-position agentty-grid--home))
  (let ((short (forward-line r)))
    (when (> short 0)                    ; hit eob before reaching row R
      (goto-char (point-max))
      (unless (bolp) (insert "\n") (setq short (1- short)))
      (when (> short 0) (insert (make-string short ?\n)))))
  (setq agentty-grid--row r)
  (point))

(defun agentty-grid--column ()
  "Current column of point (0-based)."
  (- (point) (line-beginning-position)))

(defun agentty-grid--ensure-column (col)
  "Pad the current line with spaces to at least COL wide; leave point at COL."
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (have (- eol bol)))
    (when (< have col)
      (goto-char eol)
      (insert (make-string (- col have) ?\s)))
    (goto-char (+ (line-beginning-position) col))))

(defun agentty-grid--scroll (n)
  "Scroll the screen up N rows: the top N lines become scrollback (untouched),
N blank lines appear at the bottom, home advances — ansi-term's move."
  (save-excursion
    (goto-char (marker-position agentty-grid--home))
    (forward-line n)
    (set-marker agentty-grid--home (point))
    (goto-char (point-max))
    (dotimes (_ n) (insert "\n"))))

(defun agentty-grid--move-down (n)
  "Move the cursor down N screen rows, scrolling when it passes the bottom."
  (let* ((col (agentty-grid--column))
         (target (+ agentty-grid--row n))
         (overflow (- target (1- agentty-grid--rows))))
    (when (> overflow 0)
      (agentty-grid--scroll overflow)
      (setq target (1- agentty-grid--rows)))
    (agentty-grid--goto-row target)
    (agentty-grid--ensure-column col)))

(defun agentty-grid--move-up (n)
  "Move the cursor up N screen rows, clamped at the top of the screen."
  (let ((col (agentty-grid--column)))
    (agentty-grid--goto-row (- agentty-grid--row n))
    (agentty-grid--ensure-column col)))

(defun agentty-grid--write (text face)
  "Overwrite TEXT at point on the current line, applying FACE."
  (let* ((n (length text))
         (eol (line-end-position))
         (beg (point))
         (cover (min n (- eol beg))))
    (when (> cover 0) (delete-region beg (+ beg cover)))
    (insert text)
    (when face (put-text-property beg (+ beg n) 'face face))))

(defun agentty-grid--erase-line (mode)
  "Erase in the current line: MODE 0 = to eol, 1 = to bol, 2 = whole line."
  (let ((bol (line-beginning-position))
        (eol (line-end-position))
        (pt  (point)))
    (pcase mode
      (0 (delete-region pt eol))
      (1 (delete-region bol pt))
      (_ (delete-region bol eol)))))

(defun agentty-grid--replay (ops)
  "Replay the C decoder's OPS vector using the fixed-screen home model."
  (agentty-grid--goto-row agentty-grid--row)
  (cl-loop for op across ops do
    (let ((kind (aref op 0)))
      (when (stringp kind)
        (pcase kind
          ("cr"    (goto-char (line-beginning-position)))
          ("nl"    (agentty-grid--move-down 1)
                   (goto-char (line-beginning-position)))
          ("up"    (agentty-grid--move-up (aref op 1)))
          ("down"  (agentty-grid--move-down (aref op 1)))
          ("left"  (goto-char (max (line-beginning-position)
                                   (- (point) (aref op 1)))))
          ("right" (agentty-grid--ensure-column
                    (+ (agentty-grid--column) (aref op 1))))
          ("col"   (agentty-grid--ensure-column (aref op 1)))
          ("el"    (agentty-grid--erase-line (aref op 1)))
          (_ (agentty-grid--write
              kind (let ((tri (aref op 1)))
                     (and tri (agentty-grid--face
                               (aref tri 0) (aref tri 1) (aref tri 2))))))))))
  (set-marker agentty-grid--cursor (point)))

;;;; process -------------------------------------------------------------------

(defun agentty-grid--filter (proc bytes)
  "Decode BYTES in C and replay the resulting ops into the buffer."
  (let ((buf (process-buffer proc)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (condition-case err
            (when agentty-grid--term
              (when (string-match-p "\e\\[6n" bytes)
                (process-send-string proc "\e[1;1R"))
              (agentty-grid--maybe-follow bytes)
              (let ((ops (agentty-grid--feed agentty-grid--term bytes)))
                (when (> (length ops) 0)
                  (if (> agentty-grid-timer-delay 0)
                      (progn
                        (setq agentty-grid--queued
                              (vconcat agentty-grid--queued ops))
                        (unless agentty-grid--pending
                          (setq agentty-grid--pending
                                (run-with-timer agentty-grid-timer-delay nil
                                                #'agentty-grid--flush buf))))
                    (agentty-grid--apply ops)))))
          (error (message "agentty-grid filter: %S" err)))))))

(defun agentty-grid--apply (ops)
  "Replay OPS under inhibit-redisplay, then keep tail-following windows down."
  (let ((inhibit-read-only t)
        (inhibit-modification-hooks t)
        (views (mapcar (lambda (w)
                         (cons w (agentty-grid--at-tail-p w)))
                       (get-buffer-window-list (current-buffer) nil t))))
    (let ((inhibit-redisplay t))
      (agentty-grid--replay ops))
    (dolist (v views)
      (let ((win (car v)) (tail (cdr v)))
        (when (and (window-live-p win) tail)
          (set-window-point win (point-max))
          (let ((want (agentty-grid--tail-start win)))
            (unless (eq (window-start win) want)
              (set-window-start win want t))))))))

(defun agentty-grid--flush (buf)
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq agentty-grid--pending nil)
      (let ((ops agentty-grid--queued))
        (setq agentty-grid--queued [])
        (condition-case err (agentty-grid--apply ops)
          (error (message "agentty-grid replay: %S" err)))))))

(defun agentty-grid--tail-start (win)
  "Buffer position a tail-following WIN should start at."
  (save-excursion
    (goto-char (point-max))
    (forward-line (- (1- (window-body-height win))))
    (line-beginning-position)))

(defun agentty-grid--at-tail-p (win)
  "Non-nil if WIN is parked at (or below) the bottom of the buffer."
  (>= (window-start win) (agentty-grid--tail-start win)))

;;;; OSC 5379 follow-along ------------------------------------------------------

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
      (setq agentty-grid--osc-acc
            (if (string-match "\e]5379;" s) (substring s (match-beginning 0)) "")))))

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

(define-derived-mode agentty-grid-mode special-mode "agentty"
  "Major mode for an agentty session decoded from its inline ANSI stream."
  (setq-local truncate-lines t
              buffer-read-only t
              cursor-in-non-selected-windows nil
              show-trailing-whitespace nil
              cursor-type nil            ; agentty draws its own caret cell
              global-hl-line-mode nil)
  ;; Scroll like a terminal.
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
  "Push WIN's body size to the pty (agentty re-lays out on SIGWINCH)."
  (when (and (window-live-p win) (process-live-p agentty-grid--proc))
    (let ((cols (window-body-width win)) (rows (window-body-height win)))
      (when (and (> cols 0) (> rows 0)
                 (or (/= cols agentty-grid--cols) (/= rows agentty-grid--rows)))
        ;; The screen height MUST match what agentty pads to, or the scroll
        ;; anchor drifts.  Track both here and on the pty.
        (setq agentty-grid--cols cols agentty-grid--rows rows)
        (ignore-errors (set-process-window-size agentty-grid--proc rows cols))))))

;;;; entry point ---------------------------------------------------------------

(defun agentty-grid-spawn (buf program args cwd win)
  "Run agentty in BUF, decoding its inline ANSI in C."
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
            ;; Force the inline/ANSI path — same stream ansi-term renders.
            (append (list "AGENTTY_HOST=emacs" "AGENTTY_EMACS_GRID=0"
                          "TERM=xterm-256color")
                    process-environment)))
      (let ((inhibit-read-only t)) (erase-buffer))
      (setq agentty-grid--term (agentty-grid--new)
            agentty-grid--cols cols
            agentty-grid--rows rows
            agentty-grid--queued []
            agentty-grid--row 0
            agentty-grid--home (copy-marker (point-min) nil)
            agentty-grid--cursor (copy-marker (point-min) nil))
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
