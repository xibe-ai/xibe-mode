;;; xibe-nav.el --- File finder, command palette, buffer nav  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Zed-style navigation built on `completing-read', so it rides whatever
;; completion UI the user already has (vertico / fido / icomplete / plain).
;; Nothing bespoke -- just workspace-scoped candidate sets.

;;; Code:

(require 'xibe-workspace)
(require 'xibe-install)
(require 'project)
(require 'subr-x)
(require 'recentf)
(require 'cl-lib)

(defcustom xibe-find-file-limit 20000
  "Max files scanned for the fuzzy file finder." :type 'integer :group 'xibe)

(defun xibe-nav--files (root)
  "Workspace files under ROOT, project-aware, capped at `xibe-find-file-limit'."
  (let* ((pr (project-current nil root))
         (files
          (if pr
              (project-files pr)
            ;; fallback: a bounded recursive walk honouring the Explorer ignores
            (let ((default-directory root))
              (split-string
               (with-output-to-string
                 (ignore-errors
                   (call-process "git" nil standard-output nil
                                 "-C" root "ls-files" "--cached" "--others"
                                 "--exclude-standard")))
               "\n" t)))))
    ;; honour the cap the finder promises, whichever source produced the list
    (if (and (integerp xibe-find-file-limit)
             (> (length files) xibe-find-file-limit))
        (seq-take files xibe-find-file-limit)
      files)))

(defun xibe-find-file ()
  "Fuzzy-find a file in the workspace and open it (Zed's C-p).
Recently-visited workspace files rank first — the Zed behavior that
makes the finder feel like it reads your mind."
  (interactive)
  (let* ((root (xibe-workspace-ensure))
         (files (xibe-nav--files root))
         ;; recency boost: files you've visited, most recent first
         (recent (cl-remove-if-not
                  (lambda (f) (string-prefix-p root (expand-file-name f)))
                  (mapcar #'abbreviate-file-name recentf-list)))
         (recent-rel (delq nil (mapcar (lambda (f)
                                         (let ((abs (expand-file-name f)))
                                           (when (string-prefix-p root abs)
                                             (file-relative-name abs root))))
                                       recent)))
         (ordered (append recent-rel
                          (cl-remove-if (lambda (f) (member f recent-rel))
                                        files))))
    (unless ordered (user-error "No files found in %s" root))
    (let ((choice (completing-read
                   (format "Find file [%s]: " (xibe-workspace-name))
                   ordered nil t)))
      (when (and choice (not (string-empty-p choice)))
        (find-file (expand-file-name choice root))))))

(defun xibe-switch-buffer ()
  "Switch among WORKSPACE file buffers (Zed's buffer switcher).
Only buffers visiting files under the workspace root are offered."
  (interactive)
  (let* ((root (xibe-workspace-ensure))
         (bufs (cl-remove-if-not
                (lambda (b)
                  (when-let ((f (buffer-file-name b)))
                    (string-prefix-p root (expand-file-name f))))
                (buffer-list)))
         (names (mapcar #'buffer-name bufs)))
    (if (null names)
        (call-interactively #'switch-to-buffer)
      (switch-to-buffer
       (completing-read "Buffer: " names nil t)))))

(require 'imenu)

(defun xibe-goto-symbol ()
  "Jump to a symbol in the current buffer (Zed's C-S-o).
Uses imenu — works in every prog mode with zero configuration."
  (interactive)
  (let* ((imenu-auto-rescan t)
         (index (ignore-errors (imenu--make-index-alist))))
    (ignore imenu-auto-rescan)
    (unless index (user-error "No symbols in this buffer"))
    (let* ((flat nil))
      (cl-labels ((walk (items prefix)
                    (dolist (it items)
                      (cond
                       ((imenu--subalist-p it)
                        (walk (cdr it) (concat prefix (car it) " › ")))
                       ((and (consp it) (car it)
                             (not (equal (car it) "*Rescan*")))
                        (push (cons (concat prefix (car it)) (cdr it)) flat))))))
        (walk index ""))
      (setq flat (nreverse flat))
      (unless flat (user-error "No symbols in this buffer"))
      (let* ((pick (completing-read "Symbol: " (mapcar #'car flat) nil t))
             (pos (cdr (assoc pick flat))))
        (when (overlayp pos) (setq pos (overlay-start pos)))
        (when (markerp pos) (setq pos (marker-position pos)))
        (when pos (goto-char pos) (recenter))))))

;;;; command palette -----------------------------------------------------------

(defvar xibe-palette-commands
  '(("Find file"                    . xibe-find-file)
    ("Search in project"            . xibe-search)
    ("Go to symbol"                 . xibe-goto-symbol)
    ("Switch buffer"                . xibe-switch-buffer)
    ("Reveal in Explorer"           . xibe-explorer-reveal)
    ("Toggle Explorer"              . xibe-explorer-toggle)
    ("Toggle Agent"                 . xibe-toggle)
    ("Agent: restart"               . xibe-restart)
    ("Agent: install/update binary" . xibe-update)
    ("Agent: which xibe"         . xibe-which)
    ("Agent: send region"           . xibe-send-region)
    ("Agent: send definition"       . xibe-send-defun)
    ("Agent: reference this file"   . xibe-send-buffer)
    ("Toggle relative line numbers" . xibe-lines-toggle-relative)
    ("Theme: pick color theme"      . xibe-theme-pick)
    ("Theme: next"                  . xibe-theme-next)
    ("Theme: previous"              . xibe-theme-previous)
    ("Theme: random"                . xibe-theme-random)
    ("Open workspace"               . xibe-workspace-open)
    ("Refresh Explorer"             . xibe-explorer-refresh))
  "Named entries for the xibe command palette.")

(defun xibe-palette ()
  "Zed-style command palette over xibe actions (C-S-p)."
  (interactive)
  (let* ((names (mapcar #'car xibe-palette-commands))
         (pick (completing-read "xibe: " names nil t)))
    (when-let ((cmd (cdr (assoc pick xibe-palette-commands))))
      (call-interactively cmd))))

(provide 'xibe-nav)
;;; xibe-nav.el ends here
