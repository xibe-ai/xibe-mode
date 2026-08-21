;;; agentty-grid.el --- Native grid renderer for agentty (no vterm)  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; A vterm-free backend for the agentty dock.  agentty, launched with
;; AGENTTY_HOST=emacs, emits BINARY GRID FRAMES (maya::RenderBackend::Grid)
;; instead of ANSI: an APC-wrapped stream of cell runs + a style table.
;;
;; Emacs owns the process (make-process + a filter); the C module
;; `agentty-grid.so' is a pure DECODER.  On every output chunk the filter feeds
;; raw bytes to the decoder, which returns an INCREMENTAL snapshot:
;;
;;   [COLS ROWS CUR-ROW CUR-COL CUR-VIS FULL LIVE-ROWS SCROLL-ROWS]
;;
;; LIVE-ROWS is a vector of [ROWNUM TEXT RUNS] triples for rows that changed;
;; SCROLL-ROWS is [TEXT RUNS] pairs for rows committed to history.  RUNS are
;; row-local (BEG END FG BG ATTRS).  The buffer keeps a FROZEN SCROLLBACK
;; PREFIX + a LIVE VIEWPORT (separated by a marker), and only DAMAGED rows are
;; rewritten — and only when their text actually changed — so there's no
;; flicker.

;;; Code:

(require 'cl-lib)

(defgroup agentty-grid nil
  "Native grid renderer for the agentty dock."
  :group 'agentty)

(defvar agentty-grid--module-loaded nil)

;;;; module loading ------------------------------------------------------------

(defconst agentty-grid--dir
  (or (and load-file-name (file-name-directory load-file-name))
      (and buffer-file-name (file-name-directory buffer-file-name))
      (ignore-errors
        (file-name-directory (locate-library "agentty-grid.el")))
      (ignore-errors
        (file-name-directory (locate-library "agentty-grid"))))
  "Directory this file was loaded from (captured at load time so the compiled
module is found regardless of the running Emacs's `default-directory').")

(defun agentty-grid--module-path ()
  "Absolute path to the compiled grid module, or nil if not built."
  (let ((dir (or agentty-grid--dir
                 (ignore-errors
                   (file-name-directory (locate-library "agentty-grid"))))))
    (when dir
      (let ((so (expand-file-name "agentty-grid.so" dir)))
        (and (file-exists-p so) so)))))

(defun agentty-grid-available-p ()
  "Non-nil when dynamic modules are supported and the module can load."
  (and (fboundp 'module-load)
       (or agentty-grid--module-loaded
           (when-let ((so (agentty-grid--module-path)))
             (condition-case err
                 (progn (module-load so)
                        (setq agentty-grid--module-loaded t))
               (error
                (message "agentty-grid: module load failed: %s" err)
                nil))))
       (fboundp 'agentty-grid--new)))

(declare-function agentty-grid--new "agentty-grid.so")
(declare-function agentty-grid--feed "agentty-grid.so")
(declare-function agentty-grid--drain "agentty-grid.so")
(declare-function agentty-grid--free "agentty-grid.so")
(declare-function agentty-grid--resize "agentty-grid.so")

;;;; per-buffer state ----------------------------------------------------------

(defvar-local agentty-grid--handle nil "Decoder session handle from the module.")
(defvar-local agentty-grid--proc nil "The Emacs process running agentty.")
(defvar-local agentty-grid--cols 0)
(defvar-local agentty-grid--rows 0)
(defvar-local agentty-grid--live-start nil
  "Marker at the first char of the live viewport.  Everything BEFORE it is
frozen scrollback; the live grid is rewritten in place from here down.")

;;;; face construction ---------------------------------------------------------

(defvar agentty-grid--face-cache (make-hash-table :test 'equal))

(defconst agentty-grid--ansi16
  ["black" "red3" "green3" "yellow3" "blue2" "magenta3" "cyan3" "gray90"
   "gray50" "red" "green" "yellow" "DeepSkyBlue1" "magenta" "cyan" "white"]
  "Fallback names for the 16 ANSI colours (indices 0-15).")

(defun agentty-grid--color (spec)
  "Resolve a colour SPEC (nil|int|\"#rrggbb\") to an Emacs colour string or nil."
  (cond
   ((null spec) nil)
   ((stringp spec) spec)
   ((integerp spec)
    (if (< spec 16)
        (aref agentty-grid--ansi16 (max 0 (min 15 spec)))
      (agentty-grid--xterm256 (- spec 256))))
   (t nil)))

(defun agentty-grid--xterm256 (i)
  "Return \"#rrggbb\" for xterm-256 palette index I (0-255)."
  (cond
   ((< i 16) (aref agentty-grid--ansi16 i))
   ((< i 232)
    (let* ((n (- i 16))
           (r (/ n 36)) (g (/ (% n 36) 6)) (b (% n 6))
           (v (lambda (c) (if (zerop c) 0 (+ 55 (* c 40))))))
      (format "#%02x%02x%02x" (funcall v r) (funcall v g) (funcall v b))))
   (t
    (let ((l (+ 8 (* (- i 232) 10))))
      (format "#%02x%02x%02x" l l l)))))

(defun agentty-grid--face (fg bg attrs)
  "Build (and cache) an anonymous face plist for FG BG ATTRS."
  (let ((key (list fg bg attrs)))
    (or (gethash key agentty-grid--face-cache)
        (let ((face '())
              (inverse (/= 0 (logand attrs 32)))
              (fgc (agentty-grid--color fg))
              (bgc (agentty-grid--color bg)))
          (when inverse (cl-rotatef fgc bgc))
          (when fgc (setq face (plist-put face :foreground fgc)))
          (when bgc (setq face (plist-put face :background bgc)))
          (when (/= 0 (logand attrs 1))  (setq face (plist-put face :weight 'bold)))
          (when (/= 0 (logand attrs 4))  (setq face (plist-put face :slant 'italic)))
          (when (/= 0 (logand attrs 8))  (setq face (plist-put face :underline t)))
          (when (/= 0 (logand attrs 16)) (setq face (plist-put face :strike-through t)))
          (when (and inverse (null fgc) (null bgc))
            (setq face (plist-put face :inverse-video t)))
          (puthash key face agentty-grid--face-cache)
          face))))

(defun agentty-grid--apply-runs (bol line-end runs)
  "Apply RUNS (row-local BEG END FG BG ATTRS) to the line at [BOL LINE-END)."
  (cl-loop for run across runs do
           (let ((beg (nth 0 run)) (end (nth 1 run))
                 (fg (nth 2 run)) (bg (nth 3 run)) (attrs (nth 4 run)))
             (add-face-text-property
              (min line-end (+ bol beg))
              (min line-end (+ bol end))
              (agentty-grid--face fg bg attrs) nil))))

;;;; painting ------------------------------------------------------------------
;;
;; Flicker-free strategy: NEVER erase the buffer.  Grow/shrink the live region
;; by adding/removing only the delta lines at its end, and rewrite a line ONLY
;; when its text differs from what's already there.  No forced redisplay — the
;; filter mutates the buffer and Emacs's own redisplay coalesces the paints.

(defun agentty-grid--live-line-count (base)
  "Number of lines in the live region starting at BASE (exact, newline-based).
`count-lines' is unreliable here: with no trailing newline it can report a
count that makes the shrink path below trim characters off the LAST line every
frame — which is what made the bottom border erase second by second."
  (save-excursion
    (goto-char base)
    (let ((n 1))
      (while (search-forward "\n" nil t) (setq n (1+ n)))
      n)))

(defun agentty-grid--ensure-live (rows cols)
  "Ensure the live region holds exactly ROWS lines of width COLS, in place.
Creates the marker on first call; grows by appending blank lines and shrinks by
deleting trailing lines — never a wholesale erase (which flickers)."
  (unless agentty-grid--live-start
    (let ((inhibit-read-only t) (inhibit-modification-hooks t))
      (goto-char (point-max))
      ;; insertion-type nil: normal screen writes at the marker must NOT drag
      ;; it.  agentty-grid--append-scrollback advances it explicitly after
      ;; inserting history (term.el's home marker moving down).
      (setq agentty-grid--live-start (copy-marker (point) nil))))
  (let* ((inhibit-read-only t)
         (inhibit-modification-hooks t)
         (base (marker-position agentty-grid--live-start))
         (have (agentty-grid--live-line-count base))
         (blank (make-string cols ?\s)))
    (cond
     ((< have rows)                      ; grow: append blank lines
      (goto-char (point-max))
      (dotimes (_ (- rows have))
        (insert "\n" blank)))
     ((> have rows)                      ; shrink: drop whole trailing LINES
      ;; Delete from the end of line `rows-1` (0-based) to point-max, i.e. the
      ;; newline that starts line `rows` plus everything after it.  Never
      ;; touches the content of the last kept line.
      (goto-char base)
      (when (zerop (forward-line (1- rows)))
        (end-of-line)
        (when (< (point) (point-max))
          (delete-region (point) (point-max))))))))

(defun agentty-grid--append-scrollback (scroll)
  "Insert committed SCROLL rows as history, just above the home marker.
Each entry is [TEXT RUNS].  After inserting we advance the home marker past
them, so they become scrollback and the marker still points at screen row 0 —
exactly term.el's `term-home-marker' moving down as rows scroll off."
  (when (and agentty-grid--live-start (> (length scroll) 0))
    (let ((inhibit-read-only t) (inhibit-modification-hooks t))
      (save-excursion
        (goto-char (marker-position agentty-grid--live-start))
        (cl-loop for pair across scroll do
                 (let ((text (aref pair 0))
                       (runs (aref pair 1))
                       (bol (point)))
                   (insert text "\n")
                   (agentty-grid--apply-runs bol (1- (point)) runs)))
        ;; history now sits before point; the screen starts here
        (set-marker agentty-grid--live-start (point))))))

(defun agentty-grid--window-on-screen-p (win)
  "Non-nil if WIN is showing the SCREEN rather than scrolled up into history.
A terminal only auto-follows new output when you're at the screen; if you've
scrolled back to read scrollback, your view is left alone."
  (or (null agentty-grid--live-start)
      (>= (window-start win) (marker-position agentty-grid--live-start))))

(defun agentty-grid--paint (snap)
  "Apply one incremental SNAPSHOT to the current buffer without flicker.
SNAP = [COLS ROWS CROW CCOL CVIS FULL LIVE SCROLL]."
  (let* ((cols   (aref snap 0))
         (rows   (aref snap 1))
         (crow   (aref snap 2))
         (ccol   (aref snap 3))
         (cvis   (aref snap 4))
         (live   (aref snap 6))
         (scroll (aref snap 7))
         (inhibit-read-only t)
         (inhibit-modification-hooks t)
         ;; Windows currently showing the SCREEN (not scrolled up into
         ;; history).  Sampled BEFORE painting, since painting moves markers.
         (following (cl-remove-if-not
                     #'agentty-grid--window-on-screen-p
                     (get-buffer-window-list (current-buffer) nil t))))
    (setq agentty-grid--cols cols agentty-grid--rows rows)
    ;; 1. Committed rows join the frozen prefix (above the marker).
    (agentty-grid--append-scrollback scroll)
    ;; 2. Match the live region's line count to ROWS, in place (no erase).
    (agentty-grid--ensure-live rows cols)
    ;; 3. Rewrite each dirty live row — but ONLY if its text changed, so an
    ;;    unchanged row is never touched (no flicker, cheap).
    (let ((base (marker-position agentty-grid--live-start)))
      (cl-loop for entry across live do
               (let* ((rownum (aref entry 0))
                      (text   (aref entry 1))
                      (runs   (aref entry 2)))
                 (goto-char base)
                 (when (zerop (forward-line rownum))
                   (let* ((bol (point)) (eol (line-end-position))
                          (old (buffer-substring-no-properties bol eol)))
                     ;; The module only sends a row when it's DIRTY, so its
                     ;; faces may have changed even if the text didn't (e.g. the
                     ;; cursor cell's style moving as you type).  Rewrite text
                     ;; only when it differs, but ALWAYS clear + reapply faces
                     ;; so a moved cursor/highlight never leaves a stale colour.
                     (if (string= old text)
                         (set-text-properties bol eol nil)   ; clear old faces
                       (delete-region bol eol)
                       (goto-char bol)
                       (insert text))
                     (agentty-grid--apply-runs bol (line-end-position) runs)))))
      ;; 4. agentty draws its OWN cursor as a styled cell (the block in the
      ;;    composer), and the grid cursor field is intentionally invisible.  So
      ;;    HIDE Emacs's cursor and DON'T chase the reported row — moving point
      ;;    to a trailing blank row (agentty reports crow = term_h-1) put the
      ;;    Emacs cursor on an empty line and made its last row appear to erase.
      (setq cursor-type nil)
      (ignore crow ccol cvis))
    ;; ── SCROLLBACK (term.el's home-marker model) ──
    ;; The buffer is SCROLLBACK + SCREEN, contiguous.  Everything before
    ;; `agentty-grid--live-start' (the home marker) is history that scrolled off
    ;; the top; the screen is the live region from the marker to point-max.
    ;; Rows that scroll off arrive as Commit frames and are inserted before the
    ;; marker, so history grows in the buffer and Emacs gives us native
    ;; scrollback + a real scrollbar for free.
    ;;
    ;; Follow the screen only for windows already showing it; if the user has
    ;; scrolled up into history, leave their view alone (like every terminal).
    (let ((home (marker-position agentty-grid--live-start)))
      (dolist (win following)
        (when (window-live-p win)
          (set-window-start win home t))))))

(defvar agentty-grid--trace nil
  "When non-nil, append a diagnostic line per paint to this file path.")

(defun agentty-grid--log (fmt &rest args)
  (when agentty-grid--trace
    (write-region (concat (format-time-string "%H:%M:%S.%3N ")
                          (apply #'format fmt args) "\n")
                  nil agentty-grid--trace t 'silent)))

;;;; input ---------------------------------------------------------------------

(defun agentty-grid--send-key ()
  "Translate this command's key event to bytes and send to the process."
  (interactive)
  (when (process-live-p agentty-grid--proc)
    (let ((s (agentty-grid--keys->bytes (this-command-keys-vector)))) 
      (when (and s (> (length s) 0))
        (process-send-string agentty-grid--proc s)))))

(defun agentty-grid--keys->bytes (keys)
  "Encode a key vector KEYS to the terminal byte string agentty expects."
  (let ((out ""))
    (cl-loop for k across keys do
             (setq out (concat out (agentty-grid--key->bytes k))))
    out))

(defun agentty-grid--key->bytes (k)
  "Encode a single key event K to terminal bytes.  Never throws."
  (cond
   ((integerp k)
    (let* ((mods (event-modifiers k))
           (basic (event-basic-type k)))
      (cond
       ;; Control + a letter/punctuation -> the C0 control byte.  A terminal
       ;; derives it as (upcase char) XOR 0x40, which maps @->NUL, A-Z->1-26,
       ;; [->27 \\->28 ]->29 ^->30 _->31, and crucially C-/ -> 0x1F (same as
       ;; C-_).  Handle the whole range, not just a-z, so C-/ (agentty model
       ;; picker) sends 0x1F instead of a literal '/'.
       ((and (memq 'control mods) (integerp basic))
        (let* ((up (if (and (>= basic ?a) (<= basic ?z)) (- basic 32) basic))
               (ctl (cond
                     ((eq basic ?/) 31)          ; C-/ -> US (0x1F)
                     ((and (>= up 64) (<= up 95)) (logand up #x1f))
                     ((eq basic ?\ ) 0)          ; C-SPC handled below too
                     (t nil))))
          (if ctl (string ctl)
            (if (characterp basic) (string basic) ""))))
       ((and (memq 'meta mods) (characterp basic)) (concat "\e" (string basic)))
       ((characterp k) (string k))
       ((characterp basic) (string basic))
       (t ""))))
   ((symbolp k)
    (pcase k
      ('return "\r") ('C-m "\r") ('newline "\n")
      ('tab "\t") ('backtab "\e[Z")
      ('backspace (string 127)) ('delete "\e[3~")
      ('escape "\e")
      ('up "\e[A") ('down "\e[B") ('right "\e[C") ('left "\e[D")
      ('home "\e[H") ('end "\e[F")
      ('prior "\e[5~") ('next "\e[6~")
      ('insert "\e[2~")
      (_ "")))
   (t "")))

(defun agentty-grid--send-cx ()
  "Send a literal C-x to the process (since C-x is the Emacs prefix here)."
  (interactive)
  (when (process-live-p agentty-grid--proc)
    (process-send-string agentty-grid--proc (string 24))))

(defvar agentty-grid-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map [t] #'agentty-grid--send-key)
    (dotimes (i 128)
      (unless (= i 24)
        (define-key map (vector i) #'agentty-grid--send-key)))
    (dolist (sym '(return tab backtab backspace delete escape
                   up down left right home end prior next insert
                   C-return))
      (define-key map (vector sym) #'agentty-grid--send-key))
    (define-key map (kbd "C-x o") #'other-window)
    (define-key map (kbd "C-x b") #'switch-to-buffer)
    (define-key map (kbd "C-x C-x") #'agentty-grid--send-cx)
    map)
  "Keymap for `agentty-grid-mode'.")

;;;; mode ----------------------------------------------------------------------

(define-derived-mode agentty-grid-mode special-mode "agentty:grid"
  "Major mode for an agentty session rendered via the native grid module."
  (setq-local truncate-lines t
              buffer-read-only t
              cursor-in-non-selected-windows nil
              show-trailing-whitespace nil
              line-move-visual nil
              ;; don't let hl-line/blink flicker the canvas
              global-hl-line-mode nil)
  ;; Stable dark canvas independent of the user's theme (unstyled cells inherit
  ;; the buffer default; a light/tinted theme would wash them out).
  (face-remap-add-relative 'default :background "#0a0a0f" :foreground "#d8d8d8")
  (buffer-disable-undo)
  ;; Native scrollback UI: the buffer holds the whole transcript, so give it a
  ;; real scrollbar (and keep it usable with the mouse wheel) like a terminal.
  (when (display-graphic-p)
    (setq-local vertical-scroll-bar 'right)
    (ignore-errors (set-window-scroll-bars nil nil nil nil nil t)))
  (add-hook 'kill-buffer-hook #'agentty-grid--on-kill nil t)
  (add-hook 'window-size-change-functions #'agentty-grid--on-size nil t))

(defun agentty-grid--on-kill ()
  (when (process-live-p agentty-grid--proc)
    (ignore-errors (delete-process agentty-grid--proc)))
  (setq agentty-grid--proc nil)
  (when (and agentty-grid--handle (fboundp 'agentty-grid--free))
    (ignore-errors (agentty-grid--free agentty-grid--handle))
    (setq agentty-grid--handle nil)))

(defun agentty-grid--on-size (frame-or-win)
  "Re-resize the pty + decoder to the window's body size on layout change."
  (when-let ((win (get-buffer-window (current-buffer) t)))
    (when (or (eq frame-or-win (window-frame win)) (eq frame-or-win win))
      (agentty-grid--sync-size win))))

(defun agentty-grid--sync-size (win)
  "Push WIN's body dimensions to the pty (SIGWINCH) and the decoder.
On a WIDTH change the existing buffer content (scrollback + live rows) was laid
out at the old width and must be discarded so the new full frame re-renders
cleanly — exactly what a terminal does on reflow."
  (when (window-live-p win)
    (let ((cols (window-body-width win))
          (rows (window-body-height win)))
      (when (and (> cols 0) (> rows 0)
                 (or (/= cols agentty-grid--cols) (/= rows agentty-grid--rows)))
        (let ((width-changed (/= cols agentty-grid--cols)))
          (setq agentty-grid--cols cols agentty-grid--rows rows)
          (when agentty-grid--handle
            (ignore-errors (agentty-grid--resize agentty-grid--handle cols rows)))
          (when (process-live-p agentty-grid--proc)
            ;; SIGWINCH -> agentty re-renders a full frame at the new size.
            (ignore-errors (set-process-window-size agentty-grid--proc rows cols)))
          (when width-changed
            ;; discard the stale-width buffer; the incoming full frame rebuilds it
            (let ((inhibit-read-only t) (inhibit-modification-hooks t))
              (erase-buffer)
              (setq agentty-grid--live-start nil))))))))

;;;; entry point ---------------------------------------------------------------

(defvar agentty-grid-max-fps 60
  "Cap repaints at this many frames per second during streaming.
agentty streams frames far faster than the eye needs; coalescing many
decoded frames into one repaint is the main lag win.")

(defvar-local agentty-grid--paint-pending nil
  "Non-nil (a timer) when a coalesced repaint is already scheduled.")

(defun agentty-grid--filter (proc bytes)
  "Process filter: feed agentty's raw BYTES to the decoder; coalesce repaints.
Emacs calls this on every output chunk.  Feeding just DECODES (cheap, dirty
rows accumulate in the module); the actual buffer paint is COALESCED to at
most `agentty-grid-max-fps' so a burst of streaming frames collapses into one
repaint — that coalescing is the streaming-lag fix."
  (let ((buf (process-buffer proc)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (condition-case err
            (when agentty-grid--handle
              (when (string-match-p "\e\\[6n" bytes)
                (process-send-string proc "\e[1;1R"))
              (agentty-grid--feed agentty-grid--handle bytes)
              (unless agentty-grid--paint-pending
                (setq agentty-grid--paint-pending
                      (run-with-timer
                       (/ 1.0 (max 1 agentty-grid-max-fps)) nil
                       #'agentty-grid--flush-paint buf))))
          (error (agentty-grid--log "filter ERROR: %S" err)))))))

(defun agentty-grid--flush-paint (buf)
  "Drain all accumulated dirty rows for BUF and paint them in one pass."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq agentty-grid--paint-pending nil)
      (condition-case err
          (when agentty-grid--handle
            (let ((snap (agentty-grid--drain agentty-grid--handle)))
              (when snap (agentty-grid--paint snap))))
        (error (agentty-grid--log "paint ERROR: %S" err))))))

(defun agentty-grid--sentinel (proc _event)
  "Note when agentty exits."
  (unless (process-live-p proc)
    (let ((buf (process-buffer proc)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (goto-char (point-max))
            (insert "\n[agentty exited]\n")))))))

(defun agentty-grid-spawn (buf program args cwd win)
  "Run agentty in BUF via make-process (pty) + a grid-decoding filter."
  (with-current-buffer buf
    (agentty-grid-mode)
    (let* ((cols (max 20 (window-body-width win)))
           (rows (max 4 (window-body-height win)))
           (h (agentty-grid--new cols rows)))
      (unless h (error "agentty-grid: failed to create decoder"))
      (setq agentty-grid--handle h
            agentty-grid--cols cols
            agentty-grid--rows rows
            agentty-grid--live-start nil)
      (let* ((process-connection-type t)
             (default-directory (or (and cwd (file-name-as-directory cwd))
                                    default-directory))
             (process-environment
              (append (list "AGENTTY_HOST=emacs" "TERM=xterm-256color")
                      process-environment))
             (proc (make-process
                    :name "agentty"
                    :buffer buf
                    :command (cons program args)
                    :connection-type 'pty
                    :coding 'binary        ; raw bytes; raw-text corrupts frames
                    :noquery t
                    :filter #'agentty-grid--filter
                    :sentinel #'agentty-grid--sentinel)))
        (setq agentty-grid--proc proc)
        (set-process-query-on-exit-flag proc nil)
        (set-process-coding-system proc 'binary 'binary)
        (ignore-errors (set-process-window-size proc rows cols)))
      (agentty-grid--log "spawn: prog=%s %dx%d handle=%s" program cols rows h)
      buf)))

(defun agentty-grid-send-string (buf string)
  "Type STRING into BUF's agentty session."
  (with-current-buffer buf
    (when (process-live-p agentty-grid--proc)
      (process-send-string agentty-grid--proc string))))

(defun agentty-grid-live-p (buf)
  "Non-nil if BUF has a live grid session."
  (and (buffer-live-p buf)
       (process-live-p (buffer-local-value 'agentty-grid--proc buf))))

(provide 'agentty-grid)
;;; agentty-grid.el ends here
