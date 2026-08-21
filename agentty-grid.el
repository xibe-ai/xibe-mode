;;; agentty-grid.el --- agentty terminal for Emacs (C core)  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; A terminal for the agentty dock that speaks agentty's BINARY GRID FRAMES
;; instead of ANSI.  All the hot work lives in the C module (agentty-grid.so):
;; frame decoding, the screen model, a 10000-row scrollback ring, and rendering
;; a viewport into one prebuilt string with face spans.
;;
;; This file only:
;;   • owns the process (make-process, pty, binary coding)
;;   • hands bytes to the C core
;;   • asks it for the visible rows and inserts them
;;   • forwards keys
;;
;; Rendering a whole viewport in C is what makes scrolling smooth: Lisp does a
;; single `insert' plus a few `add-face-text-property' calls per repaint, rather
;; than walking cells inside the process filter and starving the event loop.
;;
;; The buffer holds SCROLLBACK + SCREEN, so Emacs's own scrolling, isearch,
;; yank and scrollbar work on real text.

;;; Code:

(require 'cl-lib)

(defgroup agentty-grid nil
  "Terminal renderer for the agentty dock."
  :group 'agentty)

(defcustom agentty-grid-timer-delay 0.03
  "Seconds to coalesce output before repainting (vterm uses 0.1).

Coalesces a burst of output into one repaint.  vterm ships 0.1 (10fps),
which is smooth but feels laggy for an interactive composer, so we default
to 0.03 (~30fps).  Raise it toward 0.1 if the display churns, lower it for
snappier feedback."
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
(declare-function agentty-grid--total-rows "agentty-grid.so")
(declare-function agentty-grid--scroll-len "agentty-grid.so")
(declare-function agentty-grid--screen-rows "agentty-grid.so")
(declare-function agentty-grid--evicted "agentty-grid.so")
(declare-function agentty-grid--dirty-rows "agentty-grid.so")
(declare-function agentty-grid--take-scrolled "agentty-grid.so")
(declare-function agentty-grid--render "agentty-grid.so")

;;;; state ---------------------------------------------------------------------

(defvar-local agentty-grid--term nil "Handle of the C terminal.")
(defvar-local agentty-grid--proc nil "The agentty process.")
(defvar-local agentty-grid--cols 0)
(defvar-local agentty-grid--rows 0)
(defvar-local agentty-grid--pending nil "Coalesced-repaint timer.")
(defvar-local agentty-grid--sb-evicted 0
  "Value of the C ring's evicted counter at the last repaint.")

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

;;;; rendering -----------------------------------------------------------------
;;
;; The buffer mirrors the C terminal's rows (scrollback + screen).  We rebuild
;; it from row 0 whenever the total changes or the screen is dirty; C hands us
;; the text in one piece, so this is a single insert regardless of size.

(defvar-local agentty-grid--sb-drawn 0
  "Scrollback rows already written to the buffer.")
(defvar-local agentty-grid--screen-beg nil
  "Marker at the first character of the SCREEN region (after scrollback).")

(defun agentty-grid--apply-spans (base spans)
  "Apply flat SPANS [beg end fg bg attrs ...] at BASE.

Only writes a span whose face is not already in place.  Setting a text
property is a BUFFER MODIFICATION: it invalidates the glyph matrix for that
range and makes redisplay repaint it.  Re-stating every span of a row on
every frame therefore repainted ~3x more text than actually changed, which
is what blinked.  `put-text-property' (a plain set) is also cheaper than
`add-face-text-property', which reads, merges and writes."
  (let ((i 0) (n (length spans)))
    (while (< i n)
      (let* ((b (+ base (aref spans i)))
             (e (+ base (aref spans (1+ i))))
             (face (agentty-grid--face (aref spans (+ i 2))
                                       (aref spans (+ i 3))
                                       (aref spans (+ i 4)))))
        ;; Skip when the whole span already carries exactly this face.
        (unless (and (eq (get-text-property b 'face) face)
                     (eq (next-single-property-change b 'face nil e) e))
          (put-text-property b e 'face face)))
      (setq i (+ i 5)))))

(defun agentty-grid--repaint ()
  "Update the buffer from the C terminal, touching only what changed.

Scrollback is IMMUTABLE: once a row scrolls off the screen it never changes,
so it is written to the buffer once and left alone.  Only the SCREEN region
(the last `screen-rows' lines) is rewritten each frame.  Rebuilding the whole
buffer every frame — which is what this used to do — meant erasing and
re-inserting the entire conversation ~60x a second: that is what flickered and
starved the event loop so scrolling could not move."
  (when agentty-grid--term
    (let* ((term  agentty-grid--term)
           (sb    (agentty-grid--scroll-len term))
           (srows (agentty-grid--screen-rows term))
           (evicted (agentty-grid--evicted term))
           (inhibit-read-only t)
           (inhibit-modification-hooks t)
           (views (mapcar (lambda (w) (list w (window-start w) (window-point w)
                                            (agentty-grid--at-tail-p w)))
                          (get-buffer-window-list (current-buffer) nil t))))
      ;; Bind `inhibit-redisplay' around the buffer mutation, as vterm does in
      ;; vterm--delayed-redraw: a frame must land in ONE redisplay, not be
      ;; observed half-written.  Combined with the 0.1s coalescing above this
      ;; is the shape vterm uses.
      (let ((inhibit-redisplay t))
        ;; The ring dropped rows off the front: our buffer prefix no longer
        ;; corresponds to it, so start over.  Only happens past 10000 rows.
        (when (> evicted agentty-grid--sb-evicted)
          (setq agentty-grid--sb-evicted evicted
                agentty-grid--sb-drawn 0
                agentty-grid--screen-beg nil)
          (erase-buffer))
        ;; 1. Rows that scrolled off.  Their text is ALREADY in the buffer --
        ;;    a scroll only shifts content up -- so we just advance the screen
        ;;    marker past them and they become scrollback in place.  Inserting
        ;;    them (and then rewriting the screen) is what blinked whenever a
        ;;    row went into scrollback.
        (let ((scrolled (agentty-grid--take-scrolled term)))
          (when (and (> scrolled 0) agentty-grid--screen-beg)
            (goto-char (marker-position agentty-grid--screen-beg))
            (forward-line scrolled)
            (set-marker agentty-grid--screen-beg (point))
            (setq agentty-grid--sb-drawn sb)))
        ;; Any scrollback we still have not written (first paint, or a rebuild)
        ;; is appended once.
        (when (> sb agentty-grid--sb-drawn)
          (let* ((from agentty-grid--sb-drawn)
                 (snap (agentty-grid--render term from (- sb from))))
            (when snap
              (goto-char (if agentty-grid--screen-beg
                             (marker-position agentty-grid--screen-beg)
                           (point-max)))
              (let ((beg (point)))
                (insert (aref snap 0) "\n")
                (agentty-grid--apply-spans beg (aref snap 1)))))
          (setq agentty-grid--sb-drawn sb))
        ;; 2. Screen: rewrite ONLY the rows C says changed.  Replacing the
        ;;    whole screen region every frame made Emacs redisplay repaint all
        ;;    of it -- that is the blink.  `dirty' is t on a structural change
        ;;    (resize/clear/scroll), else a vector of row indices.
        (let ((dirty (agentty-grid--dirty-rows term)))
          (unless agentty-grid--screen-beg
            (setq agentty-grid--screen-beg (copy-marker (point-max) nil))
            (setq dirty t))
          ;; ensure the screen region exists and is srows lines
          (let ((beg (marker-position agentty-grid--screen-beg)))
            (when (eq dirty t)
              (let ((snap (agentty-grid--render term sb srows)))
                (when snap
                  (delete-region beg (point-max))
                  (goto-char beg)
                  (set-marker agentty-grid--screen-beg beg)
                  (insert (aref snap 0))
                  (agentty-grid--apply-spans beg (aref snap 1)))))
            (when (and (vectorp dirty) (> (length dirty) 0))
              (cl-loop for y across dirty do
                       (let ((snap (agentty-grid--render term (+ sb y) 1)))
                         (when snap
                           (goto-char beg)
                           (when (zerop (forward-line y))
                             (let* ((bol (point))
                                    (eol (line-end-position))
                                    (new (aref snap 0))
                                    (old (buffer-substring-no-properties bol eol)))
                               ;; Replace the line's text ONLY where it differs.
                               ;; delete-region+insert destroys and recreates the
                               ;; line, invalidating Emacs's glyph matrix for it
                               ;; and forcing a repaint -- with streaming that is
                               ;; constant line churn, i.e. the blink.  A
                               ;; character-level replace touches just the run
                               ;; that changed and leaves the rest untouched.
                               (unless (string= old new)
                                 (if (= (length old) (length new))
                                     (let ((n (length new)) (i 0))
                                       ;; skip common prefix / suffix
                                       (while (and (< i n) (eq (aref old i) (aref new i)))
                                         (setq i (1+ i)))
                                       (let ((j n))
                                         (while (and (> j i)
                                                     (eq (aref old (1- j)) (aref new (1- j))))
                                           (setq j (1- j)))
                                         (when (< i j)
                                           (goto-char (+ bol i))
                                           (delete-region (+ bol i) (+ bol j))
                                           (insert (substring new i j)))))
                                   (delete-region bol eol)
                                   (goto-char bol)
                                   (insert new)))
                               (agentty-grid--apply-spans bol (aref snap 1)))))))))))
      ;; Restore views outside inhibit-redisplay (window positioning needs it).
      ;; Crucially, only MOVE a window that is actually in the wrong place.
      ;; Re-running set-window-start/point every frame re-scrolls the window
      ;; underneath the user: after scrolling up a little the tail is still on
      ;; screen, so the tail branch fired on every frame and yanked the view
      ;; back down -- that is the blink-while-scrolled.
      (dolist (v views)
        (let ((win (nth 0 v)) (start (nth 1 v)) (pt (nth 2 v)) (tail (nth 3 v)))
          (when (window-live-p win)
            (if tail
                (let* ((h (window-body-height win))
                       (want (save-excursion
                               (goto-char (point-max))
                               (forward-line (- (1- h)))
                               (point))))
                  (unless (eq (window-start win) want)
                    (set-window-start win want t))
                  (unless (eq (window-point win) (point-max))
                    (set-window-point win (point-max))))
              (unless (eq (window-start win) start)
                (set-window-start win (min start (point-max)) t)
                (set-window-point win (min pt (point-max)))))))))))

(defun agentty-grid--at-tail-p (win)
  "Non-nil if WIN is parked exactly at the bottom of the buffer.
Strict on purpose: if the user scrolled up even a little we must NOT treat
them as following, or every frame would snap the view back to the bottom.
We compare against the window-start a tail-following window would have."
  (let* ((h (window-body-height win))
         (want (save-excursion
                 (goto-char (point-max))
                 (forward-line (- (1- h)))
                 (point))))
    (>= (window-start win) want)))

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
              (when (agentty-grid--feed agentty-grid--term bytes)
                (unless agentty-grid--pending
                  (setq agentty-grid--pending
                        (run-with-timer agentty-grid-timer-delay nil
                                        #'agentty-grid--flush buf)))))
          (error (message "agentty-grid filter: %S" err)))))))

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
  ;; NOTE: we deliberately do NOT face-remap `default'.  Remapping the default
  ;; BACKGROUND makes the window's fill differ from the frame's, which defeats
  ;; Emacs's fast scrolling path -- the window is repainted wholesale on every
  ;; scroll, which is exactly the "why does it blink when I scroll, a normal
  ;; buffer doesn't" symptom.  agentty already paints its own colours per cell;
  ;; it does not need us to tint the canvas.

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
