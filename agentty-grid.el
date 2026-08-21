;;; agentty-grid.el --- Native grid renderer for agentty (no vterm)  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; A vterm-free backend for the agentty dock.  agentty, launched with
;; AGENTTY_HOST=emacs, emits BINARY GRID FRAMES (maya::RenderBackend::Grid)
;; instead of ANSI: an APC-wrapped stream of cell runs + a style table.  The
;; companion dynamic module `agentty-grid.so' owns the pty and the hot decode
;; loop; it hands us, on each poll, a fully-resolved snapshot:
;;
;;   [COLS ROWS CUR-ROW CUR-COL CUR-VIS TEXT RUNS]
;;
;; where TEXT is the whole grid (ROWS lines of COLS chars, \n-joined) and RUNS
;; is a vector of (BEG END FG BG ATTRS) descriptors in CHARACTER positions.
;; FG/BG are nil (default) | an int (0-15 named, 16-271 = 256-index+256) |
;; "#rrggbb"; ATTRS is a bitmask (bold dim italic underline strike inverse).
;;
;; All we do here is: drive a poll timer, splat TEXT into the buffer, and
;; apply faces from the runs.  No terminal emulation, no ANSI reparse -- the
;; C module already resolved every cell.  This is the "great rendering,
;; native speed" path; vterm remains the fallback in agentty-agent.el when the
;; module can't be built (non-Linux, no compiler, dynamic modules disabled).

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

(defun agentty-grid--module-path ()
  "Absolute path to the compiled grid module, or nil if not built."
  (let* ((dir (file-name-directory (or load-file-name buffer-file-name
                                       default-directory)))
         (so (expand-file-name "agentty-grid.so" dir)))
    (and (file-exists-p so) so)))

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
(defvar-local agentty-grid--follow nil
  "Optional (funcall FN PAYLOAD) hook for OSC-style follow-along.")

;;;; face construction ---------------------------------------------------------
;;
;; A run gives us FG BG (nil|int|hex) + ATTRS bits.  We turn that into an
;; anonymous face plist and cache it so identical runs across frames reuse one
;; face object (Emacs interns them by `equal' when we cache).

(defvar agentty-grid--face-cache (make-hash-table :test 'equal))

(defconst agentty-grid--ansi16
  ;; xterm default 16-colour palette, so named indices render close to vterm.
  ["black" "red3" "green3" "yellow3" "blue2" "magenta3" "cyan3" "gray90"
   "gray50" "red" "green" "yellow" "DeepSkyBlue1" "magenta" "cyan" "white"]
  "Fallback names for the 16 ANSI colours (indices 0-15).")

(defun agentty-grid--color (spec)
  "Resolve a colour SPEC (nil|int|\"#rrggbb\") to an Emacs colour string or nil.
Ints 0-15 are the ANSI 16; 16-271 map to xterm-256 index (spec-256); a
string is a literal hex colour."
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
   ((< i 232)                            ; 6x6x6 colour cube
    (let* ((n (- i 16))
           (r (/ n 36)) (g (/ (% n 36) 6)) (b (% n 6))
           (v (lambda (c) (if (zerop c) 0 (+ 55 (* c 40))))))
      (format "#%02x%02x%02x" (funcall v r) (funcall v g) (funcall v b))))
   (t                                    ; grayscale ramp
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

;;;; painting ------------------------------------------------------------------

(defun agentty-grid--ensure-lines (n cols)
  "Make the current buffer hold exactly N lines of COLS spaces."
  (let ((inhibit-read-only t)
        (inhibit-modification-hooks t)
        (blank (make-string cols ?\s)))
    (erase-buffer)
    (dotimes (i n)
      (insert blank)
      (when (< (1+ i) n) (insert "\n")))))

(defun agentty-grid--goto-row (row)
  "Move point to the start of grid ROW (0-based).  Returns non-nil if it exists."
  (goto-char (point-min))
  (zerop (forward-line row)))

(defun agentty-grid--paint (snap)
  "Apply one incremental SNAPSHOT to the current buffer.
SNAP = [COLS ROWS CROW CCOL CVIS FULL ROWS] where each ROWS entry is
[ROWNUM TEXT RUNS] and RUNS are row-local (BEG END FG BG ATTRS)."
  (let* ((cols (aref snap 0))
         (rows (aref snap 1))
         (crow (aref snap 2))
         (ccol (aref snap 3))
         (cvis (aref snap 4))
         (full (aref snap 5))
         (dirty (aref snap 6))
         (inhibit-read-only t)
         (inhibit-modification-hooks t))
    (setq agentty-grid--cols cols agentty-grid--rows rows)
    ;; On a full frame (first paint / resize / clear) reshape the buffer to the
    ;; right number of blank rows; row replacements below then fill them in.
    (when (or full (/= (line-number-at-pos (point-max)) rows))
      (agentty-grid--ensure-lines rows cols))
    ;; Rewrite ONLY the dirty rows -- this is the hot path; untouched rows keep
    ;; their text + faces, so Emacs redisplay repaints just the changed lines.
    (cl-loop for entry across dirty do
             (let ((rownum (aref entry 0))
                   (text   (aref entry 1))
                   (runs   (aref entry 2)))
               (when (agentty-grid--goto-row rownum)
                 (let ((bol (point))
                       (eol (line-end-position)))
                   (delete-region bol eol)
                   (goto-char bol)
                   (insert text)
                   (let ((line-end (point)))
                     (add-face-text-property bol line-end 'default t)
                     (cl-loop for run across runs do
                              (let ((beg (nth 0 run)) (end (nth 1 run))
                                    (fg (nth 2 run)) (bg (nth 3 run))
                                    (attrs (nth 4 run)))
                                (add-face-text-property
                                 (min line-end (+ bol beg))
                                 (min line-end (+ bol end))
                                 (agentty-grid--face fg bg attrs) t)))))))
             )
    ;; place point at the cursor cell
    (when (agentty-grid--goto-row crow)
      (forward-char (min ccol (max 0 (- (line-end-position) (point)))))
      (setq cursor-type (if (zerop cvis) nil 'box)))
    ;; pin the viewport to the top -- the grid IS the window
    (when-let ((win (get-buffer-window (current-buffer) t)))
      (set-window-start win (point-min) t))))

(defun agentty-grid--tick (buf)
  "Poll BUF's session and paint if there's a new frame."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (if (and agentty-grid--handle
               (agentty-grid--alive-p agentty-grid--handle))
          (when-let ((snap (agentty-grid--poll agentty-grid--handle)))
            (agentty-grid--paint snap))
        ;; child died -> stop the timer, note it in the buffer
        (agentty-grid--stop-timer)
        (let ((inhibit-read-only t))
          (goto-char (point-max))
          (insert "\n[agentty exited]\n"))))))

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

(defun agentty-grid--key->bytes (k)
  "Encode a single key event K to terminal bytes."
  (cond
   ((integerp k)
    (let ((mods (event-modifiers k))
          (basic (event-basic-type k)))
      (cond
       ;; C-<letter> -> control byte
       ((and (memq 'control mods) (integerp basic) (<= ?a basic ?z))
        (string (- basic ?a -1)))
       ((and (memq 'control mods) (eq basic ?\ )) (string 0)) ; C-SPC -> NUL
       ((memq 'meta mods)                                     ; M-x -> ESC x
        (concat "\e" (string basic)))
       ((eq k 'return) "\r")
       ((integerp k) (string k))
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
    ;; Route (almost) everything to the pty.  We bind the printable + control
    ;; range and the special keys to the sender; C-x stays a live Emacs prefix
    ;; so the dock remains escapable (C-x o, C-x b, ...).
    (define-key map [t] #'agentty-grid--send-key)
    ;; printable ASCII + common controls, EXCEPT C-x (24) which we keep as an
    ;; Emacs prefix -- binding it to a command would make "C-x o" undefinable.
    (dotimes (i 128)
      (unless (= i 24)                  ; C-x
        (define-key map (vector i) #'agentty-grid--send-key)))
    (dolist (sym '(return tab backtab backspace delete escape
                   up down left right home end prior next insert
                   C-return))
      (define-key map (vector sym) #'agentty-grid--send-key))
    ;; keep the dock escapable without going through agentty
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
              global-hl-line-mode nil)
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
      (setq agentty-grid--handle h
            agentty-grid--cols cols
            agentty-grid--rows rows)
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
