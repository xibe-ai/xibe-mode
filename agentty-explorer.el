;;; agentty-explorer.el --- File-tree sidebar  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; A purpose-built, Zed-clean file tree for the Explorer dock.  Renders the
;; workspace with `insert' + text properties (no generic tree library), tracks
;; expanded directories, and paints git-dirty files with a distinct face.
;; RET / mouse-1 opens a file (in the editor area) or toggles a directory.

;;; Code:

(require 'agentty-workspace)
(require 'agentty-layout)
(require 'subr-x)

(defface agentty-explorer-dir
  '((t :inherit font-lock-function-name-face :weight semibold))
  "Directories in the Explorer." :group 'agentty)
(defface agentty-explorer-file '((t :inherit default))
  "Files in the Explorer." :group 'agentty)
(defface agentty-explorer-dirty '((t :inherit warning))
  "Git-modified entries in the Explorer." :group 'agentty)
(defface agentty-explorer-root
  '((t :inherit mode-line-emphasis :weight bold))
  "The workspace header line." :group 'agentty)

(defcustom agentty-explorer-ignore
  '(".git" ".hg" ".svn" "node_modules" ".DS_Store" "__pycache__"
    ".mypy_cache" ".pytest_cache" ".venv" "target" "dist" "build")
  "Names hidden in the Explorer." :type '(repeat string) :group 'agentty)

(defvar agentty-explorer-buffer-name "*agentty-explorer*")
(defvar-local agentty-explorer--expanded nil
  "Hash of absolute dir paths currently expanded.")
(defvar-local agentty-explorer--dirty nil
  "Hash of git-dirty absolute paths.")

;;;; git status ---------------------------------------------------------------

(defun agentty-explorer--collect-dirty (root)
  "Return a hash of git-dirty absolute paths under ROOT (empty if not a repo)."
  (let ((tbl (make-hash-table :test 'equal)))
    (when (file-directory-p (expand-file-name ".git" root))
      (with-temp-buffer
        (let ((default-directory root))
          (when (zerop (call-process "git" nil t nil
                                     "status" "--porcelain" "-uall"))
            (goto-char (point-min))
            (while (not (eobp))
              (let ((line (buffer-substring-no-properties
                           (line-beginning-position) (line-end-position))))
                (when (> (length line) 3)
                  (let ((path (expand-file-name (substring line 3) root)))
                    (puthash (directory-file-name path) t tbl)
                    ;; mark ancestor dirs dirty too, up to root
                    (let ((d (file-name-directory path)))
                      (while (and d (string-prefix-p root d))
                        (puthash (directory-file-name d) t tbl)
                        (setq d (file-name-directory
                                 (directory-file-name d))))))))
              (forward-line 1))))))
    tbl))

;;;; rendering ----------------------------------------------------------------

(defun agentty-explorer--list (dir)
  "Sorted (dirs first) child entries of DIR, ignoring noise."
  (let (dirs files)
    (dolist (name (ignore-errors (directory-files dir nil nil t)))
      (unless (or (member name '("." ".."))
                  (member name agentty-explorer-ignore))
        (let ((abs (expand-file-name name dir)))
          (if (file-directory-p abs) (push abs dirs) (push abs files)))))
    (append (sort dirs #'string<) (sort files #'string<))))

(defun agentty-explorer--insert-entry (abs depth)
  "Insert one tree row for ABS at DEPTH."
  (let* ((dirp (file-directory-p abs))
         (name (file-name-nondirectory (directory-file-name abs)))
         (open (and dirp (gethash abs agentty-explorer--expanded)))
         (dirty (gethash (directory-file-name abs) agentty-explorer--dirty))
         (indent (make-string (* 2 depth) ?\s))
         (chevron (cond ((not dirp) "  ") (open "▾ ") (t "▸ ")))
         (face (cond (dirty 'agentty-explorer-dirty)
                     (dirp 'agentty-explorer-dir)
                     (t 'agentty-explorer-file)))
         (label (concat indent chevron name (if dirp "/" ""))))
    (insert (propertize label
                        'face face
                        'agentty-path abs
                        'agentty-dir dirp
                        'agentty-depth depth
                        'mouse-face 'highlight
                        'help-echo abs)
            "\n")
    (when open
      (dolist (child (agentty-explorer--list abs))
        (agentty-explorer--insert-entry child (1+ depth))))))

(defun agentty-explorer-refresh ()
  "Repaint the Explorer for the active workspace, preserving point."
  (interactive)
  (let ((buf (get-buffer agentty-explorer-buffer-name)))
    (when buf
      (with-current-buffer buf
        (let* ((root (agentty-workspace-ensure))
               (line (line-number-at-pos))
               (inhibit-read-only t))
          (setq agentty-explorer--dirty (agentty-explorer--collect-dirty root))
          (erase-buffer)
          (insert (propertize (concat "  " (upcase (or (agentty-workspace-name) "")))
                              'face 'agentty-explorer-root)
                  "\n")
          (dolist (child (agentty-explorer--list root))
            (agentty-explorer--insert-entry child 0))
          (goto-char (point-min))
          (forward-line (1- (min line (line-number-at-pos (point-max))))))))))

;;;; actions ------------------------------------------------------------------

(defun agentty-explorer--path-at-point ()
  (get-text-property (line-beginning-position) 'agentty-path))

(defun agentty-explorer-open ()
  "Open the file at point in the editor area, or toggle the directory."
  (interactive)
  (let ((abs (agentty-explorer--path-at-point)))
    (when abs
      (if (get-text-property (line-beginning-position) 'agentty-dir)
          (progn
            (if (gethash abs agentty-explorer--expanded)
                (remhash abs agentty-explorer--expanded)
              (puthash abs t agentty-explorer--expanded))
            (agentty-explorer-refresh))
        ;; open the file in a non-side window (the editor area)
        (let ((win (or (get-window-with-predicate
                        (lambda (w) (not (window-parameter w 'window-side))))
                       (selected-window))))
          (select-window win)
          (find-file abs))))))

(defun agentty-explorer-next () (interactive) (forward-line 1))
(defun agentty-explorer-prev () (interactive) (forward-line -1))

(defvar agentty-explorer-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "RET") #'agentty-explorer-open)
    (define-key m [mouse-1]   (lambda (e) (interactive "e")
                                (mouse-set-point e) (agentty-explorer-open)))
    (define-key m (kbd "n")   #'agentty-explorer-next)
    (define-key m (kbd "p")   #'agentty-explorer-prev)
    (define-key m (kbd "g")   #'agentty-explorer-refresh)
    (define-key m (kbd "q")   (lambda () (interactive)
                                (agentty-layout-hide 'explorer)))
    m)
  "Keymap for `agentty-explorer-mode'.")

(define-derived-mode agentty-explorer-mode special-mode "agentty-Explorer"
  "Major mode for the agentty file-tree Explorer."
  (setq-local buffer-read-only t
              cursor-in-non-selected-windows nil
              mode-line-format nil
              agentty-explorer--expanded (make-hash-table :test 'equal))
  (hl-line-mode 1))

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
        ;; expand every ancestor directory between root and the file
        (with-current-buffer buf
          (let ((d (file-name-directory file)))
            (while (and d (string-prefix-p root d))
              (puthash (directory-file-name d) t agentty-explorer--expanded)
              (setq d (file-name-directory (directory-file-name d)))))
          (agentty-explorer-refresh))
        (agentty-explorer-show)
        (with-current-buffer buf
          (goto-char (point-min))
          (when (search-forward (file-name-nondirectory file) nil t)
            (beginning-of-line)))))))

(provide 'agentty-explorer)
;;; agentty-explorer.el ends here
