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
(defvar agentty-grid--last-wheel 0
  "`float-time' of the last wheel/scroll input anywhere (global hook).
Used ONLY to gate tail RE-ATTACHMENT (never to touch a window): it
distinguishes \"mid upward gesture leaving the bottom\" (events flowing,
must not grab) from \"parked at the bottom with residual pixel-scroll
vscroll\" (quiet, should re-stick).  pixel-scroll momentum glides end
mid-line, leaving nonzero vscroll — a zero-vscroll re-attach test
permanently detached anyone returning from deep scrollback.")

(defun agentty-grid--note-wheel ()
  "Stamp wheel/scroll input (global `pre-command-hook', cheap)."
  (when (or (and (symbolp this-command) this-command
                 (string-match-p "scroll" (symbol-name this-command)))
            (and (consp last-input-event)
                 (memq (event-basic-type last-input-event)
                       '(wheel-up wheel-down wheel-left wheel-right
                         mouse-4 mouse-5))))
    (setq agentty-grid--last-wheel (float-time))))

(defun agentty-grid--wheel-quiet-p ()
  "Non-nil when no wheel/scroll input arrived for a short while."
  (> (- (float-time) agentty-grid--last-wheel) 0.3))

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
  ;; Hot path: this runs once per patched run.  Build a cache KEY without
  ;; consing when fg/bg are the common small representations (nil, or a
  ;; 0-255 fixnum) and attrs fits in a byte -- pack all three into ONE
  ;; fixnum so `gethash' probes on an immediate value (no allocation).
  ;; Anything outside that envelope (a "#rrggbb" string) falls back to a
  ;; list key, which is rare and still cached.
  (let ((key (if (and (or (null fg) (and (integerp fg) (<= 0 fg 255)))
                      (or (null bg) (and (integerp bg) (<= 0 bg 255)))
                      (integerp attrs) (<= 0 attrs 255))
                 ;; 0 => nil sentinel, else (val+1) so nil and 0 differ.
                 (logior (ash (if fg (1+ fg) 0) 17)
                         (ash (if bg (1+ bg) 0) 8)
                         attrs)
               (list fg bg attrs))))
    ;; `gethash' default nil is ambiguous with a legitimately-empty face, so
    ;; the empty face is stored as t and mapped back to nil on read.
    (let ((hit (gethash key agentty-grid--face-cache '--miss)))
      (if (not (eq hit '--miss))
          (if (eq hit t) nil hit)          ; cached (t means empty face -> nil)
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
          (puthash key (or f t) agentty-grid--face-cache)
          f)))))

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
ABSOLUTE addressing from home, every op (rows arrive in arbitrary
order — no relative cursor; and never back-walk from eob — both
corrupted the surface, caught by the oracle fuzzer).  Padding is
deterministic: normalize the region to end in a newline, then
`forward-line's shortfall IS the number of missing lines exactly."
  (goto-char (agentty-grid--home-pos))
  (let ((short (forward-line row)))
    (unless (and (zerop short) (bolp))
      ;; Region doesn't have row+1 physical lines.  Normalize: ensure the
      ;; buffer ends in a newline (the pad-trim removes it), so every
      ;; existing line is complete; then forward-line's arithmetic is
      ;; exact: re-walk reports shortfall S = lines still missing.
      (goto-char (point-max))
      (unless (or (= (point-min) (point-max)) (bolp)) (insert "\n"))
      (goto-char (agentty-grid--home-pos))
      (let ((missing (forward-line row)))
        (when (> missing 0)
          (goto-char (point-max))
          (insert (make-string missing ?\n))))
      (goto-char (agentty-grid--home-pos))
      (forward-line row))
    (beginning-of-line)))

(defun agentty-grid--ascii-p (s)
  "Non-nil if string S is pure ASCII.
A multibyte char encodes to more than one byte, so equal byte- and
char-counts means every char is single-byte (hence single display column)."
  (= (string-bytes s) (length s)))

(defconst agentty-grid--max-col 8192
  "Hard ceiling on a patch's target column.
A well-formed frame never addresses a column this large; clamping here keeps
a corrupt run (bad codepoint count upstream, decoder desync) from padding a
line with tens of thousands of spaces and stalling redisplay.")

(defun agentty-grid--cell-span (bol col end-col)
  "Map the display-column range [COL, END-COL) on the line at BOL to a cell
span, honouring wide glyphs.  Returns (BEG EBEG-COL EEND-COL) where BEG..the
returned end position covers WHOLE characters and:
  EBEG-COL <= COL          columns the covering glyph occupies before COL
  EEND-COL >= END-COL      columns the covering glyph occupies after END-COL
A patch that starts or ends inside a wide glyph thus expands to consume that
whole glyph; the caller re-pads (COL-EBEG-COL) and (EEND-COL-END-COL) spaces
so downstream columns are preserved.  `move-to-column' is unusable here: it
SNAPS PAST an interior column instead of reporting the glyph boundary.

Point is left at the span's END position.  The line is padded with spaces
first if it is shorter than END-COL."
  (goto-char bol)
  (let ((c 0) (beg nil) (ebeg-col nil))
    ;; walk cells until we've covered END-COL columns, padding a short line
    (while (< c end-col)
      (when (eolp) (insert ?\s) (backward-char 1))  ; pad; stay ON the new space
      (let ((cw (char-width (char-after))))
        ;; record the start boundary the first time we reach/cross COL
        (when (and (null beg) (> (+ c cw) col))
          (setq beg (point) ebeg-col c))
        (forward-char 1)
        (setq c (+ c cw))))
    ;; if COL never got covered (span empty / at EOL) start = end
    (unless beg (setq beg (point) ebeg-col c))
    (list beg ebeg-col c)))

(defun agentty-grid--patch (row col text face)
  "Overwrite line ROW columns [COL, COL+len) with TEXT, applying FACE.
Absolute entry point (used by tests / any non-batch caller)."
  (agentty-grid--goto-line row)
  (agentty-grid--patch-here col text face))

(defun agentty-grid--patch-here (col text face)
  "Overwrite the CURRENT line's columns [COL, COL+len) with TEXT + FACE.
Point must be at the line's BOL on entry; it is LEFT at BOL on exit so the
forward-cursor replay can walk to the next row with a relative
`forward-line'.  Patches never add/remove newlines, so the line structure
is unchanged."
  (let ((bol (point))
        (col (min col agentty-grid--max-col)))  ; clamp corrupt/runaway columns
    ;; COL and the overwrite span are DISPLAY COLUMNS, not character counts:
    ;; maya lays the grid out by column and a wide glyph (CJK / some box
    ;; drawing) is one codepoint but two columns.  Indexing the buffer by
    ;; character (bol+col) desynchronises after the first wide glyph.
    ;;
    ;; Fast path (the overwhelming majority of agent output): if the line's
    ;; prefix up to COL is plain ASCII, one char == one column and `bol+col'
    ;; is exact — no width scan.  `skip-chars-forward' over the single-width
    ;; printable range is a cheap C primitive; if it clears COL columns the
    ;; prefix is simple.  Only when it doesn't do we fall back to the
    ;; width-aware `move-to-column' translator (which also handles wide-glyph
    ;; landing + short-line padding).
    (let* ((n (length text))
           (ascii (agentty-grid--ascii-p text))
           ;; For ASCII text WIDTH == N (one column per char); only compute
           ;; the width-aware value when we actually need it (wide text).
           (width (if ascii n (string-width text)))
           ;; The arithmetic path is valid only when every column we TOUCH
           ;; — [0, COL+WIDTH) — is single-width, i.e. the buffer prefix is
           ;; ASCII at least that far (or the line ends first, so the gap is
           ;; pure padding).  `skip-chars-forward' over the ASCII printable
           ;; range returns chars skipped == columns covered; if it clears
           ;; COL+WIDTH (or hits EOL) the span is simple.  A wide glyph in the
           ;; prefix stops the skip early and routes us to the width path.
           (skipped (skip-chars-forward "\40-\176" (line-end-position)))
           (at-eol (eolp))
           (simple (and ascii (or at-eol (>= skipped (+ col width))))))
      (goto-char bol)
      (if simple
          ;; ── ASCII arithmetic path ──────────────────────────────────────
          (let* ((eol (line-end-position))
                 (have (- eol bol)))
            (when (< have col)
              (goto-char eol) (insert (make-string (- col have) ?\s))
              (setq eol (line-end-position)))
            (let* ((beg (+ bol col))
                   (cover (min n (- eol beg))))
              (goto-char beg)
              (insert text)
              (when (> cover 0) (delete-region (+ beg n) (+ beg n cover)))
              (when face (put-text-property beg (+ beg n) 'face face))))
        ;; ── width-aware path (wide glyphs present) ─────────────────────────
        ;; Terminal-exact: writing to ANY cell a double-width glyph occupies
        ;; destroys the WHOLE glyph.  `agentty-grid--cell-span' walks cells to
        ;; find the position span covering [COL, COL+WIDTH), expanded to whole
        ;; glyphs, and reports the true column boundaries so we can re-pad the
        ;; glyph halves that fall outside the patch.
        (let* ((indent-tabs-mode nil)
               (target-end (+ col width))
               (span (agentty-grid--cell-span bol col target-end))
               (beg (nth 0 span))
               (ebeg-col (nth 1 span))       ; <= col
               (eend-col (nth 2 span))       ; >= target-end
               (end (point)))                ; cell-span left point at span end
          ;; Replace [beg,end) (ebeg-col..eend-col cols) with
          ;;   left-pad + text + right-pad  so occupied width stays constant.
          (delete-region beg end)
          (goto-char beg)
          (let ((lpad (- col ebeg-col))       ; glyph cols before the patch
                (rpad (- eend-col target-end))) ; glyph cols after the patch
            (when (> lpad 0) (insert (make-string lpad ?\s)))
            (let ((tbeg (point)))
              (insert text)
              (when face (put-text-property tbeg (+ tbeg n) 'face face)))
            (when (> rpad 0) (insert (make-string rpad ?\s)))))))
    ;; Restore BOL so the next relative forward-line starts from a line start.
    (goto-char bol)))

(defun agentty-grid--resize (rows &optional cols)
  "Set the LIVE region to exactly ROWS lines (and ≤ COLS columns).
History is untouched.  maya emits Resize before a FULL frame
(shrink/width change: every live row is re-stated) and before growth
diffs (new tail rows follow).  Adjust the line COUNT (truncate extras
on shrink, append blanks on grow) AND, when COLS is given, truncate
every live line's tail past COLS: on a NARROWING resize the re-stating
runs only cover [0, new-width) — characters beyond that from the old
width were never overwritten and survived as a garbled right-edge
strip."
  (setq agentty-grid--surface rows)
  (let* ((inhibit-read-only t)
         (have (agentty-grid--live-lines)))
    (cond
     ((< have rows)
      (agentty-grid--ensure-lines rows))
     ((> have rows)
      (goto-char (agentty-grid--home-pos)) (forward-line rows)
      (delete-region (point) (point-max))))
    ;; width truncation: every live line loses its tail beyond COLS
    (when (and cols (> cols 0))
      (goto-char (agentty-grid--home-pos))
      (while (not (eobp))
        ;; Truncate to COLS DISPLAY columns (wide glyphs count as two), not
        ;; COLS characters — char-based cutting split wide glyphs and left
        ;; lines visually too long/short.
        (let ((eol (line-end-position)))
          (move-to-column cols)
          (when (< (point) eol)
            (delete-region (point) eol)))
        (forward-line 1)))))

(defun agentty-grid--clear ()
  "Blank the LIVE region.  Frozen history above home is never touched —
this is what keeps scroll positions in history stable across full repaints."
  (let ((inhibit-read-only t))
    (delete-region (agentty-grid--home-pos) (point-max)))
  (setq agentty-grid--surface 0))

(defun agentty-grid--commit (n)
  "Freeze the top N live lines into history: bump the home marker.
O(1); no text moves, nothing repaints, and every scroll position above
the boundary stays anchored to text that will never change again.
Every committed row must be NEWLINE-TERMINATED: if the boundary lands
at eob on an unterminated line (pad-trim strips final newlines), add
the newline — otherwise the next live row 0 would concatenate onto the
last history row (oracle-caught off-by-one)."
  (when (> n 0)
    (agentty-grid--ensure-lines n)
    (let ((pos (save-excursion
                 (goto-char (agentty-grid--home-pos))
                 (let ((short (forward-line n)))
                   (when (or (> short 0) (not (bolp)))
                     ;; boundary beyond existing lines: pad the EXACT
                     ;; shortfall (short missing lines, +1 newline if the
                     ;; last line is unterminated) — one newline was not
                     ;; enough when committing multiple blank rows.
                     (goto-char (point-max))
                     (insert (make-string (+ short (if (bolp) 0 1)) ?\n))))
                 (point))))
      (set-marker agentty-grid--home pos)
      (setq agentty-grid--surface (max 0 (- agentty-grid--surface n))))))

(defvar-local agentty-grid--cur-row -1
  "Row (0-based from home) point currently sits at the start of, or -1.
Valid only while replaying a maximal RUN of patch ops with no structural
op (resize/clear/commit) between them: patches never add or remove lines
(they edit within one line + pad with spaces), so the line structure is
stable and point can walk FORWARD from the previous patched row instead of
re-seeking from home every op.  Any structural op resets it to -1.")

(defun agentty-grid--goto-row-fast (row)
  "Like `agentty-grid--goto-line' but O(delta) when ROW >= the cursor row.
Relies on `agentty-grid--cur-row'/point being a valid line start from a
prior patch in the same run.  Falls back to the absolute walk otherwise."
  (if (and (>= agentty-grid--cur-row 0)
           (>= row agentty-grid--cur-row)
           (bolp))
      ;; Forward-only walk from where we already are.  `forward-line' returns
      ;; the shortfall; if the region is short, defer to the padding-correct
      ;; absolute path (rare: only the trailing rows of a growing surface).
      (let ((short (forward-line (- row agentty-grid--cur-row))))
        (if (and (zerop short) (bolp))
            (setq agentty-grid--cur-row row)
          (agentty-grid--goto-line row)
          (setq agentty-grid--cur-row row)))
    (agentty-grid--goto-line row)
    (setq agentty-grid--cur-row row)))

(defun agentty-grid--replay (ops)
  "Apply the C decoder's OPS to the buffer."
  (setq agentty-grid--cur-row -1)
  (cl-loop for op across ops do
    (let ((head (aref op 0)))
      (cond
       ((integerp head)                 ; [ROW COL TEXT FACE]
        (agentty-grid--goto-row-fast head)
        (agentty-grid--patch-here (aref op 1) (aref op 2)
                              (let ((tri (aref op 3)))
                                (and tri (agentty-grid--face
                                          (aref tri 0) (aref tri 1) (aref tri 2))))))
       ((equal head "resize") (setq agentty-grid--cur-row -1)
                              (agentty-grid--resize (aref op 1)
                                                    (and (> (length op) 2)
                                                         (aref op 2))))
       ((equal head "clear")  (setq agentty-grid--cur-row -1)
                              (agentty-grid--clear))
       ((equal head "commit") (setq agentty-grid--cur-row -1)
                              (agentty-grid--commit (aref op 1)))
       ;; ["follow" PAYLOAD] -- OSC 5379 extracted by the C decoder in the
       ;; same pass that decoded the frames (no second scan in Elisp).
       ((equal head "follow")
        (when agentty-grid--follow
          (ignore-errors (funcall agentty-grid--follow (aref op 1)))))))))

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

(defun agentty-grid--reconcile-views (&optional old-max)
  "Re-attach + pin every window that should follow the tail.  IDEMPOTENT.
Called after each replay batch AND from the heartbeat timer, so no
wedged view state can persist: a batch that lands mid-gesture defers
(wheel-quiet gate), and if the stream then goes silent — the deadlock:
no further batch ever re-ran the fixup — the heartbeat reconciles a
moment later.  OLD-MAX is the pre-batch end for keep-attached checks;
from the heartbeat it defaults to the current end."
  (let* ((old-max (or old-max (point-max)))
         (max (point-max))
         (tails (cl-remove-if-not
                 (lambda (w)
                   (or (>= (window-point w) old-max)
                       (and (agentty-grid--wheel-quiet-p)
                            ;; only meaningful when content overflows the
                            ;; window — in a fully-visible buffer every
                            ;; window is trivially "near the end" and a
                            ;; history-parked point would be yanked.
                            ;;
                            ;; These use window-relative predicates that are
                            ;; O(window height), NOT `count-lines' over the
                            ;; whole buffer — the latter grows with committed
                            ;; history and made every batch/heartbeat slower
                            ;; each turn until the panel hung.
                            ;;
                            ;; overflow?  buffer-top is scrolled out of view.
                            (not (pos-visible-in-window-p (point-min) w))
                            ;; near the tail?  the very end is already on
                            ;; screen (so we're following, not parked in
                            ;; history) — O(window), stops at the visible rows.
                            (pos-visible-in-window-p max w))))
                 (get-buffer-window-list (current-buffer) nil t))))
    (dolist (w tails)
      (set-window-point w max)
      ;; HARD PIN, MEASURED FROM THE BOTTOM: `recenter -1' asks redisplay
      ;; itself to place point's line on the window's last row — pixel
      ;; accurate, honoring line-spacing, mixed fonts, everything.  The old
      ;; arithmetic ("walk body-height lines up, set window-start") counts
      ;; abstract lines from the TOP; with line-spacing (init sets 2) each
      ;; rendered row is taller than the metric assumes, so the pin
      ;; overshot and the composer sat clipped below the window.  Only
      ;; while wheel-quiet — never during a gesture.
      (when (agentty-grid--wheel-quiet-p)
        (ignore-errors
          (with-selected-window w
            (save-excursion
              (goto-char (point-max))
              (recenter -1))))
        (unless (zerop (window-vscroll w))
          (set-window-vscroll w 0))))))

(defun agentty-grid--apply-chunks (chunks)
  "Replay CHUNKS (list of op vectors, oldest first) as ONE update.
No scroll management: the buffer is simply filled and Emacs owns the
view; `agentty-grid--reconcile-views' (also driven by the heartbeat)
handles tail follow."
  (let* ((inhibit-read-only t)
         (inhibit-modification-hooks t)
         ;; GC-quiet batches: a replay allocates strings/faces per run; a GC
         ;; pause landing mid-batch is a dropped frame.  Raise the threshold
         ;; for the batch's duration — collections still happen, just
         ;; between frames instead of inside one.
         (gc-cons-threshold (* 64 1024 1024))
         (old-max (point-max)))
    (let ((inhibit-redisplay t))
      ;; save-excursion: patches must never move buffer point — point is
      ;; the selected window's scroll target.
      (save-excursion
        (dolist (ops chunks)
          (agentty-grid--replay ops))
        ;; TRIM the trailing pad — but NEVER into committed history.  The
        ;; trim previously ignored the home marker: committing blank rows
        ;; (maya commits whatever scrolled off, blanks included) left
        ;; history whose tail is blank, the trim deleted it, and the home
        ;; marker collapsed backwards.  From then on every live row sat N
        ;; rows higher than maya's committed-row accounting — permanent
        ;; row-offset corruption of the composer/status bar (oracle-caught).
        (let ((home (agentty-grid--home-pos)))
          (goto-char (point-max))
          (skip-chars-backward " \t\n")
          (end-of-line)
          (let ((keep (max (point) home)))
            (when (< keep (point-max))
              (delete-region keep (point-max)))))))
    (agentty-grid--reconcile-views old-max)
    ;; Fresh output landed: (re)arm the self-quiescing reconcile heartbeat so
    ;; a scroll-frenzy fixup still fires if the stream pauses right now.  When
    ;; output stops the heartbeat cancels itself after a few quiet beats.
    (agentty-grid--kick-heartbeat)))

(defun agentty-grid--flush (buf)
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq agentty-grid--pending nil)
      (let ((chunks (nreverse agentty-grid--queued)))
        (setq agentty-grid--queued nil)
        (condition-case err
            (agentty-grid--apply-chunks chunks)
          (error (message "agentty-grid replay: %S" err)))))))

(defun agentty-grid--sentinel (proc _event)
  (unless (process-live-p proc)
    (let ((buf (process-buffer proc)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (goto-char (point-max))
            (insert "\n[agentty exited]\n")))))))

;;;; input ---------------------------------------------------------------------

(defun agentty-grid--decompose (k)
  "Return (BASIC . MODS) for key event K.
`event-basic-type' returns NIL for shift-modified SYMBOL events
(S-return, S-up, S-f5 — it only strips C-/M- from symbol names), which
is precisely why S-Tab was dead.  Parse the symbol name ourselves."
  (if (symbolp k)
      (let ((name (symbol-name k)) (mods nil))
        (while (string-match "\\`\\([CMSsHA]\\)-" name)
          (push (pcase (match-string 1 name)
                  ("C" 'control) ("M" 'meta) ("S" 'shift)
                  ("s" 'super) ("H" 'hyper) ("A" 'alt))
                mods)
          (setq name (substring name 2)))
        (cons (intern name) mods))
    (cons (event-basic-type k) (event-modifiers k))))

(defun agentty-grid--mod-code (mods)
  "xterm modifier parameter for MODS (1 = none): 1+shift +2*alt +4*ctrl."
  (+ 1
     (if (memq 'shift mods) 1 0)
     (if (memq 'meta mods) 2 0)
     (if (memq 'control mods) 4 0)))

(defun agentty-grid--key->bytes (k)
  "Encode key event K to terminal bytes.  Never throws.
Handles MODIFIED special keys generally (S-tab, C-up, M-left,
S-return, C-delete, …): the [t] catch-all blocks Emacs's own
function-key-map downgrades (S-tab→backtab etc.), so events arrive
here with modifiers attached and must be encoded, not dropped — a
pcase over bare symbols silently ate every one of them."
  (let* ((dec   (agentty-grid--decompose k))
         (basic (car dec))
         (mods  (cdr dec))
         (mc    (agentty-grid--mod-code mods)))
    (cond
     ;; ── character keys ──
     ((integerp basic)
      (cond
       ((memq 'control mods)
        (let* ((up (if (and (>= basic ?a) (<= basic ?z)) (- basic 32) basic))
               (ctl (cond ((eq basic ?/) 31)
                          ((and (>= up 64) (<= up 95)) (logand up #x1f))
                          ((eq basic ?\s) 0))))
          (cond
           ;; C-M-x → ESC + ctrl byte
           ((and ctl (memq 'meta mods)) (concat "\e" (string ctl)))
           (ctl (string ctl))
           ((characterp basic) (string basic))
           (t ""))))
       ((memq 'meta mods)
        (if (characterp basic)
            (concat "\e" (string (if (memq 'shift mods) (upcase basic) basic)))
          ""))
       ;; shift on a plain char is already reflected in the char itself
       ((characterp k) (string k))
       ((characterp basic) (string basic))
       (t "")))
     ;; ── special keys ──
     ((symbolp basic)
      (pcase basic
        ;; S-tab: terminals send CSI Z (backtab), regardless of other mods
        ((or 'tab 'backtab)
         (cond ((eq basic 'backtab) "\e[Z")
               ((memq 'shift mods) "\e[Z")
               ((memq 'control mods) "\t")   ; C-tab → plain tab is safest
               ((memq 'meta mods) "\e\t")
               (t "\t")))
        ('return (cond ((memq 'shift mods) "\e[13;2u")  ; kitty-style S-CR
                       ((memq 'meta mods) "\e\r")
                       (t "\r")))
        ('newline "\n")
        ('escape "\e")
        ('backspace (cond ((memq 'control mods) (string 8))
                          ((memq 'meta mods) (concat "\e" (string 127)))
                          (t (string 127))))
        ;; cursor keys: plain → CSI X;  modified → CSI 1;<m>X
        ((or 'up 'down 'right 'left 'home 'end)
         (let ((ch (pcase basic
                     ('up "A") ('down "B") ('right "C") ('left "D")
                     ('home "H") ('end "F"))))
           (if (= mc 1) (concat "\e[" ch)
             (format "\e[1;%d%s" mc ch))))
        ;; tilde keys: plain → CSI n~;  modified → CSI n;<m>~
        ((or 'insert 'delete 'prior 'next)
         (let ((n (pcase basic ('insert 2) ('delete 3) ('prior 5) ('next 6))))
           (if (= mc 1) (format "\e[%d~" n)
             (format "\e[%d;%d~" n mc))))
        ;; function keys F1-F12 (plain + modified)
        ((or 'f1 'f2 'f3 'f4)
         (let ((ch (pcase basic ('f1 "P") ('f2 "Q") ('f3 "R") ('f4 "S"))))
           (if (= mc 1) (concat "\eO" ch)
             (format "\e[1;%d%s" mc ch))))
        ((or 'f5 'f6 'f7 'f8 'f9 'f10 'f11 'f12)
         (let ((n (pcase basic ('f5 15) ('f6 17) ('f7 18) ('f8 19)
                    ('f9 20) ('f10 21) ('f11 23) ('f12 24))))
           (if (= mc 1) (format "\e[%d~" n)
             (format "\e[%d;%d~" n mc))))
        (_ "")))
     (t ""))))

(defun agentty-grid--send-key ()
  (interactive)
  ;; Guard: any mouse-ish event that reaches us through a path the unbind
  ;; list missed (new event variants, pixel-scroll's remaps, …) must NOT be
  ;; "typed" into the app — hand it back to Emacs's global binding instead,
  ;; so the wheel always scrolls no matter how the event was spelled.
  (let ((ev last-command-event))
    (if (and (consp ev)
             (let ((base (event-basic-type ev)))
               (or (memq base '(wheel-up wheel-down wheel-left wheel-right
                                mouse-4 mouse-5))
                   (mouse-event-p ev))))
        (let ((cmd (lookup-key (current-global-map) (vector ev) t)))
          (when (commandp cmd) (call-interactively cmd)))
      (when (process-live-p agentty-grid--proc)
        (let ((out ""))
          (cl-loop for k across (this-command-keys-vector) do
                   (setq out (concat out (agentty-grid--key->bytes k))))
          (when (> (length out) 0)
            (process-send-string agentty-grid--proc out)))))))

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
    ;; Mouse and wheel must reach Emacs so scrolling works.  CRUCIALLY this
    ;; includes the DOUBLE-/TRIPLE- variants: rapid wheel notches get
    ;; click-count modifiers (double-wheel-up, triple-wheel-up, …).  An
    ;; unbound double/triple event auto-downgrades to its base event, but
    ;; the [t] catch-all counts as a binding and BLOCKS that downgrade — so
    ;; fast scrolling died after the first notch ("something eats the wheel
    ;; events") while slow single notches worked.  Explicit nil bindings
    ;; make them undefined here → the downgrade fires → wheel-up scrolls.
    (dolist (ev '(wheel-up wheel-down wheel-left wheel-right
                  double-wheel-up double-wheel-down
                  double-wheel-left double-wheel-right
                  triple-wheel-up triple-wheel-down
                  triple-wheel-left triple-wheel-right
                  mouse-1 mouse-2 mouse-3 mouse-4 mouse-5
                  double-mouse-4 double-mouse-5
                  triple-mouse-4 triple-mouse-5
                  double-mouse-1 triple-mouse-1 drag-mouse-1 down-mouse-1
                  C-wheel-up C-wheel-down S-wheel-up S-wheel-down
                  M-wheel-up M-wheel-down))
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

(defun agentty-grid--clamp-scroll (win)
  "Clamp WIN so it can never scroll past the last content row.
Runs from `pre-redisplay-functions' — BEFORE the window is painted,
the same moment redisplay clamps the top edge (window-start simply
cannot precede point-min; the bottom has no structural limit, so we
impose one).  The old `window-scroll-functions' hook ran AFTER
redisplay chose the start: it corrected overscroll a frame late —
visible bounce, and pixel-scroll could slip past it.  Here the
overscrolled start is fixed before any frame is drawn."
  (when (and (window-live-p win)
             (eq (window-buffer win) (current-buffer))
             ;; gesture-aware: never correct mid-wheel.  Wheel-quiet ONLY —
             ;; pixel-scroll flings END with residual nonzero vscroll, so a
             ;; zero-vscroll gate reads as "gesture forever" and the clamp
             ;; never fires (the residual-vscroll trap, third occurrence).
             (agentty-grid--wheel-quiet-p))
    (let* ((eff-end (save-excursion
                      (goto-char (point-max))
                      (skip-chars-backward " \t\n")
                      (line-end-position)))
           ;; rows that FULLY fit, in pixels (honors line-spacing — the
           ;; char-height-derived window-body-height overstates capacity
           ;; and clips the last row; same fix as the explorer clamp)
           (rows (max 1 (/ (window-body-height win t)
                           (with-selected-window win (default-line-height)))))
           (max-start (save-excursion
                        (goto-char eff-end)
                        (forward-line (- (1- rows)))
                        (line-beginning-position))))
      (when (> (window-start win) max-start)
        (set-window-start win max-start t)
        (set-window-vscroll win 0)))))

(define-derived-mode agentty-grid-mode special-mode "agentty"
  "Major mode for an agentty session decoded from its inline ANSI stream."
  (setq-local truncate-lines t
              buffer-read-only t
              cursor-in-non-selected-windows nil
              show-trailing-whitespace nil
              cursor-type nil            ; agentty draws its own caret cell
              global-hl-line-mode nil)
  ;; Terminal metrics: the pin/clamp math and agentty's own row layout
  ;; assume uniform line height — a global line-spacing (init sets 2) makes
  ;; every rendered row taller than the char metric and breaks "N rows fit
  ;; in a body-height-N window".  A terminal grid wants dense lines anyway.
  (setq-local line-spacing nil)
  ;; ── REDISPLAY SPEED PACK ── the panel is a dense, wide, heavily-faced
  ;; grid; these are the documented big wins for exactly that shape:
  ;; • bidi: every redisplay scans each line for RTL chars and bracket
  ;;   pairs.  A terminal grid is LTR by contract — pinning the direction
  ;;   and disabling BPA removes the scan from EVERY line of EVERY frame
  ;;   (same tuning vterm/so-long recommend; often the single largest
  ;;   redisplay win for dense buffers).
  (setq-local bidi-paragraph-direction 'left-to-right
              bidi-inhibit-bpa t)
  ;; The replay path translates maya's DISPLAY columns to buffer positions
  ;; with `move-to-column'.  A literal TAB would count as up to `tab-width'
  ;; columns and desync that mapping — maya emits spaces, never tabs, but pin
  ;; tab-width to 1 so a stray one still maps one cell to one column.
  (setq-local tab-width 1 indent-tabs-mode nil)
  ;; • font-lock: faces come pre-computed from the wire; fontification
  ;;   machinery is pure overhead here.
  (when (bound-and-true-p font-lock-mode) (font-lock-mode -1))
  (setq-local font-lock-defaults nil)
  ;; • glyph-heavy frames (box drawing, blocks, emoji) can trigger font
  ;;   cache compaction mid-redisplay — a global but safe-to-set knob that
  ;;   trades a little memory for never stalling a frame on it.
  (setq inhibit-compacting-font-caches t)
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
  ;; NATIVE tail-follow: with insertion-type t, a window-point marker at
  ;; the end advances THROUGH insertions — windows at the end follow output
  ;; by Emacs's own machinery; windows scrolled into history have point up
  ;; there and are never touched.  No latches, no timers, no view fixups.
  (setq-local window-point-insertion-type t)
  ;; Global, cheap wheel stamp — gates tail re-attachment only.
  (add-hook 'pre-command-hook #'agentty-grid--note-wheel)
  (setq-local vertical-scroll-bar 'right)
  ;; HARD BOTTOM EDGE: clamp before every repaint (see --clamp-scroll).
  (add-hook 'pre-redisplay-functions #'agentty-grid--clamp-scroll nil t)
  (agentty-grid--apply-scroll-bars)
  (add-hook 'kill-buffer-hook #'agentty-grid--on-kill nil t)
  (add-hook 'window-size-change-functions #'agentty-grid--on-size nil t))

(defvar-local agentty-grid--heartbeat nil
  "Reconcile timer — the deadlock breaker.
Re-runs the same idempotent view reconciliation the replay path uses, so a
scroll frenzy that ends exactly when the stream pauses (no further batch to
run the fixup) still gets re-attached a beat later — a wedged view cannot
outlive it.  It is NOT a perpetual timer: `agentty-grid--kick-heartbeat'
arms it when a batch lands, and it CANCELS ITSELF after a few quiet beats,
so an idle panel makes zero timer wakeups (battery / quiescence).")

(defvar-local agentty-grid--hb-idle 0
  "Consecutive heartbeat ticks with no intervening output batch.")

(defconst agentty-grid--hb-quiet-beats 3
  "Stop the heartbeat after this many ticks with no new output.")

(defun agentty-grid--kick-heartbeat ()
  "Note fresh output and ensure the reconcile heartbeat is running.
Called from the apply path.  Cheap and idempotent: resets the idle count
and arms a repeating timer only if one is not already live."
  (setq agentty-grid--hb-idle 0)
  (unless (timerp agentty-grid--heartbeat)
    (setq agentty-grid--heartbeat
          (run-with-timer 0.5 0.5 #'agentty-grid--heartbeat-fn (current-buffer)))))

(defun agentty-grid--heartbeat-fn (buf)
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (if (not (get-buffer-window buf t))
          ;; Hidden: nothing to reconcile and no output to chase — stand down
          ;; entirely; `--kick-heartbeat' will re-arm when output resumes and
          ;; the panel is shown again.
          (agentty-grid--stop-heartbeat)
        (condition-case nil
            (progn
              (agentty-grid--reconcile-views)
              ;; settle pulse for the gesture-passive bottom clamp: a
              ;; fling that ENDED overscrolled has nothing else to snap
              ;; it back in a quiet pane.
              (dolist (win (get-buffer-window-list buf nil t))
                (agentty-grid--clamp-scroll win)))
          (error nil))
        ;; Self-quiesce: once the view has been stable for a few beats with no
        ;; new batch, stop the timer so an idle panel is truly idle.
        (when (>= (cl-incf agentty-grid--hb-idle) agentty-grid--hb-quiet-beats)
          (agentty-grid--stop-heartbeat))))))

(defun agentty-grid--stop-heartbeat ()
  (when (timerp agentty-grid--heartbeat)
    (cancel-timer agentty-grid--heartbeat))
  (setq agentty-grid--heartbeat nil))

(defun agentty-grid--on-kill ()
  (agentty-grid--teardown))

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

(defun agentty-grid--teardown ()
  "Stop the session owned by the current buffer (process, term, timer).
Idempotent; used by kill-buffer and by spawn to guarantee a clean slate."
  (when (timerp agentty-grid--heartbeat)
    (cancel-timer agentty-grid--heartbeat)
    (setq agentty-grid--heartbeat nil))
  (when (timerp agentty-grid--pending)
    (cancel-timer agentty-grid--pending)
    (setq agentty-grid--pending nil))
  (when (process-live-p agentty-grid--proc)
    (ignore-errors (delete-process agentty-grid--proc)))
  (when agentty-grid--term
    (ignore-errors (agentty-grid--free agentty-grid--term))
    (setq agentty-grid--term nil))
  (setq agentty-grid--proc nil
        agentty-grid--queued nil))

(defun agentty-grid--enforce-singleton (keep)
  "There can be only one agentty session.  Kill every grid session
buffer other than KEEP — covers renamed buffers, strays from crashed
sessions, and any path that made a second grid buffer."
  (dolist (b (buffer-list))
    (when (and (not (eq b keep))
               (buffer-live-p b)
               (eq (buffer-local-value 'major-mode b) 'agentty-grid-mode))
      (with-current-buffer b (agentty-grid--teardown))
      (kill-buffer b))))

(defun agentty-grid-spawn (buf program args cwd win)
  "Run agentty in BUF, decoding its inline ANSI in C.
SINGLETON: kills any other grid-session buffer and any previous
session living in BUF before starting — there can be only one agentty."
  (unless (agentty-grid-available-p)
    (error "agentty-grid: module not built (run: gcc -std=c11 -O2 -fPIC -shared agentty-grid.c -o agentty-grid.so)"))
  (agentty-grid--enforce-singleton buf)
  (with-current-buffer buf
    (agentty-grid--teardown)   ; re-spawn in same buffer: drop old proc/term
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
        ;; No perpetual timer: the heartbeat is armed on demand by
        ;; `agentty-grid--kick-heartbeat' when output lands, and it cancels
        ;; itself once the view settles.  Clear any stale one from a restart.
        (agentty-grid--stop-heartbeat)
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
