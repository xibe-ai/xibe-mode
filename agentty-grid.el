;;; agentty-grid.el --- Native grid renderer for agentty (pure Elisp)  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; A vterm-free backend for the agentty dock, in plain Emacs Lisp — no C module.
;;
;; agentty, launched with AGENTTY_HOST=emacs, emits BINARY GRID FRAMES
;; (maya::RenderBackend::Grid) instead of ANSI: APC-wrapped packets of
;; pre-resolved cell runs plus a style table.  That is far simpler to parse than
;; ANSI (no terminal state machine: no scroll regions, wrapping, cursor
;; save/restore), so Elisp can do it directly and stay fast.
;;
;; Model, deliberately simple:
;;   • a screen grid  = per-row TEXT string + per-column STYLE-ID vector
;;   • a frame updates cells in that grid (Full / Diff / Resize / Clear)
;;   • after each burst we render rows whose text or styles changed
;;
;; No damage bitmaps, no scrollback ring, no markers, no commit stream: Emacs's
;; own redisplay diffs the glyph matrix and repaints only what moved, which is
;; exactly what a hand-rolled damage layer would duplicate.

;;; Code:

(require 'cl-lib)

(defgroup agentty-grid nil
  "Native grid renderer for the agentty dock."
  :group 'agentty)

(defcustom agentty-grid-max-fps 60
  "Cap repaints at this many frames per second.
agentty streams frames faster than the eye needs; coalescing a burst into
one repaint is the main smoothness win."
  :type 'integer :group 'agentty-grid)

(defun agentty-grid-available-p ()
  "Non-nil — the pure-Elisp backend has no build step or dependencies."
  t)

;;;; per-buffer state ----------------------------------------------------------

(defvar-local agentty-grid--proc nil "The Emacs process running agentty.")
(defvar-local agentty-grid--acc "" "Undecoded bytes awaiting a complete frame.")
(defvar-local agentty-grid--cols 0 "Screen width in columns.")
(defvar-local agentty-grid--rows 0 "Screen height in rows.")
(defvar-local agentty-grid--text nil "Vector of row strings (the screen).")
(defvar-local agentty-grid--style nil "Vector of per-column style-id vectors.")
(defvar-local agentty-grid--dirty nil
  "Vector of per-row flags: non-nil when that row must be re-drawn.
Set by the decoder (which knows exactly what it touched, text OR style)
and cleared by the renderer.")
(defvar-local agentty-grid--styles nil "Hash: style id -> face plist.")
(defvar-local agentty-grid--pending nil "Timer for the coalesced repaint.")
(defvar-local agentty-grid--changed nil "Non-nil when a frame touched the grid.")

(defvar-local agentty-grid--user-scrolling nil
  "Non-nil for a short window after the user scrolls.
While set, the renderer will not reposition any window: a scrollbar drag or
wheel burst moves `window-start' continuously, and snapping it back between
movements is what made scrolling feel laggy and then stick.")

(defvar-local agentty-grid--scroll-timer nil
  "Timer that clears `agentty-grid--user-scrolling'.")

(defun agentty-grid--note-scroll (&rest _)
  "Mark the buffer as being actively scrolled by the user."
  (setq agentty-grid--user-scrolling t)
  (when agentty-grid--scroll-timer (cancel-timer agentty-grid--scroll-timer))
  (setq agentty-grid--scroll-timer
        (run-with-timer 0.4 nil
                        (let ((buf (current-buffer)))
                          (lambda ()
                            (when (buffer-live-p buf)
                              (with-current-buffer buf
                                (setq agentty-grid--user-scrolling nil
                                      agentty-grid--scroll-timer nil))))))))

;;;; faces ---------------------------------------------------------------------

(defvar agentty-grid--face-cache (make-hash-table :test 'equal))

(defconst agentty-grid--ansi16
  ["black" "red3" "green3" "yellow3" "blue2" "magenta3" "cyan3" "gray90"
   "gray50" "red" "green" "yellow" "DeepSkyBlue1" "magenta" "cyan" "white"]
  "The 16 ANSI colours.")

(defun agentty-grid--xterm256 (i)
  "Return \"#rrggbb\" for xterm-256 palette index I."
  (cond
   ((< i 16) (aref agentty-grid--ansi16 i))
   ((< i 232)
    (let* ((n (- i 16)) (r (/ n 36)) (g (/ (% n 36) 6)) (b (% n 6))
           (v (lambda (c) (if (zerop c) 0 (+ 55 (* c 40))))))
      (format "#%02x%02x%02x" (funcall v r) (funcall v g) (funcall v b))))
   (t (let ((l (+ 8 (* (- i 232) 10)))) (format "#%02x%02x%02x" l l l)))))

(defun agentty-grid--color (spec)
  "Resolve colour SPEC (nil | int | \"#rrggbb\") to an Emacs colour."
  (cond ((null spec) nil)
        ((stringp spec) spec)
        ((integerp spec)
         (if (< spec 16) (aref agentty-grid--ansi16 (max 0 (min 15 spec)))
           (agentty-grid--xterm256 (- spec 256))))))

(defun agentty-grid--face (fg bg attrs)
  "Build (and cache) an anonymous face for FG BG ATTRS."
  (let ((key (list fg bg attrs)))
    (or (gethash key agentty-grid--face-cache)
        (let* ((inv (/= 0 (logand attrs 32)))
               (fgc (agentty-grid--color fg))
               (bgc (agentty-grid--color bg))
               (face '()))
          (when inv (cl-rotatef fgc bgc))
          (when fgc (setq face (plist-put face :foreground fgc)))
          (when bgc (setq face (plist-put face :background bgc)))
          (when (/= 0 (logand attrs 1))  (setq face (plist-put face :weight 'bold)))
          (when (/= 0 (logand attrs 4))  (setq face (plist-put face :slant 'italic)))
          (when (/= 0 (logand attrs 8))  (setq face (plist-put face :underline t)))
          (when (/= 0 (logand attrs 16)) (setq face (plist-put face :strike-through t)))
          (when (and inv (null fgc) (null bgc))
            (setq face (plist-put face :inverse-video t)))
          (puthash key face agentty-grid--face-cache)
          face))))

;;;; binary frame decoding -----------------------------------------------------
;;
;; Wire (little-endian u16), see maya/include/maya/render/grid_emit.hpp:
;;   u8 ver | u8 type | u8 flags | u8 reserved | u16 cols | u16 rows | u16 base
;;   [flags&1] style table: u16 n, then n × (u16 id, colour fg, colour bg, u16 attrs)
;;   cell runs: u16 n, then n × (u16 row, u16 col, u16 len, u16 style, UTF-8×len)
;;   [flags&2] cursor: u16 row, u16 col, u8 visible
;; colour: u8 kind (0 default | 1 named+u8 | 2 indexed+u8 | 3 rgb+u8u8u8)
;; type: 0 Diff, 1 Full, 2 Resize, 3 Cursor, 4 Clear, 5 Bell, 6 Commit

(defsubst agentty-grid--u16 (s p)
  (logior (aref s p) (ash (aref s (1+ p)) 8)))

(defun agentty-grid--read-color (s p)
  "Read a colour at P in unibyte S.  Return (SPEC . NEXT-POS)."
  (let ((kind (aref s p)))
    (cond ((= kind 1) (cons (aref s (1+ p)) (+ p 2)))
          ((= kind 2) (cons (+ 256 (aref s (1+ p))) (+ p 2)))
          ((= kind 3) (cons (format "#%02x%02x%02x"
                                    (aref s (+ p 1)) (aref s (+ p 2)) (aref s (+ p 3)))
                            (+ p 4)))
          (t (cons nil (1+ p))))))

(defun agentty-grid--utf8-span (s p n)
  "Byte length of N UTF-8 codepoints starting at P in unibyte S."
  (let ((q p) (i 0))
    (while (< i n)
      (let ((b (aref s q)))
        (setq q (+ q (cond ((< b #x80) 1) ((< b #xE0) 2) ((< b #xF0) 3) (t 4)))))
      (setq i (1+ i)))
    (- q p)))

(defun agentty-grid--alloc (cols rows)
  "(Re)allocate the screen grid to COLS×ROWS, blank."
  (setq agentty-grid--cols cols
        agentty-grid--rows rows
        agentty-grid--text (make-vector rows nil)
        agentty-grid--style (make-vector rows nil)
        agentty-grid--dirty (make-vector rows t))   ; first paint draws all
  (dotimes (y rows)
    ;; string-to-multibyte: rows are mutated in place with aset, and agentty
    ;; sends non-ASCII glyphs (box drawing, arrows, block art).  A unibyte
    ;; row would raise args-out-of-range the moment one lands in it.
    (aset agentty-grid--text y (string-to-multibyte (make-string cols ?\s)))
    (aset agentty-grid--style y (make-vector cols 0))))

(defun agentty-grid--apply-frame (s beg end)
  "Apply one frame payload in unibyte S over [BEG END)."
  (when (>= (- end beg) 10)
    (let* ((type  (aref s (+ beg 1)))
           (flags (aref s (+ beg 2)))
           (cols  (agentty-grid--u16 s (+ beg 4)))
           (base  (let ((b (agentty-grid--u16 s (+ beg 8))))
                    (if (> b 32767) (- b 65536) b)))
           (p (+ beg 10)))
      (cond
       ((= type 6) nil)                 ; Commit: agentty never scrolls; ignore
       ((= type 5) nil)                 ; Bell
       (t
        ;; Resize / first frame establish geometry.  Diff/Full headers carry the
        ;; canvas height (not the screen height), so only Resize resizes.
        (when (or (null agentty-grid--text)
                  (and (= type 2) (> cols 0)))
          (let ((r (agentty-grid--u16 s (+ beg 6))))
            (agentty-grid--alloc (max 1 cols) (max 1 r))))
        (when (= type 4)                ; Clear
          (dotimes (y agentty-grid--rows)
            (aset agentty-grid--text y
                  (string-to-multibyte (make-string agentty-grid--cols ?\s)))
            (fillarray (aref agentty-grid--style y) 0)
            (aset agentty-grid--dirty y t))
          (setq agentty-grid--changed t))
        (unless (= type 2)              ; Resize carries no runs
          ;; style table
          (when (/= 0 (logand flags 1))
            (let ((n (agentty-grid--u16 s p)))
              (setq p (+ p 2))
              (dotimes (_ n)
                (let* ((id (agentty-grid--u16 s p))
                       (fgr (agentty-grid--read-color s (+ p 2)))
                       (bgr (agentty-grid--read-color s (cdr fgr)))
                       (ap  (cdr bgr))
                       (attrs (agentty-grid--u16 s ap)))
                  (puthash id (agentty-grid--face (car fgr) (car bgr) attrs)
                           agentty-grid--styles)
                  (setq p (+ ap 2))))))
          ;; cell runs
          (when (< (1+ p) end)
            (let ((nruns (agentty-grid--u16 s p)))
              (setq p (+ p 2))
              (dotimes (_ nruns)
                (when (< (+ p 8) end)
                  (let* ((row (agentty-grid--u16 s p))
                         (col (agentty-grid--u16 s (+ p 2)))
                         (len (agentty-grid--u16 s (+ p 4)))
                         (sty (agentty-grid--u16 s (+ p 6)))
                         (bp  (+ p 8))
                         (y (+ base row)))
                    ;; Decode the run's UTF-8 INLINE, writing each codepoint
                    ;; straight into the row.  Avoids the substring +
                    ;; decode-coding-string pair we used to allocate per run
                    ;; (hundreds per frame) — that dominated decode time.
                    (if (and (>= y 0) (< y agentty-grid--rows)
                             (>= col 0) (< col agentty-grid--cols))
                        (let ((row-text (aref agentty-grid--text y))
                              (row-sty  (aref agentty-grid--style y))
                              (q bp) (x col) (i 0)
                              (limit agentty-grid--cols))
                          (while (< i len)
                            (let* ((b (aref s q)) cp)
                              (cond
                               ((< b #x80) (setq cp b q (1+ q)))
                               ((< b #xE0)
                                (setq cp (logior (ash (logand b #x1F) 6)
                                                 (logand (aref s (1+ q)) #x3F))
                                      q (+ q 2)))
                               ((< b #xF0)
                                (setq cp (logior (ash (logand b #x0F) 12)
                                                 (ash (logand (aref s (+ q 1)) #x3F) 6)
                                                 (logand (aref s (+ q 2)) #x3F))
                                      q (+ q 3)))
                               (t
                                (setq cp (logior (ash (logand b #x07) 18)
                                                 (ash (logand (aref s (+ q 1)) #x3F) 12)
                                                 (ash (logand (aref s (+ q 2)) #x3F) 6)
                                                 (logand (aref s (+ q 3)) #x3F))
                                      q (+ q 4))))
                              ;; COLUMN MODEL (see maya build_row_runs):
                              ;;   run.col   = COLUMN of the first cell
                              ;;   run.len   = number of CODEPOINTS
                              ;;   a wide glyph occupies 2 columns but is 1
                              ;;   codepoint; maya folds the trailing half out.
                              ;; Our grid is indexed by COLUMN and the buffer
                              ;; line by CHARACTER, so the two agree exactly as
                              ;; long as every glyph is 1 column wide — which is
                              ;; the case for agentty's UI (verified: every
                              ;; row's string-width == cols).  We therefore
                              ;; advance one cell per codepoint and do NOT
                              ;; insert filler cells: a filler would add a
                              ;; column the buffer doesn't have and shift every
                              ;; later cell's face.
                              (when (< x limit)
                                (aset row-text x cp)
                                (aset row-sty  x sty))
                              (setq x (1+ x) i (1+ i))))
                          (setq agentty-grid--changed t)
                          (aset agentty-grid--dirty y t)
                          (setq p q))
                      ;; row/col out of range: still must skip the run's bytes
                                            (setq p (+ bp (agentty-grid--utf8-span s bp len)))))))))))))))

(defconst agentty-grid--apc-start "\e_G" "APC grid-frame introducer.")
(defconst agentty-grid--apc-end "\e\\" "APC string terminator.")

(defun agentty-grid--feed (bytes)
  "Accumulate BYTES and apply every complete APC grid frame in them.
Uses `string-search' (C-level) to find the frame delimiters instead of
scanning byte-by-byte in Lisp — that scan dominated decode time."
  (setq agentty-grid--acc
        (if (= 0 (length agentty-grid--acc)) bytes
          (concat agentty-grid--acc bytes)))
  (let ((s agentty-grid--acc) (i 0) (consumed 0))
    (catch 'done
      (while t
        (let ((start (string-search agentty-grid--apc-start s i)))
          (unless start (throw 'done nil))
          (let ((stop (string-search agentty-grid--apc-end s (+ start 3))))
            (unless stop (setq i start) (throw 'done nil)) ; partial frame
            (agentty-grid--apply-frame s (+ start 3) stop)
            (setq i (+ stop 2) consumed i)))))
    ;; keep only the unconsumed tail (usually empty)
    (setq agentty-grid--acc
          (if (= consumed (length s)) "" (substring s consumed)))))

;;;; rendering -----------------------------------------------------------------

(defun agentty-grid--render ()
  "Draw rows whose text or styles changed into the buffer."
  (when agentty-grid--text
    ;; Sample which windows are at the bottom BEFORE we mutate the buffer
    ;; (painting moves point-max, so it can't be judged afterwards).
    ;; Compare LINE NUMBERS, not window-end: window-end is stale until the
    ;; next redisplay, so right after the user scrolls it still reports the
    ;; old bottom and we would yank them back to the tail.
    ;; Snapshot each window's view BEFORE painting.  delete-region on the line
    ;; holding point destroys that position, so after a paint point lands at
    ;; point-max -- and Emacs scrolls a window to follow its point on redisplay,
    ;; which dragged a scrolled-up window back to the bottom and made scrolling
    ;; feel broken.  We restore start+point for every window that is NOT
    ;; following the tail.
    (let* ((views (mapcar (lambda (w)
                            (list w (window-start w) (window-point w)))
                          (get-buffer-window-list (current-buffer) nil t)))
           (total (line-number-at-pos (point-max)))
           (at-tail
            (cl-remove-if-not
             (lambda (w)
               (let* ((start (window-start w))
                      (top (line-number-at-pos start))
                      (h (window-body-height w)))
                 ;; showing the last line == the tail is on screen
                 (>= (+ top h -1) total)))
             (get-buffer-window-list (current-buffer) nil t))))
    (let ((inhibit-read-only t)
          (inhibit-modification-hooks t)
          ;; Paint the whole frame ATOMICALLY.  This runs in a process filter,
          ;; and Emacs may redisplay between our buffer edits — showing a
          ;; half-updated screen, which is the flicker.  Suppress redisplay for
          ;; the duration; Emacs repaints once when we're done.
          (inhibit-redisplay t)
          (rows agentty-grid--rows))
      (save-excursion
        ;; Make the buffer exactly ROWS lines.  Count with forward-line (cheap,
        ;; no regexp scan of the whole buffer like `how-many' did every frame),
        ;; and when growing, insert each new line WITH ITS CONTENT rather than a
        ;; blank to be filled later — a blank-then-fill pass can be caught by
        ;; redisplay in between, which is what made new rows flicker.
        (goto-char (point-min))
        (let ((have (count-lines (point-min) (point-max))))
          (cond ((< have rows)
                 (goto-char (point-max))
                 (let ((y have))
                   (while (< y rows)
                     (insert "\n" (or (aref agentty-grid--text y) ""))
                     (aset agentty-grid--dirty y t)   ; faces still needed
                     (setq y (1+ y)))))
                ((> have rows)
                 (goto-char (point-min))
                 (forward-line (1- rows))
                 (end-of-line)
                 (delete-region (point) (point-max)))))
        ;; Rewrite rows the decoder marked dirty.  We must NOT compare row text
        ;; here: a style-only change (the cursor cell moving, a highlight
        ;; shifting) leaves the text identical while the faces differ, and
        ;; skipping those rows left stale colour behind -- the colour "leak".
        ;; The decoder knows exactly which rows it touched, so use that.
        (goto-char (point-min))
        (dotimes (y rows)
          (when (aref agentty-grid--dirty y)
            (aset agentty-grid--dirty y nil)
            (let ((bol (line-beginning-position)))
              (delete-region bol (line-end-position))
              (goto-char bol)
              (insert (aref agentty-grid--text y))
              (agentty-grid--face-row bol y)))
          (forward-line))))
    ;; ---- redisplay is ALLOWED again from here ----
    ;; Terminal-style tail follow: the buffer is the whole inline transcript
    ;; (scrollback + the newest rows), so keep windows parked at the bottom
    ;; showing the newest output.  A window the user scrolled UP keeps its
    ;; exact view — restore the start/point we snapshotted, because the paint
    ;; moved point to point-max and Emacs would scroll the window to follow.
    (dolist (v views)
      (let ((win (nth 0 v)) (start (nth 1 v)) (pt (nth 2 v)))
        (when (window-live-p win)
          (if (memq win at-tail)
              ;; Follow: show the LAST screenful.  Compute window-start from the
              ;; end rather than calling `recenter', which needs a redisplay to
              ;; know the layout and silently did nothing while we were still
              ;; inside the atomic (inhibit-redisplay) paint.
              (let* ((h (window-body-height win))
                     (want (save-excursion
                             (goto-char (point-max))
                             (forward-line (- (1- h)))
                             (point))))
                ;; Only touch the window when it is actually out of position:
                ;; re-setting window-start every frame fights the user's
                ;; in-progress scrollbar drag (it snapped the view back ~60x a
                ;; second, which felt laggy and then "stuck").
                (unless (eq (window-point win) (point-max))
                  (set-window-point win (point-max)))
                (unless (eq (window-start win) want)
                  (set-window-start win want t)))
            ;; Scrolled-up window: restore ONLY if the paint disturbed it, and
            ;; NEVER while the user is actively scrolling.  During a scrollbar
            ;; drag or a wheel burst the user legitimately moves window-start
            ;; every few milliseconds; treating that as "disturbed" and snapping
            ;; it back is what made the scrollbar feel laggy and then stick.
            (unless (or agentty-grid--user-scrolling
                        (eq (window-start win) start))
              (set-window-start win (min start (point-max)) t)
              (set-window-point win (min pt (point-max)))))))))))

(defun agentty-grid--face-row (bol y)
  "Apply face spans for grid row Y to the buffer line starting at BOL."
  (let* ((sty (aref agentty-grid--style y))
         (n agentty-grid--cols)
         (x 0))
    (while (< x n)
      (let ((id (aref sty x)) (start x))
        (while (and (< x n) (eq (aref sty x) id)) (setq x (1+ x)))
        (let ((face (and (/= id 0) (gethash id agentty-grid--styles))))
          (when face
            (add-face-text-property (+ bol start) (min (+ bol x) (line-end-position))
                                    face nil)))))))

;;;; process -------------------------------------------------------------------

(defun agentty-grid--filter (proc bytes)
  "Decode agentty's BYTES; schedule one coalesced repaint."
  (let ((buf (process-buffer proc)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (condition-case err
            (progn
              (when (string-match-p "\e\\[6n" bytes)
                (process-send-string proc "\e[1;1R"))
              (agentty-grid--feed bytes)
              (when (and agentty-grid--changed (not agentty-grid--pending))
                (setq agentty-grid--pending
                      (run-with-timer (/ 1.0 (max 1 agentty-grid-max-fps)) nil
                                      #'agentty-grid--flush buf))))
          (error (message "agentty-grid: %S" err)))))))

(defun agentty-grid--flush (buf)
  "Render the accumulated screen for BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq agentty-grid--pending nil
            agentty-grid--changed nil)
      (condition-case err (agentty-grid--render)
        (error (message "agentty-grid render: %S" err))))))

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
  "Send this command's keys to agentty."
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
    ;; Mouse + wheel must NOT be swallowed by the [t] catch-all: leave them
    ;; unbound here so they reach Emacs's own handlers and scroll the buffer
    ;; (the inline transcript is real scrollback).  `undefined' would eat them;
    ;; nil removes the binding so lookup falls through to the global map.
    (dolist (ev '(wheel-up wheel-down wheel-left wheel-right
                  mouse-1 mouse-2 mouse-3 mouse-4 mouse-5
                  double-mouse-1 triple-mouse-1
                  drag-mouse-1 down-mouse-1
                  C-wheel-up C-wheel-down S-wheel-up S-wheel-down))
      (define-key map (vector ev) nil))
    ;; scroll-bar clicks / drags on the dock's bar
    (dolist (ev '(mouse-1 mouse-2 mouse-3 down-mouse-1 drag-mouse-1 wheel-up wheel-down))
      (define-key map (vector 'vertical-scroll-bar ev) nil))
    (define-key map (kbd "C-x o") #'other-window)
    (define-key map (kbd "C-x b") #'switch-to-buffer)
    (define-key map (kbd "C-x C-x") #'agentty-grid--send-cx)
    map)
  "Keymap for `agentty-grid-mode'.")

;;;; mode ----------------------------------------------------------------------

(defun agentty-grid--apply-scroll-bars ()
  "Give every window showing this buffer a right-hand vertical scroll bar.
A side window (the dock) does not inherit the buffer's `vertical-scroll-bar',
so set it per window — but ONLY when it differs, since re-setting it forces a
window-configuration change, and doing that on every config change (which our
own call then triggers) churned the layout and corrupted the display."
  (dolist (win (get-buffer-window-list (current-buffer) nil t))
    (when (window-live-p win)
      (let ((cur (window-scroll-bars win)))
        ;; cur = (width cols vtype htype hcols persistent) — vtype is nth 2
        (unless (eq (nth 2 cur) 'right)
          (ignore-errors
            (set-window-scroll-bars win nil 'right nil nil t)))))))

(defun agentty-grid--maybe-note-scroll ()
  "If this command scrolls, mark the buffer as actively scrolled."
  (when (memq this-command
              '(mwheel-scroll mouse-wheel-text-scale
                scroll-up-command scroll-down-command
                scroll-up scroll-down
                scroll-bar-drag scroll-bar-toolkit-scroll
                scroll-bar-scroll-up scroll-bar-scroll-down
                mouse-drag-vertical-scroll-bar
                beginning-of-buffer end-of-buffer
                pixel-scroll-precision))
    (agentty-grid--note-scroll)))

(define-derived-mode agentty-grid-mode special-mode "agentty:grid"
  "Major mode for an agentty session rendered from binary grid frames."
  (setq-local truncate-lines t
              buffer-read-only t
              cursor-in-non-selected-windows nil
              show-trailing-whitespace nil
              cursor-type nil          ; agentty draws its own caret cell
              global-hl-line-mode nil)
  (setq agentty-grid--styles (make-hash-table :test 'eq))
  ;; Any scroll (wheel, scrollbar drag, C-v/M-v) marks the buffer as actively
  ;; scrolling so the renderer stops repositioning windows for a moment.
  (add-hook 'pre-command-hook #'agentty-grid--maybe-note-scroll nil t)
  ;; Stable dark canvas regardless of the user's theme.
  (face-remap-add-relative 'default :background "#0a0a0f" :foreground "#d8d8d8")
  (buffer-disable-undo)
  ;; Scrollbar: the buffer is the full screen while the dock window is often
  ;; shorter, so there IS something to scroll.  Ask for a right-hand bar both
  ;; buffer-locally and on the window (a side window won't pick up the buffer
  ;; default on its own), and enable wheel scrolling.
  (setq-local vertical-scroll-bar 'right)
  (add-hook 'window-configuration-change-hook
            #'agentty-grid--apply-scroll-bars nil t)
  (agentty-grid--apply-scroll-bars)
  (add-hook 'kill-buffer-hook #'agentty-grid--on-kill nil t)
  (add-hook 'window-size-change-functions #'agentty-grid--on-size nil t))

(defun agentty-grid--on-kill ()
  (when (process-live-p agentty-grid--proc)
    (ignore-errors (delete-process agentty-grid--proc)))
  (setq agentty-grid--proc nil))

(defun agentty-grid--on-size (frame-or-win)
  (when-let ((win (get-buffer-window (current-buffer) t)))
    (when (or (eq frame-or-win (window-frame win)) (eq frame-or-win win))
      (agentty-grid--sync-size win))))

(defun agentty-grid--sync-size (win)
  "Push WIN's body size to the pty (SIGWINCH makes agentty repaint)."
  (when (and (window-live-p win) (process-live-p agentty-grid--proc))
    (let ((cols (window-body-width win)) (rows (window-body-height win)))
      (when (and (> cols 0) (> rows 0)
                 (or (/= cols agentty-grid--cols) (/= rows agentty-grid--rows)))
        (ignore-errors (set-process-window-size agentty-grid--proc rows cols))))))

;;;; entry point ---------------------------------------------------------------

(defun agentty-grid-spawn (buf program args cwd win)
  "Run agentty in BUF, decoding its grid frames in Elisp."
  (with-current-buffer buf
    (agentty-grid-mode)
    (let* ((cols (max 20 (window-body-width win)))
           (rows (max 4 (window-body-height win)))
           (process-connection-type t)
           (default-directory (or (and cwd (file-name-as-directory cwd))
                                  default-directory))
           (process-environment
            (append (list "AGENTTY_HOST=emacs" "TERM=xterm-256color")
                    process-environment))
           (proc (make-process
                  :name "agentty" :buffer buf
                  :command (cons program args)
                  :connection-type 'pty
                  :coding 'binary       ; raw bytes: grid frames are binary
                  :noquery t
                  :filter #'agentty-grid--filter
                  :sentinel #'agentty-grid--sentinel)))
      (setq agentty-grid--proc proc
            agentty-grid--acc "")
      (agentty-grid--alloc cols rows)
      (set-process-query-on-exit-flag proc nil)
      (set-process-coding-system proc 'binary 'binary)
      (ignore-errors (set-process-window-size proc rows cols))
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
