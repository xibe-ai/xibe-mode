;;; agentty-explorer.el --- Zed-style file-tree sidebar  -*- lexical-binding: t; -*-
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

(require 'agentty-workspace)
(require 'agentty-layout)
(require 'subr-x)
(require 'filenotify)

;;;; faces ---------------------------------------------------------------------

(defface agentty-explorer-dir
  '((t :inherit font-lock-function-name-face :weight semibold))
  "Directories." :group 'agentty)
(defface agentty-explorer-file '((t :inherit default))
  "Files." :group 'agentty)
(defface agentty-explorer-chevron '((t :inherit shadow))
  "Expand/collapse chevrons." :group 'agentty)
(defface agentty-explorer-guide
  '((t :inherit shadow :foreground unspecified))
  "Indent guides (kept very faint via `agentty-explorer-guide-char')."
  :group 'agentty)
(defface agentty-explorer-modified '((t :inherit warning))
  "Git-modified entries." :group 'agentty)
(defface agentty-explorer-untracked '((t :inherit success))
  "Git-untracked entries." :group 'agentty)
(defface agentty-explorer-ignored '((t :inherit shadow))
  "Dotfiles and other de-emphasized entries." :group 'agentty)
(defface agentty-explorer-hover
  '((((background dark))  :background "#2a2a2a")
    (((background light)) :background "#e8e8e8"))
  "Subtle hover highlight for tree entries (calmer than `highlight')."
  :group 'agentty)

(defface agentty-explorer-root
  '((t :inherit mode-line-emphasis :weight bold))
  "Workspace header." :group 'agentty)

;;;; options -------------------------------------------------------------------

(defcustom agentty-explorer-ignore
  '(".git" ".hg" ".svn" "node_modules" ".DS_Store" "__pycache__"
    ".mypy_cache" ".pytest_cache" ".venv" "target" "dist")
  "Names hidden from the tree." :type '(repeat string) :group 'agentty)

(defcustom agentty-explorer-guide-char "│"
  "Character used for indent guides (\"\" disables them)."
  :type 'string :group 'agentty)

(defcustom agentty-explorer-auto-refresh t
  "Refresh automatically when files change under expanded directories."
  :type 'boolean :group 'agentty)

(defvar agentty-explorer-buffer-name "*agentty-explorer*")

;;;; state ---------------------------------------------------------------------

(defvar-local agentty-explorer--expanded nil "Hash: expanded dir paths.")
(defvar-local agentty-explorer--git nil
  "Hash: path → git state symbol (`modified' or `untracked').")
(defvar-local agentty-explorer--git-proc nil "In-flight git process.")
(defvar-local agentty-explorer--watches nil "List of filenotify descriptors.")
(defvar-local agentty-explorer--refresh-timer nil "Debounce timer.")

;;;; git status (async) --------------------------------------------------------

(defun agentty-explorer--parse-git-z (text root)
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

(defun agentty-explorer--git-refresh (root)
  "Start an async git-status collection for ROOT; repaint colors on arrival."
  (when (process-live-p agentty-explorer--git-proc)
    (kill-process agentty-explorer--git-proc))
  (setq agentty-explorer--git-proc nil)
  (when (file-directory-p (expand-file-name ".git" root))
    (let ((buf (current-buffer))
          (out (generate-new-buffer " *agentty-git*"))
          (default-directory root))     ; captured by make-process as the cwd
      (setq agentty-explorer--git-proc
            (make-process
             :name "agentty-explorer-git" :buffer out :noquery t
             :command (list "git" "-C" root "status" "--porcelain" "-z" "-uall")
             :sentinel
             (lambda (proc _ev)
               (when (memq (process-status proc) '(exit signal))
                 (unwind-protect
                     (when (and (eq (process-status proc) 'exit)
                                (zerop (process-exit-status proc))
                                (buffer-live-p buf))
                       (let ((tbl (agentty-explorer--parse-git-z
                                   (with-current-buffer (process-buffer proc)
                                     (buffer-substring-no-properties
                                      (point-min) (point-max)))
                                   root)))
                         (with-current-buffer buf
                           (setq agentty-explorer--git tbl)
                           (agentty-explorer--repaint-faces))))
                   ;; cleanup on EVERY terminal state (exit, kill, error):
                   (when (buffer-live-p (process-buffer proc))
                     (kill-buffer (process-buffer proc)))
                   (when (eq proc agentty-explorer--git-proc)
                     (setq agentty-explorer--git-proc nil)))))))
      out)))

(defun agentty-explorer--face-for (abs dirp)
  "Face for entry ABS (directory when DIRP)."
  (pcase (and agentty-explorer--git
              (gethash (directory-file-name abs) agentty-explorer--git))
    ('modified 'agentty-explorer-modified)
    ('untracked 'agentty-explorer-untracked)
    (_ (cond ((string-prefix-p "." (file-name-nondirectory
                                    (directory-file-name abs)))
              'agentty-explorer-ignored)
             (dirp 'agentty-explorer-dir)
             (t 'agentty-explorer-file)))))

(defun agentty-explorer--repaint-faces ()
  "Re-face every visible row from the current git table (no re-layout)."
  (let ((inhibit-read-only t))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (when-let* ((abs (get-text-property (point) 'agentty-path)))
          (let* ((dirp (get-text-property (point) 'agentty-dir))
                 (face (agentty-explorer--face-for abs dirp))
                 (beg (+ (line-beginning-position)
                         (or (get-text-property (point) 'agentty-name-col) 0))))
            (put-text-property beg (line-end-position) 'face face)))
        (forward-line 1)))))

;;;; tree rendering (incremental) ---------------------------------------------

(defun agentty-explorer--list (dir)
  "Child entries of DIR: dirs first, each case-insensitively sorted."
  (let (dirs files)
    (dolist (name (ignore-errors (directory-files dir nil nil t)))
      (unless (or (member name '("." ".."))
                  (member name agentty-explorer-ignore))
        (let ((abs (expand-file-name name dir)))
          (if (file-directory-p abs) (push abs dirs) (push abs files)))))
    (let ((by-name (lambda (a b) (string-lessp (downcase a) (downcase b)))))
      (append (sort dirs by-name) (sort files by-name)))))

(defun agentty-explorer--row (abs depth)
  "Return the propertized row string for ABS at DEPTH (with newline)."
  (let* ((dirp (file-directory-p abs))
         (name (file-name-nondirectory (directory-file-name abs)))
         (open (and dirp (gethash abs agentty-explorer--expanded)))
         (guide (if (string-empty-p agentty-explorer-guide-char) "  "
                  (concat (propertize agentty-explorer-guide-char
                                      'face 'agentty-explorer-guide)
                          " ")))
         (indent (mapconcat (lambda (_) guide) (number-sequence 1 depth) ""))
         (chevron (propertize (cond ((not dirp) "  ") (open "▾ ") (t "▸ "))
                              'face 'agentty-explorer-chevron))
         (name-col (+ (* 2 depth) 2))
         (label (propertize (concat name (if dirp "/" ""))
                            'face (agentty-explorer--face-for abs dirp))))
    ;; hover feedback only — clicks are handled by our own bindings, so no
    ;; follow-link translation is involved (one less moving part).
    (propertize (concat indent
                        (propertize (concat chevron label)
                                    'mouse-face 'agentty-explorer-hover
                                    'pointer 'hand)
                        "\n")
                'agentty-path abs
                'agentty-dir dirp
                'agentty-depth depth
                'agentty-name-col name-col
                'help-echo (abbreviate-file-name abs))))

(defun agentty-explorer--insert-subtree (dir depth)
  "Insert rows for DIR's children (recursing into expanded ones) at point."
  (dolist (child (agentty-explorer--list dir))
    (insert (agentty-explorer--row child depth))
    (when (and (file-directory-p child)
               (gethash child agentty-explorer--expanded))
      (agentty-explorer--insert-subtree child (1+ depth)))))

(defun agentty-explorer--subtree-end ()
  "End position of the subtree under the dir row at point."
  (let ((depth (or (get-text-property (point) 'agentty-depth) 0)))
    (save-excursion
      (forward-line 1)
      (while (and (not (eobp))
                  (let ((d (get-text-property (point) 'agentty-depth)))
                    (and d (> d depth))))
        (forward-line 1))
      (point))))

(defun agentty-explorer--toggle-dir ()
  "Expand/collapse the directory row at point, incrementally."
  (let* ((abs (get-text-property (line-beginning-position) 'agentty-path))
         (depth (get-text-property (line-beginning-position) 'agentty-depth))
         (inhibit-read-only t))
    (when (and abs (get-text-property (line-beginning-position) 'agentty-dir))
      (save-excursion
        (beginning-of-line)
        (if (gethash abs agentty-explorer--expanded)
            ;; COLLAPSE: drop the subtree lines, flip the chevron.
            (progn
              (remhash abs agentty-explorer--expanded)
              (delete-region (save-excursion (forward-line 1) (point))
                             (agentty-explorer--subtree-end))
              (delete-region (point) (line-end-position))
              (insert (string-remove-suffix "\n"
                       (agentty-explorer--row abs depth))))
          ;; EXPAND: flip the chevron, splice the children in.
          (puthash abs t agentty-explorer--expanded)
          (delete-region (point) (line-end-position))
          (insert (string-remove-suffix "\n"
                   (agentty-explorer--row abs depth)))
          (forward-line 1)
          (agentty-explorer--insert-subtree abs (1+ depth))))
      (agentty-explorer--sync-watches))))

;;;; full refresh (path-preserving) -------------------------------------------

(defun agentty-explorer--goto-path (path)
  "Move point to PATH's row; return non-nil on success."
  (let ((pos (point-min)) found)
    (while (and (not found)
                (setq pos (text-property-not-all pos (point-max)
                                                 'agentty-path nil)))
      (if (equal (get-text-property pos 'agentty-path) path)
          (setq found pos)
        (setq pos (or (next-single-property-change pos 'agentty-path)
                      (point-max)))))
    (when found (goto-char found) (beginning-of-line) t)))

(defun agentty-explorer-refresh ()
  "Repaint the whole tree, keeping point on the same entry."
  (interactive)
  (let ((buf (get-buffer agentty-explorer-buffer-name)))
    (when buf
      (with-current-buffer buf
        (let* ((root (agentty-workspace-ensure))
               (at (get-text-property (line-beginning-position) 'agentty-path))
               (start (window-start (get-buffer-window buf t)))
               (inhibit-read-only t))
          (erase-buffer)
          (insert (propertize
                   (concat "  " (upcase (or (agentty-workspace-name) "")) "\n")
                   'face 'agentty-explorer-root))
          (agentty-explorer--insert-subtree root 0)
          (goto-char (point-min))
          (when at (agentty-explorer--goto-path at))
          (when-let* ((win (get-buffer-window buf t)))
            (when start (set-window-start win (min start (point-max)) t)))
          (agentty-explorer--git-refresh root)
          (agentty-explorer--sync-watches))))))

;;;; auto refresh --------------------------------------------------------------

(defun agentty-explorer--schedule-refresh ()
  (when (and agentty-explorer-auto-refresh
             (not (timerp agentty-explorer--refresh-timer)))
    (setq agentty-explorer--refresh-timer
          (run-with-timer
           0.3 nil
           (lambda (buf)
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (setq agentty-explorer--refresh-timer nil)
                 ;; NEVER rebuild the tree under an active scroll: refresh
                 ;; erases + reinserts the whole buffer and restores a
                 ;; stale window-start — mid-gesture that yanks the view
                 ;; (the "buggy scroll" while git/agent activity churned
                 ;; the tree).  Re-check shortly until the wheel is quiet.
                 (if (agentty-explorer--scroll-quiet-p)
                     (agentty-explorer-refresh)
                   (agentty-explorer--schedule-refresh)))))
           (current-buffer)))))

(defun agentty-explorer--sync-watches ()
  "Watch the root + every expanded dir; drop watches for collapsed ones."
  (when (and agentty-explorer-auto-refresh (fboundp 'file-notify-add-watch))
    (mapc #'file-notify-rm-watch agentty-explorer--watches)
    (setq agentty-explorer--watches nil)
    (let ((buf (current-buffer))
          (dirs (cons (agentty-workspace-ensure)
                      (and agentty-explorer--expanded
                           (hash-table-keys agentty-explorer--expanded)))))
      (dolist (d dirs)
        (when (file-directory-p d)
          (ignore-errors
            (push (file-notify-add-watch
                   d '(change)
                   (lambda (_ev)
                     (when (buffer-live-p buf)
                       (with-current-buffer buf
                         (agentty-explorer--schedule-refresh)))))
                  agentty-explorer--watches)))))))

;;;; actions -------------------------------------------------------------------

(defun agentty-explorer--path-at-point ()
  (get-text-property (line-beginning-position) 'agentty-path))

(defun agentty-explorer--dir-at-point ()
  "Directory context for file ops: dir at point, or parent of file at point."
  (let ((abs (agentty-explorer--path-at-point)))
    (cond ((null abs) (agentty-workspace-ensure))
          ((get-text-property (line-beginning-position) 'agentty-dir) abs)
          (t (file-name-directory abs)))))

(defun agentty-explorer-open ()
  "Open the file at point in the editor area, or toggle the directory."
  (interactive)
  (let ((abs (agentty-explorer--path-at-point)))
    (when abs
      (if (get-text-property (line-beginning-position) 'agentty-dir)
          (agentty-explorer--toggle-dir)
        (let ((win (or (get-window-with-predicate
                        (lambda (w) (not (window-parameter w 'window-side))))
                       (selected-window))))
          (select-window win)
          (find-file abs))))))

(defun agentty-explorer-toggle-node ()
  "TAB: toggle the dir at point (no-op on files)."
  (interactive)
  (when (get-text-property (line-beginning-position) 'agentty-dir)
    (agentty-explorer--toggle-dir)))

(defun agentty-explorer-collapse-all ()
  "Collapse every expanded directory."
  (interactive)
  (clrhash agentty-explorer--expanded)
  (agentty-explorer-refresh))

(defun agentty-explorer-up ()
  "Move to the parent directory's row."
  (interactive)
  (let ((depth (or (get-text-property (line-beginning-position)
                                      'agentty-depth) 0)))
    (when (> depth 0)
      (while (and (zerop (forward-line -1))
                  (let ((d (get-text-property (point) 'agentty-depth)))
                    (or (null d) (>= d depth))))))))

(defun agentty-explorer-new-file (name)
  "Create file NAME under the directory at point and open it."
  (interactive (list (read-string "New file: ")))
  (let ((abs (expand-file-name name (agentty-explorer--dir-at-point))))
    (make-empty-file abs t)
    (agentty-explorer-refresh)
    (agentty-explorer--goto-path abs)
    (agentty-explorer-open)))

(defun agentty-explorer-new-dir (name)
  "Create directory NAME under the directory at point."
  (interactive (list (read-string "New directory: ")))
  (let ((abs (expand-file-name name (agentty-explorer--dir-at-point))))
    (make-directory abs t)
    (agentty-explorer-refresh)
    (agentty-explorer--goto-path abs)))

(defun agentty-explorer-rename ()
  "Rename the entry at point."
  (interactive)
  (when-let* ((abs (agentty-explorer--path-at-point)))
    (let* ((new (read-string "Rename to: " (file-name-nondirectory
                                            (directory-file-name abs))))
           (dest (expand-file-name new (file-name-directory
                                        (directory-file-name abs)))))
      (rename-file abs dest 1)
      (agentty-explorer-refresh)
      (agentty-explorer--goto-path dest))))

(defun agentty-explorer-delete ()
  "Delete the entry at point (confirming; dirs go to trash when possible)."
  (interactive)
  (when-let* ((abs (agentty-explorer--path-at-point)))
    (when (yes-or-no-p (format "Delete %s? "
                               (file-name-nondirectory
                                (directory-file-name abs))))
      (if (file-directory-p abs)
          (delete-directory abs t t)
        (delete-file abs t))
      (agentty-explorer-refresh))))

(defun agentty-explorer-copy-path ()
  "Copy the workspace-relative path of the entry at point."
  (interactive)
  (when-let* ((abs (agentty-explorer--path-at-point)))
    (let ((rel (file-relative-name abs (agentty-workspace-ensure))))
      (kill-new rel)
      (message "Copied: %s" rel))))

;;;; mode ----------------------------------------------------------------------

(defun agentty-explorer--event-path (event)
  "Return (POS . WINDOW) for the row EVENT landed on, or nil."
  (let* ((end (event-end event))
         (win (posn-window end))
         (pos (posn-point end)))
    (when (and (windowp win) (number-or-marker-p pos))
      (cons pos win))))

(defun agentty-explorer-click (event)
  "Zed-like click: files open on single click, directories fold.
Event-driven — reads the CLICKED position from the event itself, never
from wherever point happens to be.  Bound to click, drag (a click with
a few pixels of hand movement arrives as drag-mouse-1 — the classic
\"my clicks randomly do nothing\"), and double-click (which must be
harmless for files and inert for dirs — the first click already
folded; folding again would \"shake\")."
  (interactive "e")
  (when-let* ((hit (agentty-explorer--event-path event)))
    (with-selected-window (cdr hit)
      (goto-char (car hit))
      (beginning-of-line)
      (let ((abs (get-text-property (point) 'agentty-path))
            (dirp (get-text-property (point) 'agentty-dir))
            (double (memq (car-safe event) '(double-mouse-1 double-drag-mouse-1))))
        (cond
         ((null abs) nil)                       ; header/empty area
         (dirp (unless double                   ; dirs: fold on single only
                 (agentty-explorer--toggle-dir)))
         (t (agentty-explorer-open)))))))       ; files: open (idempotent)

(defvar agentty-explorer-mode-map (make-sparse-keymap)
  "Keymap for `agentty-explorer-mode'.")

;; Bindings live OUTSIDE the defvar deliberately: a defvar body never
;; re-evaluates on reload, so a renamed handler leaves live sessions with
;; a keymap full of void functions (single click "does nothing" — exactly
;; what happened).  Mutating the same keymap object updates every existing
;; buffer instantly on reload.
(let ((m agentty-explorer-mode-map))
  (define-key m (kbd "RET")   #'agentty-explorer-open)
  (define-key m (kbd "TAB")   #'agentty-explorer-toggle-node)
  ;; CLICKS, the Zed way, robust by construction:
  ;; • down-mouse-1 → mouse-set-point: selects the dock + places point
  ;;   ourselves, so mouse-drag-region never owns the gesture in here;
  ;; • mouse-1 AND drag-mouse-1 → open: micro-movements during a click
  ;;   deliver drag-mouse-1 — unbound, that was a silent no-op;
  ;; • double-mouse-1 → same handler: harmless re-open for files,
  ;;   inert for dirs (no fold-shake).
  (define-key m [down-mouse-1]   #'mouse-set-point)
  (define-key m [mouse-1]        #'agentty-explorer-click)
  (define-key m [drag-mouse-1]   #'agentty-explorer-click)
  (define-key m [double-mouse-1] #'agentty-explorer-click)
  (define-key m [triple-mouse-1] #'ignore)
  (define-key m [mouse-2]        #'agentty-explorer-click)
  (define-key m (kbd "n")     #'next-line)
  (define-key m (kbd "p")     #'previous-line)
  (define-key m (kbd "j")     #'next-line)
  (define-key m (kbd "k")     #'previous-line)
  (define-key m (kbd "u")     #'agentty-explorer-up)
  (define-key m (kbd "c")     #'agentty-explorer-collapse-all)
  (define-key m (kbd "g")     #'agentty-explorer-refresh)
  (define-key m (kbd "a")     #'agentty-explorer-new-file)
  (define-key m (kbd "A")     #'agentty-explorer-new-dir)
  (define-key m (kbd "r")     #'agentty-explorer-rename)
  (define-key m (kbd "d")     #'agentty-explorer-delete)
  (define-key m (kbd "y")     #'agentty-explorer-copy-path)
  (define-key m (kbd "q")     (lambda () (interactive)
                                (agentty-layout-hide 'explorer))))

(define-derived-mode agentty-explorer-mode special-mode "agentty-Explorer"
  "Major mode for the agentty file-tree Explorer."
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
              agentty-explorer--expanded (make-hash-table :test 'equal))
  (agentty-explorer--style-modeline)
  ;; A tree is not a numbered document.
  (when (fboundp 'display-line-numbers-mode) (display-line-numbers-mode 0))
  (setq-local display-line-numbers nil)
  ;; Current-line highlight only in the SELECTED window — a sticky hl-line
  ;; in an unselected dock reads as a phantom selection.
  (setq-local hl-line-sticky-flag nil)
  (hl-line-mode 1)
  ;; Global scroll stamp (wheel follows the mouse — must be global) +
  ;; gesture-aware bottom clamp (see --clamp-scroll).
  (add-hook 'pre-command-hook #'agentty-explorer--note-scroll)
  (add-hook 'pre-redisplay-functions #'agentty-explorer--clamp-scroll nil t)
  (add-hook 'kill-buffer-hook
            (lambda ()
              (mapc #'file-notify-rm-watch agentty-explorer--watches)
              (when (timerp agentty-explorer--refresh-timer)
                (cancel-timer agentty-explorer--refresh-timer)))
            nil t))

;;;; scroll state --------------------------------------------------------------

(defvar agentty-explorer--last-scroll 0
  "`float-time' of the last scroll input anywhere (global hook).
Wheel events follow the MOUSE, so they dispatch with an arbitrary
buffer selected — the stamp must be global (the same lesson as the
terminal pane's latch).")

(defun agentty-explorer--note-scroll ()
  (when (or (and (symbolp this-command) this-command
                 (string-match-p "scroll" (symbol-name this-command)))
            (and (consp last-input-event)
                 (memq (event-basic-type last-input-event)
                       '(wheel-up wheel-down wheel-left wheel-right
                         mouse-4 mouse-5))))
    (setq agentty-explorer--last-scroll (float-time))))

(defun agentty-explorer--scroll-quiet-p ()
  (> (- (float-time) agentty-explorer--last-scroll) 0.3))

;;;; overscroll clamp ----------------------------------------------------------

(defvar-local agentty-explorer--settle-timer nil
  "Pending settle check for an overscrolled window.")

(defun agentty-explorer--settle (buf)
  "Clamp BUF's windows now if the gesture ended; else re-check shortly.
The pre-redisplay clamp is gesture-passive, so a fling can END past the
edge — and with nothing triggering a redisplay in a quiet tree, the
overscrolled view would just SIT there.  This timer is the missing
pulse: it fires after the latch window, clamps if quiet, or re-arms if
the user is still scrolling."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq agentty-explorer--settle-timer nil)
      (if (agentty-explorer--scroll-quiet-p)
          (dolist (win (get-buffer-window-list buf nil t))
            (agentty-explorer--clamp-scroll win))
        (agentty-explorer--arm-settle)))))

(defun agentty-explorer--arm-settle ()
  (unless (timerp agentty-explorer--settle-timer)
    (setq agentty-explorer--settle-timer
          (run-with-timer 0.35 nil #'agentty-explorer--settle
                          (current-buffer)))))

(defun agentty-explorer--clamp-scroll (win)
  "Clamp WIN so the tree can never REST past its last row.
GESTURE-AWARE: while a wheel gesture is in flight (recent scroll input
or a live pixel-scroll vscroll) the clamp does NOTHING — correcting
mid-animation cancels the gesture every frame, which felt like a
broken wheel (the same bug the terminal pane had).  Overscroll during
a fling is allowed and settles back within a beat of the gesture
ending — elastic, like a native tree view."
  (when (and (window-live-p win)
             (eq (window-buffer win) (current-buffer)))
    (if (not (agentty-explorer--scroll-quiet-p))
        ;; gesture in flight: don't touch the window — but ARM the settle
        ;; pulse so the overscroll can't persist once the gesture ends.
        ;; NOTE the gate is wheel-quiet ONLY: gating on zero vscroll too
        ;; deadlocked — pixel-scroll flings END with residual vscroll
        ;; parked nonzero, so the clamp thought a gesture was in flight
        ;; forever and the settle loop re-armed eternally (the same
        ;; residual-vscroll trap as the tail re-attach).
        (agentty-explorer--arm-settle)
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

;;;; entry points (stable API used by agentty-layout) --------------------------

(defun agentty-explorer--style-modeline ()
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

(defun agentty-explorer-buffer ()
  "Return the Explorer buffer, creating + rendering it if needed."
  (let ((buf (get-buffer-create agentty-explorer-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'agentty-explorer-mode)
        (agentty-explorer-mode))
      (agentty-explorer-refresh))
    buf))

(defun agentty-explorer-show ()
  "Show the Explorer dock."
  (interactive)
  (agentty-layout-show 'explorer (agentty-explorer-buffer) t))

(defun agentty-explorer-toggle ()
  "Toggle the Explorer dock."
  (interactive)
  (agentty-layout-toggle 'explorer #'agentty-explorer-show))

(defun agentty-explorer-reveal (&optional file)
  "Reveal FILE (default: current buffer's file) in the Explorer."
  (interactive)
  (let ((file (or file (buffer-file-name))))
    (when file
      (setq file (expand-file-name file))
      (let ((buf (agentty-explorer-buffer))
            (root (agentty-workspace-ensure)))
        (with-current-buffer buf
          ;; expand every ancestor between root and the file, then refresh
          (let ((d (file-name-directory file)))
            (while (and d (string-prefix-p root d)
                        (> (length d) (length root)))
              (puthash (directory-file-name d) t agentty-explorer--expanded)
              (setq d (file-name-directory (directory-file-name d)))))
          (agentty-explorer-refresh))
        (agentty-explorer-show)
        (with-current-buffer buf
          (agentty-explorer--goto-path file)
          (when-let* ((win (get-buffer-window buf t)))
            (set-window-point win (point))))))))

(provide 'agentty-explorer)
;;; agentty-explorer.el ends here
