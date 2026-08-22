;;; agentty-nav.el --- File finder, command palette, buffer nav  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Zed-style navigation built on `completing-read', so it rides whatever
;; completion UI the user already has (vertico / fido / icomplete / plain).
;; Nothing bespoke -- just workspace-scoped candidate sets.

;;; Code:

(require 'agentty-workspace)
(require 'agentty-install)
(require 'project)
(require 'subr-x)
(require 'recentf)
(require 'cl-lib)

(defcustom agentty-find-file-limit 20000
  "Max files scanned for the fuzzy file finder." :type 'integer :group 'agentty)

(defun agentty-nav--files (root)
  "Workspace files under ROOT, project-aware, capped at `agentty-find-file-limit'."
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
    (if (and (integerp agentty-find-file-limit)
             (> (length files) agentty-find-file-limit))
        (seq-take files agentty-find-file-limit)
      files)))

(defun agentty-find-file ()
  "Fuzzy-find a file in the workspace and open it (Zed's C-p).
Recently-visited workspace files rank first — the Zed behavior that
makes the finder feel like it reads your mind."
  (interactive)
  (let* ((root (agentty-workspace-ensure))
         (files (agentty-nav--files root))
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
                   (format "Find file [%s]: " (agentty-workspace-name))
                   ordered nil t)))
      (when (and choice (not (string-empty-p choice)))
        (find-file (expand-file-name choice root))))))

(defun agentty-switch-buffer ()
  "Switch among WORKSPACE file buffers (Zed's buffer switcher).
Only buffers visiting files under the workspace root are offered."
  (interactive)
  (let* ((root (agentty-workspace-ensure))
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

(defun agentty-goto-symbol ()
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

(defvar agentty-palette-commands
  '(("Find file"                    . agentty-find-file)
    ("Search in project"            . agentty-search)
    ("Go to symbol"                 . agentty-goto-symbol)
    ("Switch buffer"                . agentty-switch-buffer)
    ("Reveal in Explorer"           . agentty-explorer-reveal)
    ("Toggle Explorer"              . agentty-explorer-toggle)
    ("Toggle Agent"                 . agentty-toggle)
    ("Agent: restart"               . agentty-restart)
    ("Agent: install/update binary" . agentty-update)
    ("Agent: which agentty"         . agentty-which)
    ("Agent: send region"           . agentty-send-region)
    ("Agent: send definition"       . agentty-send-defun)
    ("Agent: reference this file"   . agentty-send-buffer)
    ("Toggle relative line numbers" . agentty-lines-toggle-relative)
    ("Theme: pick color theme"      . agentty-theme-pick)
    ("Theme: next"                  . agentty-theme-next)
    ("Theme: previous"              . agentty-theme-previous)
    ("Theme: random"                . agentty-theme-random)
    ("Open workspace"               . agentty-workspace-open)
    ("Refresh Explorer"             . agentty-explorer-refresh))
  "Named entries for the agentty command palette.")

(defun agentty-palette ()
  "Zed-style command palette over agentty actions (C-S-p)."
  (interactive)
  (let* ((names (mapcar #'car agentty-palette-commands))
         (pick (completing-read "agentty: " names nil t)))
    (when-let ((cmd (cdr (assoc pick agentty-palette-commands))))
      (call-interactively cmd))))

(provide 'agentty-nav)
;;; agentty-nav.el ends here
