;;; zenith-explorer.el --- File-tree sidebar  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; A purpose-built, Zed-clean file tree for the Explorer dock.  Renders the
;; workspace with `insert' + text properties (no generic tree library), tracks
;; expanded directories, and paints git-dirty files with a distinct face.
;; RET / mouse-1 opens a file (in the editor area) or toggles a directory.

;;; Code:

(require 'zenith-workspace)
(require 'zenith-layout)
(require 'subr-x)

(defface zenith-explorer-dir
  '((t :inherit font-lock-function-name-face :weight semibold))
  "Directories in the Explorer." :group 'zenith)
(defface zenith-explorer-file '((t :inherit default))
  "Files in the Explorer." :group 'zenith)
(defface zenith-explorer-dirty '((t :inherit warning))
  "Git-modified entries in the Explorer." :group 'zenith)
(defface zenith-explorer-root
  '((t :inherit mode-line-emphasis :weight bold))
  "The workspace header line." :group 'zenith)

(defcustom zenith-explorer-ignore
  '(".git" ".hg" ".svn" "node_modules" ".DS_Store" "__pycache__"
    ".mypy_cache" ".pytest_cache" ".venv" "target" "dist" "build")
  "Names hidden in the Explorer." :type '(repeat string) :group 'zenith)

(defvar zenith-explorer-buffer-name "*zenith-explorer*")
(defvar-local zenith-explorer--expanded nil
  "Hash of absolute dir paths currently expanded.")
(defvar-local zenith-explorer--dirty nil
  "Hash of git-dirty absolute paths.")

;;;; git status ---------------------------------------------------------------

(defun zenith-explorer--collect-dirty (root)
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

(defun zenith-explorer--list (dir)
  "Sorted (dirs first) child entries of DIR, ignoring noise."
  (let (dirs files)
    (dolist (name (ignore-errors (directory-files dir nil nil t)))
      (unless (or (member name '("." ".."))
                  (member name zenith-explorer-ignore))
        (let ((abs (expand-file-name name dir)))
          (if (file-directory-p abs) (push abs dirs) (push abs files)))))
    (append (sort dirs #'string<) (sort files #'string<))))

(defun zenith-explorer--insert-entry (abs depth)
  "Insert one tree row for ABS at DEPTH."
  (let* ((dirp (file-directory-p abs))
         (name (file-name-nondirectory (directory-file-name abs)))
         (open (and dirp (gethash abs zenith-explorer--expanded)))
         (dirty (gethash (directory-file-name abs) zenith-explorer--dirty))
         (indent (make-string (* 2 depth) ?\s))
         (chevron (cond ((not dirp) "  ") (open "▾ ") (t "▸ ")))
         (face (cond (dirty 'zenith-explorer-dirty)
                     (dirp 'zenith-explorer-dir)
                     (t 'zenith-explorer-file)))
         (label (concat indent chevron name (if dirp "/" ""))))
    (insert (propertize label
                        'face face
                        'zenith-path abs
                        'zenith-dir dirp
                        'zenith-depth depth
                        'mouse-face 'highlight
                        'help-echo abs)
            "\n")
    (when open
      (dolist (child (zenith-explorer--list abs))
        (zenith-explorer--insert-entry child (1+ depth))))))

(defun zenith-explorer-refresh ()
  "Repaint the Explorer for the active workspace, preserving point."
  (interactive)
  (let ((buf (get-buffer zenith-explorer-buffer-name)))
    (when buf
      (with-current-buffer buf
        (let* ((root (zenith-workspace-ensure))
               (line (line-number-at-pos))
               (inhibit-read-only t))
          (setq zenith-explorer--dirty (zenith-explorer--collect-dirty root))
          (erase-buffer)
          (insert (propertize (concat "  " (upcase (or (zenith-workspace-name) "")))
                              'face 'zenith-explorer-root)
                  "\n")
          (dolist (child (zenith-explorer--list root))
            (zenith-explorer--insert-entry child 0))
          (goto-char (point-min))
          (forward-line (1- (min line (line-number-at-pos (point-max))))))))))

;;;; actions ------------------------------------------------------------------

(defun zenith-explorer--path-at-point ()
  (get-text-property (line-beginning-position) 'zenith-path))

(defun zenith-explorer-open ()
  "Open the file at point in the editor area, or toggle the directory."
  (interactive)
  (let ((abs (zenith-explorer--path-at-point)))
    (when abs
      (if (get-text-property (line-beginning-position) 'zenith-dir)
          (progn
            (if (gethash abs zenith-explorer--expanded)
                (remhash abs zenith-explorer--expanded)
              (puthash abs t zenith-explorer--expanded))
            (zenith-explorer-refresh))
        ;; open the file in a non-side window (the editor area)
        (let ((win (or (get-window-with-predicate
                        (lambda (w) (not (window-parameter w 'window-side))))
                       (selected-window))))
          (select-window win)
          (find-file abs))))))

(defun zenith-explorer-next () (interactive) (forward-line 1))
(defun zenith-explorer-prev () (interactive) (forward-line -1))

(defvar zenith-explorer-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "RET") #'zenith-explorer-open)
    (define-key m [mouse-1]   (lambda (e) (interactive "e")
                                (mouse-set-point e) (zenith-explorer-open)))
    (define-key m (kbd "n")   #'zenith-explorer-next)
    (define-key m (kbd "p")   #'zenith-explorer-prev)
    (define-key m (kbd "g")   #'zenith-explorer-refresh)
    (define-key m (kbd "q")   (lambda () (interactive)
                                (zenith-layout-hide 'explorer)))
    m)
  "Keymap for `zenith-explorer-mode'.")

(define-derived-mode zenith-explorer-mode special-mode "Zenith-Explorer"
  "Major mode for the Zenith file-tree Explorer."
  (setq-local buffer-read-only t
              cursor-in-non-selected-windows nil
              mode-line-format nil
              zenith-explorer--expanded (make-hash-table :test 'equal))
  (hl-line-mode 1))

(defun zenith-explorer-buffer ()
  "Return the Explorer buffer, creating + rendering it if needed."
  (let ((buf (get-buffer-create zenith-explorer-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'zenith-explorer-mode)
        (zenith-explorer-mode))
      (zenith-explorer-refresh))
    buf))

(defun zenith-explorer-show ()
  "Show the Explorer dock."
  (interactive)
  (zenith-layout-show 'explorer (zenith-explorer-buffer) t))

(defun zenith-explorer-toggle ()
  "Toggle the Explorer dock."
  (interactive)
  (zenith-layout-toggle 'explorer #'zenith-explorer-show))

(defun zenith-explorer-reveal (&optional file)
  "Reveal FILE (default: current buffer's file) in the Explorer."
  (interactive)
  (let ((file (or file (buffer-file-name))))
    (when file
      (setq file (expand-file-name file))
      (let ((buf (zenith-explorer-buffer))
            (root (zenith-workspace-ensure)))
        ;; expand every ancestor directory between root and the file
        (with-current-buffer buf
          (let ((d (file-name-directory file)))
            (while (and d (string-prefix-p root d))
              (puthash (directory-file-name d) t zenith-explorer--expanded)
              (setq d (file-name-directory (directory-file-name d)))))
          (zenith-explorer-refresh))
        (zenith-explorer-show)
        (with-current-buffer buf
          (goto-char (point-min))
          (when (search-forward (file-name-nondirectory file) nil t)
            (beginning-of-line)))))))

(provide 'zenith-explorer)
;;; zenith-explorer.el ends here
