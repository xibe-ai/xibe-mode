;;; agentty-grid.el --- Native grid renderer for agentty (no vterm)  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; A vterm-free backend for the agentty dock.  agentty, launched with
;; AGENTTY_HOST=emacs, emits BINARY GRID FRAMES (maya::RenderBackend::Grid)
;; instead of ANSI: an APC-wrapped stream of cell runs + a style table.  The
;; companion dynamic module `agentty-grid.so' owns the pty and the hot decode
;; loop; it hands us, on each poll, an INCREMENTAL snapshot:
;;
;;   [COLS ROWS CUR-ROW CUR-COL CUR-VIS FULL LIVE-ROWS SCROLL-ROWS]
;;
;; LIVE-ROWS is a vector of [ROWNUM TEXT RUNS] triples for the rows that
;; changed since the last poll (the live viewport); SCROLL-ROWS is a vector of
;; [TEXT RUNS] pairs for rows the app just committed to history (scrollback).
;; RUNS are row-local (BEG END FG BG ATTRS): FG/BG are nil | int (0-15 named,
;; 16-271 = 256-index+256) | "#rrggbb"; ATTRS is a bitmask.
;;
;; The buffer has two regions: a FROZEN SCROLLBACK PREFIX (committed history,
;; appended-to and never rewritten) and the LIVE VIEWPORT below it (rewritten
;; in place each poll).  A marker separates them.  Scrolled-off turns land in
;; the frozen prefix, so Emacs's own window gives real scrollback (C-v/M-v,
;; isearch, copy) -- and it's fast because only damaged rows are touched.
;; vterm remains the fallback in agentty-agent.el when the module can't build.

;;; Code:

(require 'cl-lib)

(defgroup agentty-grid nil
  "Native grid renderer for the agentty dock."
  :group 'agentty)

(defcustom agentty-grid-poll-interval 0.03
  "Seconds between pty drains while the agent buffer is displayed.
~33 Hz.  The C module coalesces frames, so a poll that finds nothing new
returns nil cheaply and paints nothing."
  :type 'number :group 'agentty-grid)

(defvar agentty-grid--module-loaded nil)

;;;; module loading ------------------------------------------------------------

(defconst agentty-grid--dir
  (or (and load-file-name (file-name-directory load-file-name))
      (and buffer-file-name (file-name-directory buffer-file-name))
      (ignore-errors
        (file-name-directory (locate-library "agentty-grid.el")))
      (ignore-errors
        (file-name-directory (locate-library "agentty-grid"))))
  "Directory this file was loaded from.  Captured at load time so the compiled
module (`agentty-grid.so') is found regardless of the running Emacs's
`default-directory' (which is where the bug was: a require'd file has nil
`load-file-name', so the old path fell through to a wrong cwd).")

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
       (fboundp 'agentty-grid--spawn)))

(declare-function agentty-grid--spawn "agentty-grid.so")
(declare-function agentty-grid--poll "agentty-grid.so")
(declare-function agentty-grid--send "agentty-grid.so")
(declare-function agentty-grid--resize "agentty-grid.so")
(declare-function agentty-grid--alive-p "agentty-grid.so")
(declare-function agentty-grid--kill "agentty-grid.so")

;;;; per-buffer state ----------------------------------------------------------

(defvar-local agentty-grid--handle nil "Session handle from the module.")
(defvar-local agentty-grid--timer nil  "Poll timer for this buffer.")
(defvar-local agentty-grid--cols 0)
(defvar-local agentty-grid--rows 0)
(defvar-local agentty-grid--live-start nil
  "Marker at the first char of the live viewport.  Everything BEFORE it is
frozen scrollback (committed history, never rewritten); the live grid is
rewritten in place from here down.")
(defvar-local agentty-grid--follow nil
  "Optional (funcall FN PAYLOAD) hook for OSC-style follow-along.")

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
  "Apply RUNS (row-local BEG END FG BG ATTRS) to the line at [BOL LINE-END).
Only explicit run colours are applied — unstyled cells keep the buffer's own
`default' face.  Colours are PREPENDED (append=nil) so they take priority over
any inherited face (a theme's `default' foreground must not override them,
which is exactly what made grid text render invisible under a custom theme)."
  (cl-loop for run across runs do
           (let ((beg (nth 0 run)) (end (nth 1 run))
                 (fg (nth 2 run)) (bg (nth 3 run)) (attrs (nth 4 run)))
             (add-face-text-property
              (min line-end (+ bol beg))
              (min line-end (+ bol end))
              (agentty-grid--face fg bg attrs) nil))))

;;;; painting ------------------------------------------------------------------

(defun agentty-grid--reset-live (rows cols)
  "(Re)build the live region: ROWS blank lines of COLS, starting at the marker.
Everything before `agentty-grid--live-start' (frozen scrollback) is preserved."
  (let ((inhibit-read-only t)
        (inhibit-modification-hooks t)
        (blank (make-string cols ?\s))
        (start (if agentty-grid--live-start
                   (marker-position agentty-grid--live-start)
                 (point-min))))
    (delete-region start (point-max))
    (goto-char start)
    (unless agentty-grid--live-start
      (setq agentty-grid--live-start (copy-marker start nil)))
    (set-marker agentty-grid--live-start start)
    (set-marker-insertion-type agentty-grid--live-start nil)
    (dotimes (i rows)
      (insert blank)
      (when (< (1+ i) rows) (insert "\n")))))

(defun agentty-grid--live-count ()
  "Number of lines in the live region (from the marker to point-max)."
  (if agentty-grid--live-start
      (1+ (count-lines (marker-position agentty-grid--live-start) (point-max)))
    0))

(defun agentty-grid--append-scrollback (scroll)
  "Append committed SCROLL rows ([TEXT RUNS] pairs) to the frozen prefix.
Inserts them just before the live-region marker so they become permanent
history above the live viewport."
  (when (and agentty-grid--live-start (> (length scroll) 0))
    (let ((inhibit-read-only t)
          (inhibit-modification-hooks t))
      (save-excursion
        (goto-char (marker-position agentty-grid--live-start))
        ;; insert scrollback lines BEFORE the marker (insertion-type nil keeps
        ;; the marker advancing past them, so it stays at the live region).
        (cl-loop for pair across scroll do
                 (let ((text (aref pair 0))
                       (runs (aref pair 1))
                       (bol (point)))
                   (insert text "\n")
                   (agentty-grid--apply-runs bol (1- (point)) runs)))))))

(defun agentty-grid--paint (snap)
  "Apply one incremental SNAPSHOT to the current buffer.
SNAP = [COLS ROWS CROW CCOL CVIS FULL LIVE SCROLL]."
  (let* ((cols   (aref snap 0))
         (rows   (aref snap 1))
         (crow   (aref snap 2))
         (ccol   (aref snap 3))
         (cvis   (aref snap 4))
         (full   (aref snap 5))
         (live   (aref snap 6))
         (scroll (aref snap 7))
         (inhibit-read-only t)
         (inhibit-modification-hooks t))
    (setq agentty-grid--cols cols agentty-grid--rows rows)
    ;; 1. Scrollback first: committed rows join the frozen prefix.
    (agentty-grid--append-scrollback scroll)
    ;; 2. Reshape the live region on a full frame or a row-count change.
    (when (or full (null agentty-grid--live-start)
              (/= (agentty-grid--live-count) rows))
      (agentty-grid--reset-live rows cols))
    ;; 3. Rewrite only the dirty live rows (relative to the marker).
    (let ((base (marker-position agentty-grid--live-start)))
      (cl-loop for entry across live do
               (let ((rownum (aref entry 0))
                     (text   (aref entry 1))
                     (runs   (aref entry 2)))
                 (goto-char base)
                 (when (zerop (forward-line rownum))
                   (let ((bol (point)) (eol (line-end-position)))
                     (delete-region bol eol)
                     (goto-char bol)
                     (insert text)
                     (agentty-grid--apply-runs bol (point) runs)))))
      ;; 4. Cursor at CROW/CCOL within the live region.
      (goto-char base)
      (when (zerop (forward-line crow))
        (forward-char (min ccol (max 0 (- (line-end-position) (point)))))
        (setq cursor-type (if (zerop cvis) nil 'box))))
    ;; 5. Display: anchor every window showing this buffer to the top so the
    ;;    whole grid is visible.  force flag nil (not t) so the anchor always
    ;;    takes; force-window-update flags the window dirty from the timer.
    (dolist (win (get-buffer-window-list (current-buffer) nil t))
      (set-window-start win (point-min))
      (force-window-update win))))

(defvar agentty-grid--trace nil
  "When non-nil, append a diagnostic line per tick/paint to this file path.")

(defun agentty-grid--log (fmt &rest args)
  (when agentty-grid--trace
    (let ((line (concat (format-time-string "%H:%M:%S.%3N ")
                        (apply #'format fmt args) "\n")))
      (write-region line nil agentty-grid--trace t 'silent))))

(defun agentty-grid--tick (buf)
  "Poll BUF's session and paint if there's a new frame.
Wrapped so a transient paint/poll error NEVER kills the repeating timer
(which would freeze the dock) — the error is logged and the next tick retries."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (condition-case err
          (if (and agentty-grid--handle
                   (agentty-grid--alive-p agentty-grid--handle))
              (let ((snap (agentty-grid--poll agentty-grid--handle)))
                (when snap
                  (agentty-grid--paint snap)
                  ;; Timer runs against a NON-Emacs fd: Emacs won't wake for the
                  ;; pty, so force a redisplay of the freshly painted rows.
                  (when (get-buffer-window buf t)
                    (redisplay))))
            (agentty-grid--stop-timer)
            (let ((inhibit-read-only t))
              (goto-char (point-max))
              (insert "\n[agentty exited]\n")))
        (error
         (agentty-grid--log "tick ERROR: %S" err))))))

(defun agentty-grid--start-timer ()
  (unless agentty-grid--timer
    (setq agentty-grid--timer
          (run-with-timer 0 agentty-grid-poll-interval
                          #'agentty-grid--tick (current-buffer)))))

(defun agentty-grid--stop-timer ()
  (when agentty-grid--timer
    (cancel-timer agentty-grid--timer)
    (setq agentty-grid--timer nil)))

;;;; input ---------------------------------------------------------------------

(defun agentty-grid--send-key ()
  "Translate this command's key event to bytes and send to the pty."
  (interactive)
  (when (and agentty-grid--handle (agentty-grid--alive-p agentty-grid--handle))
    (let* ((keys (this-command-keys-vector))
           (s (agentty-grid--keys->bytes keys)))
      (when s (agentty-grid--send agentty-grid--handle s)))))

(defun agentty-grid--keys->bytes (keys)
  "Encode a key vector KEYS to the terminal byte string agentty expects."
  (let ((out ""))
    (cl-loop for k across keys do
             (setq out (concat out (agentty-grid--key->bytes k))))
    out))

(defun agentty-grid--char->string (c)
  "Return a 1-char string for C, or nil if C isn't a valid character."
  (and (characterp c) (string c)))

(defun agentty-grid--key->bytes (k)
  "Encode a single key event K to terminal bytes.  Never throws: any key that
isn't a plain character or a known special key encodes to the empty string."
  (cond
   ((integerp k)
    (let* ((mods (event-modifiers k))
           (basic (event-basic-type k)))
      (cond
       ((and (memq 'control mods) (integerp basic) (<= ?a basic ?z))
        (string (- basic ?a -1)))
       ((and (memq 'control mods) (eq basic ?\ )) (string 0))
       ((and (memq 'meta mods) (characterp basic))
        (concat "\e" (string basic)))
       ;; a bare character (no modifiers, or shift only) -> itself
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
  "Send a literal C-x to the pty (since C-x is the Emacs prefix here)."
  (interactive)
  (when (and agentty-grid--handle (agentty-grid--alive-p agentty-grid--handle))
    (agentty-grid--send agentty-grid--handle (string 24))))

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
              global-hl-line-mode nil
              ;; the grid draws its own cells edge-to-edge; kill line-wrap glyphs
              ;; and any hl-line/whitespace overlays that would fight it.
              line-move-visual nil)
  ;; Pin a stable dark background + light default foreground for THIS buffer,
  ;; independent of the user's theme.  agentty's grid sends explicit colours for
  ;; styled cells, but unstyled cells inherit the buffer `default' — under a
  ;; light or oddly-tinted theme that made text render invisible.  A buffer-
  ;; local face remap fixes the canvas without touching the global theme.
  (face-remap-add-relative 'default :background "#0a0a0f" :foreground "#d8d8d8")
  (buffer-disable-undo)
  (add-hook 'kill-buffer-hook #'agentty-grid--on-kill nil t)
  (add-hook 'window-size-change-functions #'agentty-grid--on-size nil t))

(defun agentty-grid--on-kill ()
  (agentty-grid--stop-timer)
  (when (and agentty-grid--handle
             (fboundp 'agentty-grid--kill))
    (ignore-errors (agentty-grid--kill agentty-grid--handle))
    (setq agentty-grid--handle nil)))

(defun agentty-grid--on-size (frame-or-win)
  "Re-resize the pty to the window's body size on layout change."
  (when-let ((win (get-buffer-window (current-buffer) t)))
    (when (or (eq frame-or-win (window-frame win)) (eq frame-or-win win))
      (agentty-grid--sync-size win))))

(defun agentty-grid--sync-size (win)
  "Push WIN's body dimensions to the pty."
  (when (and (window-live-p win) agentty-grid--handle)
    (let ((cols (window-body-width win))
          (rows (window-body-height win)))
      (when (and (> cols 0) (> rows 0)
                 (or (/= cols agentty-grid--cols) (/= rows agentty-grid--rows)))
        (ignore-errors (agentty-grid--resize agentty-grid--handle cols rows))))))

;;;; entry point ---------------------------------------------------------------

(defun agentty-grid-spawn (buf program args cwd win)
  "Spawn agentty in BUF via the grid module, sized to WIN.
PROGRAM is the executable, ARGS a list of flag strings, CWD the working dir."
  (with-current-buffer buf
    (agentty-grid-mode)
    (let* ((cols (max 20 (window-body-width win)))
           (rows (max 4 (window-body-height win)))
           (argstr (mapconcat #'identity args " "))
           (h (agentty-grid--spawn program argstr (or cwd "") cols rows)))
      (unless h (error "agentty-grid: failed to spawn %s" program))
      (agentty-grid--log "spawn: prog=%s cols=%d rows=%d win-body=%sx%s handle=%s"
                         program cols rows
                         (window-body-width win) (window-body-height win) h)
      (setq agentty-grid--handle h
            agentty-grid--cols cols
            agentty-grid--rows rows
            agentty-grid--live-start nil)
      ;; agentty is event-driven (fps=0): it emits a 1-row pre-frame before the
      ;; layout settles, then re-renders on change.  Prime SYNCHRONOUSLY until
      ;; we've painted a settled frame (content taller than the pre-frame) or a
      ;; timeout — so the dock shows real content the instant it opens, never a
      ;; lone blank line.  sleep-for lets wall-clock pass so agentty renders.
      (let ((deadline (+ (float-time) 1.5))
            (painted-real nil))
        (while (and (< (float-time) deadline) (not painted-real))
          (sleep-for 0.02)
          (when-let ((snap (agentty-grid--poll h)))
            (agentty-grid--paint snap)
            ;; a "real" frame has settled content: more than a couple rows
            (when (> (aref snap 1) 3) (setq painted-real t))))
        (agentty-grid--log "prime done: real=%s buf-lines=%s"
                           painted-real (count-lines (point-min) (point-max))))
      (agentty-grid--start-timer)
      buf)))

(defun agentty-grid-send-string (buf string)
  "Type STRING into BUF's agentty session."
  (with-current-buffer buf
    (when (and agentty-grid--handle (agentty-grid--alive-p agentty-grid--handle))
      (agentty-grid--send agentty-grid--handle string))))

(defun agentty-grid-live-p (buf)
  "Non-nil if BUF has a live grid session."
  (and (buffer-live-p buf)
       (with-current-buffer buf
         (and agentty-grid--handle
              (agentty-grid--alive-p agentty-grid--handle)))))

(provide 'agentty-grid)
;;; agentty-grid.el ends here
