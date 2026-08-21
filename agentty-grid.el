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

(defcustom agentty-grid-timer-delay 0.016
  "Seconds to coalesce output before replaying.
Updates within this window batch into ONE buffer replay + redisplay
(0.016 ≈ 60fps).  A long streamed turn delivers PTY chunks far faster than
the eye can see; replaying each one individually (0) triples the buffer
work for no visible benefit."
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
(defvar-local agentty-grid--follow nil
  "Optional function called with an OSC 5379 payload string.")
(defvar-local agentty-grid--pending nil "Coalesce timer, when timer-delay > 0.")
(defvar-local agentty-grid--queued nil
  "Chunks (op vectors) awaiting a coalesced replay, most recent first.")
(defvar agentty-grid--scroll-latch 0
  "`float-time' of the most recent user scroll anywhere in Emacs.
GLOBAL, not buffer-local: wheel scrolling follows the MOUSE
(`mouse-wheel-follow-mouse'), so the scrolled window is routinely NOT
the selected one — a buffer-local hook in the panel's buffer never
fires when the user wheels over the panel while editing elsewhere,
which left the latch unset and the tail-follow fighting (and beating)
the wheel.  A global stamp costs nothing and is always right.")

(defun agentty-grid--note-scroll ()
  "Record user scrolls (GLOBAL `pre-command-hook').
Matches any command named *scroll* (mwheel-scroll,
pixel-scroll-precision, scroll-bar-toolkit-scroll, scroll-up-command,
…) and, belt-and-braces, any wheel/touch input event regardless of
what command it dispatched to."
  (when (or (and (symbolp this-command) this-command
                 (string-match-p "scroll" (symbol-name this-command)))
            (and (consp last-input-event)
                 (memq (event-basic-type last-input-event)
                       '(wheel-up wheel-down wheel-left wheel-right
                         mouse-4 mouse-5 touch-end touch-update))))
    (setq agentty-grid--scroll-latch (float-time))))
(defvar-local agentty-grid--stat-chunks 0 "PTY chunks received.")
(defvar-local agentty-grid--stat-ops 0 "Ops decoded.")
(defvar-local agentty-grid--stat-last 0 "float-time of last PTY chunk.")

(defun agentty-grid-stats ()
  "Report grid stream liveness for the current buffer.
Say when the last PTY chunk arrived — the discriminator for \"who stalled\":
if chunks keep arriving while the UI is frozen, the stall is host-side; if
they stopped, the app's render loop went quiet."
  (interactive)
  (message "agentty-grid: %d chunks, %d ops, last chunk %.2fs ago, queued %d, timer %s"
           agentty-grid--stat-chunks agentty-grid--stat-ops
           (if (zerop agentty-grid--stat-last) -1.0
             (- (float-time) agentty-grid--stat-last))
           (length agentty-grid--queued)
           (if agentty-grid--pending "armed" "idle")))

(defconst agentty-grid--scroll-grace 0.8
  "Seconds after a user scroll during which replay must not move the view.
Wheel scrolling — especially `pixel-scroll-precision-mode' — animates a few
pixels per notch over ~100ms; the 16ms tail-follow would re-snap the view to
the bottom mid-gesture and the wheel would appear dead.  The latch lets the
gesture win; follow resumes once the user has been still.")

(defun agentty-grid--latched-p ()
  "Non-nil while a user scroll gesture should own the view."
  (< (- (float-time) agentty-grid--scroll-latch) agentty-grid--scroll-grace))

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

;;;; op replay (home-relative row patches over live region + frozen history) --
;;
;; The buffer is split in two by the `agentty-grid--home' marker:
;;
;;   [point-min .. home)   FROZEN HISTORY — committed scrollback.  Never
;;                         patched, resized, cleared or re-stated again.  A
;;                         scroll position anchored here is stable forever:
;;                         that is what makes scrolling work.
;;   [home .. point-max]   LIVE REGION — the surface agentty redraws.  Frame
;;                         row R is the R'th line BELOW home; a run overwrites
;;                         columns [col, col+len) of that line.
;;
;; maya's Commit(n) frame moves the boundary: the top n live lines freeze into
;; history (a marker bump — no text moves, no repaint, O(1)).  Emacs owns
;; scrolling over the whole buffer, exactly like ansi-term scrollback.
;;
;; Ops from the C decoder:
;;   ["commit" N]                   freeze top N live lines into history
;;   ["resize" ROWS]                live region becomes exactly ROWS lines
;;   ["clear"]                      wipe the LIVE region (history untouched)
;;   [ROW COL "text" [fg bg attrs]] overwrite live line ROW cols [COL,COL+len)

(defvar-local agentty-grid--surface 0 "Number of lines in the live region.")
(defvar-local agentty-grid--home nil
  "Marker at the start of the live region (history/live boundary).")

(defun agentty-grid--home-pos ()
  "Position of the start of the live region, initializing the marker."
  (unless (and agentty-grid--home (marker-buffer agentty-grid--home))
    (setq agentty-grid--home (copy-marker (point-min))))
  (marker-position agentty-grid--home))

(defun agentty-grid--live-lines ()
  "Number of physical lines in the live region."
  (let ((home (agentty-grid--home-pos)))
    (if (= home (point-max))
        0
      (let ((n (count-lines home (point-max))))
        ;; count-lines undercounts by one when the last line has no newline
        (save-excursion (goto-char (point-max)) (unless (bolp) (setq n (1+ n))))
        n))))

(defun agentty-grid--ensure-lines (n)
  "Make the live region hold at least N physical lines."
  (let ((have (agentty-grid--live-lines)))
    (when (< have n)
      (goto-char (point-max))
      (unless (or (= (agentty-grid--home-pos) (point-max)) (bolp))
        (insert "\n") (setq have (1+ have)))
      (when (< have n) (insert (make-string (- n have) ?\n))))))

(defun agentty-grid--goto-line (row)
  "Move point to the start of live-region line ROW (0-based), creating it.
O(row walk), no line counting: `forward-line' reports the shortfall and we
pad exactly that many newlines.  (The old version ran `count-lines' over the
whole live region for EVERY op — quadratic over a long streamed turn.)"
  (goto-char (agentty-grid--home-pos))
  (let ((short (forward-line row)))
    (when (> short 0)
      (goto-char (point-max))
      (unless (bolp) (insert "\n") (setq short (1- short)))
      (insert (make-string short ?\n))
      (forward-line (- short)))
    (beginning-of-line)))

(defun agentty-grid--patch (row col text face)
  "Overwrite line ROW columns [COL, COL+len) with TEXT, applying FACE."
  (agentty-grid--goto-line row)
  (let* ((bol (point))
         (eol (line-end-position))
         (have (- eol bol)))
    ;; pad to COL if the line is short
    (when (< have col)
      (goto-char eol) (insert (make-string (- col have) ?\s))
      (setq eol (line-end-position)))
    (let* ((beg (+ bol col))
           (n (length text))
           (cover (min n (- eol beg))))
      ;; Insert-then-delete (not delete-then-insert): the line never passes
      ;; through a shorter intermediate state, so a redisplay that sneaks in
      ;; mid-batch can never paint a half-empty row — no flicker.  Markers at
      ;; the boundary (home) are position-stable for this order too.
      (goto-char beg)
      (insert text)
      (when (> cover 0) (delete-region (+ beg n) (+ beg n cover)))
      (when face (put-text-property beg (+ beg n) 'face face)))))

(defun agentty-grid--resize (rows)
  "Set the LIVE region to exactly ROWS lines.  History is untouched.
maya emits Resize before a FULL frame (shrink/width change: every live row is
re-stated) and before growth diffs (new tail rows follow).  We only adjust the
line COUNT of the live region — truncate extras on shrink, append blanks on
grow.  Without the truncate, stale rows below the new content would survive
and corrupt the display."
  (setq agentty-grid--surface rows)
  (let* ((inhibit-read-only t)
         (have (agentty-grid--live-lines)))
    (cond
     ((< have rows)
      (agentty-grid--ensure-lines rows))
     ((> have rows)
      (goto-char (agentty-grid--home-pos)) (forward-line rows)
      (delete-region (point) (point-max))))))

(defun agentty-grid--clear ()
  "Blank the LIVE region.  Frozen history above home is never touched —
this is what keeps scroll positions in history stable across full repaints."
  (let ((inhibit-read-only t))
    (delete-region (agentty-grid--home-pos) (point-max)))
  (setq agentty-grid--surface 0))

(defun agentty-grid--commit (n)
  "Freeze the top N live lines into history: bump the home marker.
O(1); no text moves, nothing repaints, and every scroll position above the
boundary stays anchored to text that will never change again."
  (when (> n 0)
    (agentty-grid--ensure-lines n)
    (let ((pos (save-excursion
                 (goto-char (agentty-grid--home-pos))
                 (forward-line n)
                 (point))))
      (set-marker agentty-grid--home pos)
      (setq agentty-grid--surface (max 0 (- agentty-grid--surface n))))))

(defun agentty-grid--replay (ops)
  "Apply the C decoder's OPS to the buffer."
  (cl-loop for op across ops do
    (let ((head (aref op 0)))
      (cond
       ((integerp head)                 ; [ROW COL TEXT FACE]
        (agentty-grid--patch head (aref op 1) (aref op 2)
                              (let ((tri (aref op 3)))
                                (and tri (agentty-grid--face
                                          (aref tri 0) (aref tri 1) (aref tri 2))))))
       ((equal head "resize") (agentty-grid--resize (aref op 1)))
       ((equal head "clear")  (agentty-grid--clear))
       ((equal head "commit") (agentty-grid--commit (aref op 1)))))))

;;;; process -------------------------------------------------------------------

(defun agentty-grid--filter (proc bytes)
  "Decode BYTES in C and replay the resulting ops into the buffer."
  (let ((buf (process-buffer proc)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq agentty-grid--stat-chunks (1+ agentty-grid--stat-chunks)
              agentty-grid--stat-last (float-time))
        (condition-case err
            (when agentty-grid--term
              (agentty-grid--maybe-follow bytes)
              (let ((ops (agentty-grid--feed agentty-grid--term bytes)))
                (setq agentty-grid--stat-ops (+ agentty-grid--stat-ops (length ops)))
                (when (> (length ops) 0)
                  (if (> agentty-grid-timer-delay 0)
                      (progn
                        ;; Push the chunk; --flush replays in arrival order.
                        ;; (vconcat-ing onto one vector re-copied the whole
                        ;; queue per chunk — quadratic over a long turn.)
                        (push ops agentty-grid--queued)
                        (unless agentty-grid--pending
                          (setq agentty-grid--pending
                                (run-with-timer agentty-grid-timer-delay nil
                                                #'agentty-grid--flush buf))))
                    (agentty-grid--apply ops)))))
          (error (message "agentty-grid filter: %S" err)))))))

(defun agentty-grid--apply (ops)
  "Replay OPS under inhibit-redisplay, then keep tail-following windows down."
  (agentty-grid--apply-chunks (list ops)))

(defun agentty-grid--apply-chunks (chunks)
  "Replay CHUNKS (list of op vectors, oldest first) as ONE update.
All queued chunks replay under a single inhibit-redisplay window and a
single view-fixup pass — one redisplay for the whole coalesced batch.
Windows at the tail keep following the tail; windows the user scrolled
UP get their view pinned: replay moves buffer point into the live
region (every patch is a goto-char), and for the selected window
redisplay scrolls to keep point visible — without pinning, every frame
yanks a scrolled-up user back to the bottom."
  (let ((inhibit-read-only t)
        (inhibit-modification-hooks t)
        (views (mapcar (lambda (w)
                         (list w (agentty-grid--at-tail-p w)
                               (copy-marker (window-start w))
                               (copy-marker (window-point w))))
                       (get-buffer-window-list (current-buffer) nil t))))
    (let ((inhibit-redisplay t))
      ;; save-excursion: replay must NEVER move buffer point.  Point is the
      ;; selected window's scroll target; if patches leave it in the live
      ;; region, redisplay drags the view there.  With point untouched, a
      ;; user browsing history needs no fixup at all — their point is where
      ;; they left it and the view has no reason to move.
      (save-excursion
        (dolist (ops chunks)
          (agentty-grid--replay ops))))
    (dolist (v views)
      (pcase-let ((`(,win ,tail ,start ,pt) v))
        (when (window-live-p win)
          (cond
           ;; A wheel/scroll gesture is in flight (latch) or the window is
           ;; mid pixel-scroll (partial-line vscroll): touch NOTHING.  Even
           ;; set-window-point forces a window-state recompute that resets
           ;; vscroll — cancelling pixel-scroll-precision's animation a few
           ;; pixels in ("scrolls a little then stops").  Replay preserves
           ;; point via save-excursion, so there is nothing to correct.
           ((or (agentty-grid--latched-p)
                (not (zerop (window-vscroll win))))
            nil)
           (tail
            (set-window-point win (point-max))
            (let ((want (agentty-grid--tail-start win)))
              (unless (eq (window-start win) want)
                (set-window-start win want t))))
           (t
            ;; Scrolled up into history, no gesture in flight.  With point
            ;; preserved by save-excursion the view normally cannot drift;
            ;; restore ONLY if it did (defensive) — an unconditional
            ;; set-window-start would reset vscroll and fight the tail end
            ;; of a pixel-scroll animation.
            (unless (eq (window-start win) (marker-position start))
              (set-window-start win (marker-position start) t)
              (set-window-point win (marker-position pt))))))
        (set-marker (nth 2 v) nil)
        (set-marker (nth 3 v) nil)))))

(defcustom agentty-grid-max-deferred-chunks 2000
  "Cap on chunks deferred during a scroll gesture before forcing a flush.
A flush mid-gesture is safe (the view-fixup is hands-off while latched);
the cap only bounds memory if the app floods output while the user parks
on the wheel."
  :type 'integer :group 'agentty-grid)

(defun agentty-grid--flush (buf)
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq agentty-grid--pending nil)
      (cond
       ;; GESTURE IN FLIGHT: do zero buffer work.  Replay + redisplay on
       ;; the 16ms clock is exactly the load the wheel and the pixel-scroll
       ;; animation timers contend with — the "scrolls but laggy and late"
       ;; feel.  The user is looking at frozen history; the live region is
       ;; off-screen below.  Keep accumulating (cheap list pushes in the
       ;; filter) and re-check shortly; flush the whole backlog in ONE
       ;; batch the moment the gesture goes quiet.
       ((and (or (agentty-grid--latched-p)
                 (cl-some (lambda (w) (not (zerop (window-vscroll w))))
                          (get-buffer-window-list (current-buffer) nil t)))
             (< (length agentty-grid--queued)
                agentty-grid-max-deferred-chunks))
        (setq agentty-grid--pending
              (run-with-timer 0.2 nil #'agentty-grid--flush buf)))
       (t
        (let ((chunks (nreverse agentty-grid--queued)))
          (setq agentty-grid--queued nil)
          (condition-case err
              (agentty-grid--apply-chunks chunks)
            (error (message "agentty-grid replay: %S" err)))))))))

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
    ;; Terminal convention: Shift-PgUp/PgDn scroll the HOST's scrollback
    ;; (plain PgUp/PgDn go to the app, which may use them itself).
    (define-key map [S-prior] #'scroll-down-command)
    (define-key map [S-next]  #'scroll-up-command)
    (define-key map [S-home]  #'beginning-of-buffer)
    (define-key map [S-end]   #'end-of-buffer)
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
  ;; A terminal surface has no line numbers (they also add per-line redisplay
  ;; cost on a buffer that is patched thousands of times per turn).
  (when (fboundp 'display-line-numbers-mode) (display-line-numbers-mode 0))
  (setq-local display-line-numbers nil)
  ;; Scroll like a terminal.
  (setq-local scroll-conservatively 101
              scroll-margin 0
              scroll-step 1
              auto-window-vscroll nil
              auto-hscroll-mode nil
              fast-but-imprecise-scrolling t
              redisplay-skip-fontification-on-input t)
  (buffer-disable-undo)
  ;; Wheel gestures must beat the tail-follow.  GLOBAL hook: wheel events
  ;; follow the mouse, so they fire with an arbitrary buffer selected — a
  ;; buffer-local hook misses exactly the common case (wheeling over the
  ;; panel while editing in another window).
  (add-hook 'pre-command-hook #'agentty-grid--note-scroll)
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
            ;; BINARY GRID path: structured cell diffs, not ANSI.
            ;; MAYA_FORCE_SYNC: maya's terminal detection gates animation
            ;; quality (33ms vs 100ms streaming tick, reveal-glide) on
            ;; recognising a modern terminal via env markers — which this
            ;; host doesn't set, so agentty degraded to the Apple-Terminal
            ;; path (the "animation stalls until a keypress" texture).
            ;; Grid frames are applied atomically under inhibit-redisplay,
            ;; strictly better than DEC-2026 sync — declare it.
            (append (list "AGENTTY_HOST=emacs" "TERM=xterm-256color"
                          "MAYA_FORCE_SYNC=1")
                    process-environment)))
      (let ((inhibit-read-only t)) (erase-buffer))
      (when agentty-grid--home (set-marker agentty-grid--home nil))
      (setq agentty-grid--term (agentty-grid--new)
            agentty-grid--cols cols
            agentty-grid--rows rows
            agentty-grid--queued nil
            agentty-grid--home nil
            agentty-grid--surface 0)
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
