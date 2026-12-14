;;; xibe-explorer.el --- Zed-style file-tree sidebar  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; A purpose-built, Zed-quality file tree for the Explorer dock.
;;
;; Design (what makes it feel native):
;;  • INCREMENTAL rendering — expanding/collapsing a directory inserts or
;;    deletes exactly that subtree's lines.  No full repaint, no flicker,
;;    point and scroll position never move under you.
;;  • Point preservation BY PATH — a refresh puts you back on the same
;;    entry, not the same line number.
;;  • ASYNC git status — the tree paints instantly; dirty/untracked colors
;;    arrive when git answers (never blocks the UI).
;;  • Auto-refresh via file notifications on expanded directories,
;;    debounced, position-preserving.
;;  • File operations: new file / new dir / rename / delete / copy path.
;;  • Zed-style look: chevrons, faint indent guides, dirs-first sorting,
;;    git colors on names, no line numbers, no mode line.

;;; Code:

(require 'xibe-workspace)
(require 'xibe-layout)
(require 'subr-x)
(require 'filenotify)

;;;; faces ---------------------------------------------------------------------

(defface xibe-explorer-dir
  '((t :inherit font-lock-function-name-face :weight semibold))
  "Directories." :group 'xibe)
(defface xibe-explorer-file '((t :inherit default))
  "Files." :group 'xibe)
(defface xibe-explorer-chevron '((t :inherit shadow))
  "Expand/collapse chevrons." :group 'xibe)
(defface xibe-explorer-guide
  '((t :inherit shadow :foreground unspecified))
  "Indent guides (kept very faint via `xibe-explorer-guide-char')."
  :group 'xibe)
(defface xibe-explorer-modified '((t :inherit warning))
  "Git-modified entries." :group 'xibe)
(defface xibe-explorer-untracked '((t :inherit success))
  "Git-untracked entries." :group 'xibe)
(defface xibe-explorer-ignored '((t :inherit shadow))
  "Dotfiles and other de-emphasized entries." :group 'xibe)
(defface xibe-explorer-hover
  '((((background dark))  :background "#2a2a2a")
    (((background light)) :background "#e8e8e8"))
  "Subtle hover highlight for tree entries (calmer than `highlight')."
  :group 'xibe)

(defface xibe-explorer-root
  '((t :inherit mode-line-emphasis :weight bold))
  "Workspace header." :group 'xibe)

;;;; options -------------------------------------------------------------------

(defcustom xibe-explorer-ignore
  '(".git" ".hg" ".svn" "node_modules" ".DS_Store" "__pycache__"
    ".mypy_cache" ".pytest_cache" ".venv" "target" "dist")
  "Names hidden from the tree." :type '(repeat string) :group 'xibe)

(defcustom xibe-explorer-guide-char "│"
  "Character used for indent guides (\"\" disables them)."
  :type 'string :group 'xibe)

(defcustom xibe-explorer-auto-refresh t
  "Refresh automatically when files change under expanded directories."
  :type 'boolean :group 'xibe)

(defvar xibe-explorer-buffer-name "*xibe-explorer*")

;;;; state ---------------------------------------------------------------------

(defvar-local xibe-explorer--expanded nil "Hash: expanded dir paths.")
(defvar-local xibe-explorer--git nil
  "Hash: path → git state symbol (`modified' or `untracked').")
(defvar-local xibe-explorer--git-proc nil "In-flight git process.")
(defvar-local xibe-explorer--watches nil "List of filenotify descriptors.")
(defvar-local xibe-explorer--refresh-timer nil "Debounce timer.")

;;;; git status (async) --------------------------------------------------------

(defun xibe-explorer--parse-git-z (text root)
  "Parse NUL-delimited `git status --porcelain -z' TEXT under ROOT.
Return a hash mapping each dirty path (and its ancestor dirs) to a
state symbol (`untracked' or `modified').  -z output is neither quoted
nor escaped, so paths are taken verbatim."
  (let ((tbl (make-hash-table :test 'equal)))
    (dolist (rec (split-string text "\0" t))
      ;; a valid record is "XY PATH" (space at index 2); a rename's trailing
      ;; bare orig-path token lacks that space and is skipped.
      (let* ((xy    (and (> (length rec) 3)
                         (eq (aref rec 2) ?\s)
                         (substring rec 0 2)))
             (state (and xy (if (string-prefix-p "??" rec) 'untracked 'modified)))
             (rel   (and state (substring rec 3)))
             (path  (and rel (expand-file-name rel root))))
        (when path
          (puthash (directory-file-name path) state tbl)
          ;; ancestors inherit the strongest child state
          (let ((d (file-name-directory path)))
            (while (and d (string-prefix-p root d)
                        (> (length d) (length root)))
              (let ((key (directory-file-name d)))
                (unless (eq (gethash key tbl) 'modified)
                  (puthash key state tbl)))
              (setq d (file-name-directory (directory-file-name d))))))))
    tbl))

(defun xibe-explorer--git-refresh (root)
  "Start an async git-status collection for ROOT; repaint colors on arrival."
  (when (process-live-p xibe-explorer--git-proc)
    (kill-process xibe-explorer--git-proc))
  (setq xibe-explorer--git-proc nil)
  (when (file-directory-p (expand-file-name ".git" root))
    (let ((buf (current-buffer))
          (out (generate-new-buffer " *xibe-git*"))
          (default-directory root))     ; captured by make-process as the cwd
      (setq xibe-explorer--git-proc
            (make-process
             :name "xibe-explorer-git" :buffer out :noquery t
             :command (list "git" "-C" root "status" "--porcelain" "-z" "-uall")
             :sentinel
             (lambda (proc _ev)
               (when (memq (process-status proc) '(exit signal))
                 (unwind-protect
                     (when (and (eq (process-status proc) 'exit)
                                (zerop (process-exit-status proc))
                                (buffer-live-p buf))
                       (let ((tbl (xibe-explorer--parse-git-z
                                   (with-current-buffer (process-buffer proc)
                                     (buffer-substring-no-properties
                                      (point-min) (point-max)))
                                   root)))
                         (with-current-buffer buf
                           (setq xibe-explorer--git tbl)
                           (xibe-explorer--repaint-faces))))
                   ;; cleanup on EVERY terminal state (exit, kill, error):
                   (when (buffer-live-p (process-buffer proc))
                     (kill-buffer (process-buffer proc)))
                   (when (eq proc xibe-explorer--git-proc)
                     (setq xibe-explorer--git-proc nil)))))))
      out)))

(defun xibe-explorer--face-for (abs dirp)
  "Face for entry ABS (directory when DIRP)."
  (pcase (and xibe-explorer--git
              (gethash (directory-file-name abs) xibe-explorer--git))
    ('modified 'xibe-explorer-modified)
    ('untracked 'xibe-explorer-untracked)
    (_ (cond ((string-prefix-p "." (file-name-nondirectory
                                    (directory-file-name abs)))
              'xibe-explorer-ignored)
             (dirp 'xibe-explorer-dir)
             (t 'xibe-explorer-file)))))

(defun xibe-explorer--repaint-faces ()
  "Re-face every visible row from the current git table (no re-layout)."
  (let ((inhibit-read-only t))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (when-let* ((abs (get-text-property (point) 'xibe-path)))
          (let* ((dirp (get-text-property (point) 'xibe-dir))
                 (face (xibe-explorer--face-for abs dirp))
                 (beg (+ (line-beginning-position)
                         (or (get-text-property (point) 'xibe-name-col) 0))))
            (put-text-property beg (line-end-position) 'face face)))
        (forward-line 1)))))

;;;; tree rendering (incremental) ---------------------------------------------

(defun xibe-explorer--list (dir)
  "Child entries of DIR: dirs first, each case-insensitively sorted."
  (let (dirs files)
    (dolist (name (ignore-errors (directory-files dir nil nil t)))
      (unless (or (member name '("." ".."))
                  (member name xibe-explorer-ignore))
        (let ((abs (expand-file-name name dir)))
          (if (file-directory-p abs) (push abs dirs) (push abs files)))))
    (let ((by-name (lambda (a b) (string-lessp (downcase a) (downcase b)))))
      (append (sort dirs by-name) (sort files by-name)))))

(defun xibe-explorer--row (abs depth)
  "Return the propertized row string for ABS at DEPTH (with newline)."
  (let* ((dirp (file-directory-p abs))
         (name (file-name-nondirectory (directory-file-name abs)))
         (open (and dirp (gethash abs xibe-explorer--expanded)))
         (guide (if (string-empty-p xibe-explorer-guide-char) "  "
                  (concat (propertize xibe-explorer-guide-char
                                      'face 'xibe-explorer-guide)
                          " ")))
         (indent (mapconcat (lambda (_) guide) (number-sequence 1 depth) ""))
         (chevron (propertize (cond ((not dirp) "  ") (open "▾ ") (t "▸ "))
                              'face 'xibe-explorer-chevron))
         (name-col (+ (* 2 depth) 2))
         (label (propertize (concat name (if dirp "/" ""))
                            'face (xibe-explorer--face-for abs dirp))))
    ;; hover feedback only — clicks are handled by our own bindings, so no
    ;; follow-link translation is involved (one less moving part).
    (propertize (concat indent
                        (propertize (concat chevron label)
                                    'mouse-face 'xibe-explorer-hover
                                    'pointer 'hand)
                        "\n")
                'xibe-path abs
                'xibe-dir dirp
                'xibe-depth depth
                'xibe-name-col name-col
                'help-echo (abbreviate-file-name abs))))

(defun xibe-explorer--insert-subtree (dir depth)
  "Insert rows for DIR's children (recursing into expanded ones) at point."
  (dolist (child (xibe-explorer--list dir))
    (insert (xibe-explorer--row child depth))
    (when (and (file-directory-p child)
               (gethash child xibe-explorer--expanded))
      (xibe-explorer--insert-subtree child (1+ depth)))))

(defun xibe-explorer--subtree-end ()
  "End position of the subtree under the dir row at point."
  (let ((depth (or (get-text-property (point) 'xibe-depth) 0)))
    (save-excursion
      (forward-line 1)
      (while (and (not (eobp))
                  (let ((d (get-text-property (point) 'xibe-depth)))
                    (and d (> d depth))))
        (forward-line 1))
      (point))))

(defun xibe-explorer--toggle-dir ()
  "Expand/collapse the directory row at point, incrementally."
  (let* ((abs (get-text-property (line-beginning-position) 'xibe-path))
         (depth (get-text-property (line-beginning-position) 'xibe-depth))
         (inhibit-read-only t))
    (when (and abs (get-text-property (line-beginning-position) 'xibe-dir))
      (save-excursion
        (beginning-of-line)
        (if (gethash abs xibe-explorer--expanded)
            ;; COLLAPSE: drop the subtree lines, flip the chevron.
            (progn
              (remhash abs xibe-explorer--expanded)
              (delete-region (save-excursion (forward-line 1) (point))
                             (xibe-explorer--subtree-end))
              (delete-region (point) (line-end-position))
              (insert (string-remove-suffix "\n"
                       (xibe-explorer--row abs depth))))
          ;; EXPAND: flip the chevron, splice the children in.
          (puthash abs t xibe-explorer--expanded)
          (delete-region (point) (line-end-position))
          (insert (string-remove-suffix "\n"
                   (xibe-explorer--row abs depth)))
          (forward-line 1)
          (xibe-explorer--insert-subtree abs (1+ depth))))
      (xibe-explorer--sync-watches))))

;;;; full refresh (path-preserving) -------------------------------------------

(defun xibe-explorer--goto-path (path)
  "Move point to PATH's row; return non-nil on success."
  (let ((pos (point-min)) found)
    (while (and (not found)
                (setq pos (text-property-not-all pos (point-max)
                                                 'xibe-path nil)))
      (if (equal (get-text-property pos 'xibe-path) path)
          (setq found pos)
        (setq pos (or (next-single-property-change pos 'xibe-path)
                      (point-max)))))
    (when found (goto-char found) (beginning-of-line) t)))

(defun xibe-explorer-refresh ()
  "Repaint the whole tree, keeping point on the same entry."
  (interactive)
  (let ((buf (get-buffer xibe-explorer-buffer-name)))
    (when buf
      (with-current-buffer buf
        (let* ((root (xibe-workspace-ensure))
               (at (get-text-property (line-beginning-position) 'xibe-path))
               (start (window-start (get-buffer-window buf t)))
               (inhibit-read-only t))
          (erase-buffer)
          (insert (propertize
                   (concat "  " (upcase (or (xibe-workspace-name) "")) "\n")
                   'face 'xibe-explorer-root))
          (xibe-explorer--insert-subtree root 0)
          (goto-char (point-min))
          (when at (xibe-explorer--goto-path at))
          (when-let* ((win (get-buffer-window buf t)))
            (when start (set-window-start win (min start (point-max)) t)))
          (xibe-explorer--git-refresh root)
          (xibe-explorer--sync-watches))))))

;;;; auto refresh --------------------------------------------------------------

(defun xibe-explorer--schedule-refresh ()
  (when (and xibe-explorer-auto-refresh
             (not (timerp xibe-explorer--refresh-timer)))
    (setq xibe-explorer--refresh-timer
          (run-with-timer
           0.3 nil
           (lambda (buf)
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (setq xibe-explorer--refresh-timer nil)
                 ;; NEVER rebuild the tree under an active scroll: refresh
                 ;; erases + reinserts the whole buffer and restores a
                 ;; stale window-start — mid-gesture that yanks the view
                 ;; (the "buggy scroll" while git/agent activity churned
                 ;; the tree).  Re-check shortly until the wheel is quiet.
                 (if (xibe-explorer--scroll-quiet-p)
                     (xibe-explorer-refresh)
                   (xibe-explorer--schedule-refresh)))))
           (current-buffer)))))

(defun xibe-explorer--sync-watches ()
  "Watch the root + every expanded dir; drop watches for collapsed ones."
  (when (and xibe-explorer-auto-refresh (fboundp 'file-notify-add-watch))
    (mapc #'file-notify-rm-watch xibe-explorer--watches)
    (setq xibe-explorer--watches nil)
    (let ((buf (current-buffer))
          (dirs (cons (xibe-workspace-ensure)
                      (and xibe-explorer--expanded
                           (hash-table-keys xibe-explorer--expanded)))))
      (dolist (d dirs)
        (when (file-directory-p d)
          (ignore-errors
            (push (file-notify-add-watch
                   d '(change)
                   (lambda (_ev)
                     (when (buffer-live-p buf)
                       (with-current-buffer buf
                         (xibe-explorer--schedule-refresh)))))
                  xibe-explorer--watches)))))))

;;;; actions -------------------------------------------------------------------

(defun xibe-explorer--path-at-point ()
  (get-text-property (line-beginning-position) 'xibe-path))

(defun xibe-explorer--dir-at-point ()
  "Directory context for file ops: dir at point, or parent of file at point."
  (let ((abs (xibe-explorer--path-at-point)))
    (cond ((null abs) (xibe-workspace-ensure))
          ((get-text-property (line-beginning-position) 'xibe-dir) abs)
          (t (file-name-directory abs)))))

(defun xibe-explorer-open ()
  "Open the file at point in the editor area, or toggle the directory."
  (interactive)
  (let ((abs (xibe-explorer--path-at-point)))
    (when abs
      (if (get-text-property (line-beginning-position) 'xibe-dir)
          (xibe-explorer--toggle-dir)
        (let ((win (or (get-window-with-predicate
                        (lambda (w) (not (window-parameter w 'window-side))))
                       (selected-window))))
          (select-window win)
          (find-file abs))))))

(defun xibe-explorer-toggle-node ()
  "TAB: toggle the dir at point (no-op on files)."
  (interactive)
  (when (get-text-property (line-beginning-position) 'xibe-dir)
    (xibe-explorer--toggle-dir)))

(defun xibe-explorer-collapse-all ()
  "Collapse every expanded directory."
  (interactive)
  (clrhash xibe-explorer--expanded)
  (xibe-explorer-refresh))

(defun xibe-explorer-up ()
  "Move to the parent directory's row."
  (interactive)
  (let ((depth (or (get-text-property (line-beginning-position)
                                      'xibe-depth) 0)))
    (when (> depth 0)
      (while (and (zerop (forward-line -1))
                  (let ((d (get-text-property (point) 'xibe-depth)))
                    (or (null d) (>= d depth))))))))

(defun xibe-explorer-new-file (name)
  "Create file NAME under the directory at point and open it."
  (interactive (list (read-string "New file: ")))
  (let ((abs (expand-file-name name (xibe-explorer--dir-at-point))))
    (make-empty-file abs t)
    (xibe-explorer-refresh)
    (xibe-explorer--goto-path abs)
    (xibe-explorer-open)))

(defun xibe-explorer-new-dir (name)
  "Create directory NAME under the directory at point."
  (interactive (list (read-string "New directory: ")))
  (let ((abs (expand-file-name name (xibe-explorer--dir-at-point))))
    (make-directory abs t)
    (xibe-explorer-refresh)
    (xibe-explorer--goto-path abs)))

(defun xibe-explorer-rename ()
  "Rename the entry at point."
  (interactive)
  (when-let* ((abs (xibe-explorer--path-at-point)))
    (let* ((new (read-string "Rename to: " (file-name-nondirectory
                                            (directory-file-name abs))))
           (dest (expand-file-name new (file-name-directory
                                        (directory-file-name abs)))))
      (rename-file abs dest 1)
      (xibe-explorer-refresh)
      (xibe-explorer--goto-path dest))))

(defun xibe-explorer-delete ()
  "Delete the entry at point (confirming; dirs go to trash when possible)."
  (interactive)
  (when-let* ((abs (xibe-explorer--path-at-point)))
    (when (yes-or-no-p (format "Delete %s? "
                               (file-name-nondirectory
                                (directory-file-name abs))))
      (if (file-directory-p abs)
          (delete-directory abs t t)
        (delete-file abs t))
      (xibe-explorer-refresh))))

(defun xibe-explorer-copy-path ()
  "Copy the workspace-relative path of the entry at point."
  (interactive)
  (when-let* ((abs (xibe-explorer--path-at-point)))
    (let ((rel (file-relative-name abs (xibe-workspace-ensure))))
      (kill-new rel)
      (message "Copied: %s" rel))))

;;;; mode ----------------------------------------------------------------------

(defun xibe-explorer--event-path (event)
  "Return (POS . WINDOW) for the row EVENT landed on, or nil."
  (let* ((end (event-end event))
         (win (posn-window end))
         (pos (posn-point end)))
    (when (and (windowp win) (number-or-marker-p pos))
      (cons pos win))))

(defun xibe-explorer-click (event)
  "Zed-like click: files open on single click, directories fold.
Event-driven — reads the CLICKED position from the event itself, never
from wherever point happens to be.  Bound to click, drag (a click with
a few pixels of hand movement arrives as drag-mouse-1 — the classic
\"my clicks randomly do nothing\"), and double-click (which must be
harmless for files and inert for dirs — the first click already
folded; folding again would \"shake\")."
  (interactive "e")
  (when-let* ((hit (xibe-explorer--event-path event)))
    (with-selected-window (cdr hit)
      (goto-char (car hit))
      (beginning-of-line)
      (let ((abs (get-text-property (point) 'xibe-path))
            (dirp (get-text-property (point) 'xibe-dir))
            (double (memq (car-safe event) '(double-mouse-1 double-drag-mouse-1))))
        (cond
         ((null abs) nil)                       ; header/empty area
         (dirp (unless double                   ; dirs: fold on single only
                 (xibe-explorer--toggle-dir)))
         (t (xibe-explorer-open)))))))       ; files: open (idempotent)

(defvar xibe-explorer-mode-map (make-sparse-keymap)
  "Keymap for `xibe-explorer-mode'.")

;; Bindings live OUTSIDE the defvar deliberately: a defvar body never
;; re-evaluates on reload, so a renamed handler leaves live sessions with
;; a keymap full of void functions (single click "does nothing" — exactly
;; what happened).  Mutating the same keymap object updates every existing
;; buffer instantly on reload.
(let ((m xibe-explorer-mode-map))
  (define-key m (kbd "RET")   #'xibe-explorer-open)
  (define-key m (kbd "TAB")   #'xibe-explorer-toggle-node)
  ;; CLICKS, the Zed way, robust by construction:
  ;; • down-mouse-1 → mouse-set-point: selects the dock + places point
  ;;   ourselves, so mouse-drag-region never owns the gesture in here;
  ;; • mouse-1 AND drag-mouse-1 → open: micro-movements during a click
  ;;   deliver drag-mouse-1 — unbound, that was a silent no-op;
  ;; • double-mouse-1 → same handler: harmless re-open for files,
  ;;   inert for dirs (no fold-shake).
  (define-key m [down-mouse-1]   #'mouse-set-point)
  (define-key m [mouse-1]        #'xibe-explorer-click)
  (define-key m [drag-mouse-1]   #'xibe-explorer-click)
  (define-key m [double-mouse-1] #'xibe-explorer-click)
  (define-key m [triple-mouse-1] #'ignore)
  (define-key m [mouse-2]        #'xibe-explorer-click)
  (define-key m (kbd "n")     #'next-line)
  (define-key m (kbd "p")     #'previous-line)
  (define-key m (kbd "j")     #'next-line)
  (define-key m (kbd "k")     #'previous-line)
  (define-key m (kbd "u")     #'xibe-explorer-up)
  (define-key m (kbd "c")     #'xibe-explorer-collapse-all)
  (define-key m (kbd "g")     #'xibe-explorer-refresh)
  (define-key m (kbd "a")     #'xibe-explorer-new-file)
  (define-key m (kbd "A")     #'xibe-explorer-new-dir)
  (define-key m (kbd "r")     #'xibe-explorer-rename)
  (define-key m (kbd "d")     #'xibe-explorer-delete)
  (define-key m (kbd "y")     #'xibe-explorer-copy-path)
  (define-key m (kbd "q")     (lambda () (interactive)
                                (xibe-layout-hide 'explorer))))

(define-derived-mode xibe-explorer-mode special-mode "xibe-Explorer"
  "Major mode for the xibe file-tree Explorer."
  (setq-local buffer-read-only t
              cursor-in-non-selected-windows nil
              ;; NOT nil: with no mode line the tree's text body extends a
              ;; full row lower than the editor's (whose modeline absorbs
              ;; the boundary row) — the last visible row rendered as a
              ;; clipped sliver pressed against the echo area.  A thin
              ;; BLANK strip (styled by --style-modeline) ends the dock at
              ;; the same height as the main buffer.
              mode-line-format ""
              truncate-lines t
              xibe-explorer--expanded (make-hash-table :test 'equal))
  (xibe-explorer--style-modeline)
  ;; A tree is not a numbered document.
  (when (fboundp 'display-line-numbers-mode) (display-line-numbers-mode 0))
  (setq-local display-line-numbers nil)
  ;; Current-line highlight only in the SELECTED window — a sticky hl-line
  ;; in an unselected dock reads as a phantom selection.
  (setq-local hl-line-sticky-flag nil)
  (hl-line-mode 1)
  ;; Global scroll stamp (wheel follows the mouse — must be global) +
  ;; gesture-aware bottom clamp (see --clamp-scroll).
  (add-hook 'pre-command-hook #'xibe-explorer--note-scroll)
  (add-hook 'pre-redisplay-functions #'xibe-explorer--clamp-scroll nil t)
  (add-hook 'kill-buffer-hook
            (lambda ()
              (mapc #'file-notify-rm-watch xibe-explorer--watches)
              (when (timerp xibe-explorer--refresh-timer)
                (cancel-timer xibe-explorer--refresh-timer)))
            nil t))

;;;; scroll state --------------------------------------------------------------

(defvar xibe-explorer--last-scroll 0
  "`float-time' of the last scroll input anywhere (global hook).
Wheel events follow the MOUSE, so they dispatch with an arbitrary
buffer selected — the stamp must be global (the same lesson as the
terminal pane's latch).")

(defun xibe-explorer--note-scroll ()
  (when (or (and (symbolp this-command) this-command
                 (string-match-p "scroll" (symbol-name this-command)))
            (and (consp last-input-event)
                 (memq (event-basic-type last-input-event)
                       '(wheel-up wheel-down wheel-left wheel-right
                         mouse-4 mouse-5))))
    (setq xibe-explorer--last-scroll (float-time))))

(defun xibe-explorer--scroll-quiet-p ()
  (> (- (float-time) xibe-explorer--last-scroll) 0.3))

;;;; overscroll clamp ----------------------------------------------------------

(defvar-local xibe-explorer--settle-timer nil
  "Pending settle check for an overscrolled window.")

(defun xibe-explorer--settle (buf)
  "Clamp BUF's windows now if the gesture ended; else re-check shortly.
The pre-redisplay clamp is gesture-passive, so a fling can END past the
edge — and with nothing triggering a redisplay in a quiet tree, the
overscrolled view would just SIT there.  This timer is the missing
pulse: it fires after the latch window, clamps if quiet, or re-arms if
the user is still scrolling."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq xibe-explorer--settle-timer nil)
      (if (xibe-explorer--scroll-quiet-p)
          (dolist (win (get-buffer-window-list buf nil t))
            (xibe-explorer--clamp-scroll win))
        (xibe-explorer--arm-settle)))))

(defun xibe-explorer--arm-settle ()
  (unless (timerp xibe-explorer--settle-timer)
    (setq xibe-explorer--settle-timer
          (run-with-timer 0.35 nil #'xibe-explorer--settle
                          (current-buffer)))))

(defun xibe-explorer--clamp-scroll (win)
  "Clamp WIN so the tree can never REST past its last row.
GESTURE-AWARE: while a wheel gesture is in flight (recent scroll input
or a live pixel-scroll vscroll) the clamp does NOTHING — correcting
mid-animation cancels the gesture every frame, which felt like a
broken wheel (the same bug the terminal pane had).  Overscroll during
a fling is allowed and settles back within a beat of the gesture
ending — elastic, like a native tree view."
  (when (and (window-live-p win)
             (eq (window-buffer win) (current-buffer)))
    (if (not (xibe-explorer--scroll-quiet-p))
        ;; gesture in flight: don't touch the window — but ARM the settle
        ;; pulse so the overscroll can't persist once the gesture ends.
        ;; NOTE the gate is wheel-quiet ONLY: gating on zero vscroll too
        ;; deadlocked — pixel-scroll flings END with residual vscroll
        ;; parked nonzero, so the clamp thought a gesture was in flight
        ;; forever and the settle loop re-armed eternally (the same
        ;; residual-vscroll trap as the tail re-attach).
        (xibe-explorer--arm-settle)
      (let* ((lh (+ (frame-char-height (window-frame win))
                  ;; line-spacing adds per-row pixels (buffer-local or
                  ;; frame default; a float means fraction of char height)
                  (let ((ls (or line-spacing
                                (frame-parameter (window-frame win) 'line-spacing)
                                0)))
                    (if (floatp ls)
                        (round (* ls (frame-char-height (window-frame win))))
                      ls))))
             (rows (max 1 (/ (window-body-height win t) lh)))
             (max-start
              (save-excursion
                (goto-char (point-max))
                (forward-line (- (1- rows)))
                (line-beginning-position))))
        (when (> (window-start win) max-start)
          (set-window-start win max-start t))
        ;; residual pixel vscroll shifts content visually even after
        ;; window-start is correct — clear it at rest.
        (unless (zerop (window-vscroll win t))
          (set-window-vscroll win 0 t))))))

;;;; entry points (stable API used by xibe-layout) --------------------------

(defun xibe-explorer--style-modeline ()
  "Make this buffer's modeline a thin, blank, background-colored strip."
  (let ((bg (face-attribute 'default :background nil t)))
    (face-remap-add-relative 'mode-line
                             `(:background ,bg :foreground ,bg
                               :box nil :height 0.4 :overline nil
                               :underline nil))
    (face-remap-add-relative 'mode-line-inactive
                             `(:background ,bg :foreground ,bg
                               :box nil :height 0.4 :overline nil
                               :underline nil))))

(defun xibe-explorer-buffer ()
  "Return the Explorer buffer, creating + rendering it if needed."
  (let ((buf (get-buffer-create xibe-explorer-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'xibe-explorer-mode)
        (xibe-explorer-mode))
      (xibe-explorer-refresh))
    buf))

(defun xibe-explorer-show ()
  "Show the Explorer dock."
  (interactive)
  (xibe-layout-show 'explorer (xibe-explorer-buffer) t))

(defun xibe-explorer-toggle ()
  "Toggle the Explorer dock."
  (interactive)
  (xibe-layout-toggle 'explorer #'xibe-explorer-show))

(defun xibe-explorer-reveal (&optional file)
  "Reveal FILE (default: current buffer's file) in the Explorer."
  (interactive)
  (let ((file (or file (buffer-file-name))))
    (when file
      (setq file (expand-file-name file))
      (let ((buf (xibe-explorer-buffer))
            (root (xibe-workspace-ensure)))
        (with-current-buffer buf
          ;; expand every ancestor between root and the file, then refresh
          (let ((d (file-name-directory file)))
            (while (and d (string-prefix-p root d)
                        (> (length d) (length root)))
              (puthash (directory-file-name d) t xibe-explorer--expanded)
              (setq d (file-name-directory (directory-file-name d)))))
          (xibe-explorer-refresh))
        (xibe-explorer-show)
        (with-current-buffer buf
          (xibe-explorer--goto-path file)
          (when-let* ((win (get-buffer-window buf t)))
            (set-window-point win (point))))))))

(provide 'xibe-explorer)
;;; xibe-explorer.el ends here
