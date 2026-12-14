;;; xibe-search.el --- Zed-style project-wide search  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Cmd-Shift-F, the Zed way: ripgrep the workspace asynchronously into a
;; clean, navigable results buffer — matches grouped under file headers,
;; hit counts, n/p motion, RET / mouse to jump, live highlight of the
;; matched text.  No dependencies beyond rg on PATH.

;;; Code:

(require 'xibe-workspace)
(require 'subr-x)

(defgroup xibe-search nil "Project search." :group 'xibe)

(defface xibe-search-file
  '((t :inherit font-lock-function-name-face :weight bold))
  "File headers in search results." :group 'xibe-search)
(defface xibe-search-line-number '((t :inherit shadow))
  "Line numbers in search results." :group 'xibe-search)
(defface xibe-search-match '((t :inherit match))
  "The matched text." :group 'xibe-search)
(defface xibe-search-count '((t :inherit shadow))
  "Hit counts." :group 'xibe-search)

(defcustom xibe-search-rg-args
  '("--smart-case" "--hidden" "--glob" "!.git/")
  "Extra arguments passed to ripgrep."
  :type '(repeat string) :group 'xibe-search)

(defvar xibe-search-buffer-name "*xibe-search*")
(defvar-local xibe-search--proc nil)
(defvar-local xibe-search--query nil)
(defvar-local xibe-search--hits 0)
(defvar-local xibe-search--files 0)
(defvar-local xibe-search--last-file nil)
(defvar-local xibe-search--carry "")

;;;; result insertion -----------------------------------------------------------

(defun xibe-search--insert-line (file line col text query)
  "Append one hit to the results buffer."
  (let ((inhibit-read-only t))
    (save-excursion
      (goto-char (point-max))
      ;; new file section?
      (unless (equal file xibe-search--last-file)
        (setq xibe-search--last-file file
              xibe-search--files (1+ xibe-search--files))
        (unless (bobp) (insert "\n"))
        (insert (propertize (abbreviate-file-name file)
                            'face 'xibe-search-file
                            'xibe-file file)
                "\n"))
      (setq xibe-search--hits (1+ xibe-search--hits))
      (let* ((lnum (propertize (format "%5d: " line)
                               'face 'xibe-search-line-number))
             (body (string-trim-right text))
             ;; highlight query occurrences.  rg searches by REGEX, so try a
             ;; regexp match first; fall back to a literal scan if the query
             ;; isn't a valid Emacs regexp (the dialects differ slightly).
             (case-fold-search t))
        (with-temp-buffer
          (insert body)
          (goto-char (point-min))
          (let ((scan (lambda (fn)
                        (goto-char (point-min))
                        (while (and (funcall fn query nil t)
                                    (> (match-end 0) (match-beginning 0)))
                          (put-text-property (match-beginning 0) (match-end 0)
                                             'face 'xibe-search-match)))))
            (condition-case nil
                (funcall scan #'re-search-forward)
              (invalid-regexp
               (remove-text-properties (point-min) (point-max) '(face nil))
               (funcall scan #'search-forward))))
          (setq body (buffer-string)))
        (insert (propertize (concat lnum body "\n")
                            'xibe-file file
                            'xibe-line line
                            'xibe-col col
                            'mouse-face 'highlight))))))

(defun xibe-search--filter (proc chunk)
  "Parse rg --vimgrep output incrementally."
  (let ((buf (process-buffer proc)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        ;; ignore a chunk from a superseded search whose buffer was reused
        (when (eq proc xibe-search--proc)
        (setq xibe-search--carry (concat xibe-search--carry chunk))
        (let ((lines (split-string xibe-search--carry "\r?\n")))
          ;; last element may be a partial line; carry it
          (setq xibe-search--carry (car (last lines)))
          (dolist (l (butlast lines))
            ;; PATH:LINE:COL:TEXT -- the path itself may contain colons
            ;; (Windows drive letters, odd filenames), so match the two
            ;; numeric fields explicitly and let the path be non-greedy.
            (when (string-match
                   "\\`\\(.+?\\):\\([0-9]+\\):\\([0-9]+\\):\\(.*\\)\\'" l)
              (xibe-search--insert-line
               (expand-file-name (match-string 1 l) (xibe-workspace-ensure))
               (string-to-number (match-string 2 l))
               (string-to-number (match-string 3 l))
               (match-string 4 l)
               xibe-search--query)))))))))

(defun xibe-search--sentinel (proc _ev)
  (let ((buf (process-buffer proc)))
    (when (and (buffer-live-p buf)
               (eq proc (buffer-local-value 'xibe-search--proc buf))
               (memq (process-status proc) '(exit signal)))
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (save-excursion
            (goto-char (point-min))
            (when (re-search-forward "^Searching…" nil t)
              (replace-match
               (propertize
                (format "%d matches in %d files"
                        xibe-search--hits xibe-search--files)
                'face 'xibe-search-count)))))))))

;;;; jumping --------------------------------------------------------------------

(defun xibe-search--goto-byte-col (col)
  "Move point to 1-based BYTE column COL on the current line.
rg's --vimgrep column is a byte offset; converting through the buffer's
coding system lands correctly on lines with tabs or multibyte chars."
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (cs  (or buffer-file-coding-system 'utf-8))
         (bytes (encode-coding-string
                 (buffer-substring-no-properties bol eol) cs))
         (n (min (max 0 (1- col)) (length bytes)))
         (prefix (decode-coding-string (substring bytes 0 n) cs)))
    (goto-char (min (+ bol (length prefix)) eol))))

(defun xibe-search-visit ()
  "Open the hit (or file header) at point in the editor area."
  (interactive)
  (let ((file (get-text-property (line-beginning-position) 'xibe-file))
        (line (get-text-property (line-beginning-position) 'xibe-line))
        (col  (get-text-property (line-beginning-position) 'xibe-col)))
    (when file
      (let ((win (or (get-window-with-predicate
                      (lambda (w) (not (window-parameter w 'window-side))))
                     (selected-window))))
        (select-window win)
        (find-file file)
        (when line
          (goto-char (point-min))
          (forward-line (1- line))
          ;; rg's --vimgrep column is a 1-based BYTE offset into the line;
          ;; convert bytes -> chars so tabs / multibyte land correctly.
          (when (and col (> col 1))
            (xibe-search--goto-byte-col col))
          (recenter))))))

(defun xibe-search-next ()
  "Move to the next hit line."
  (interactive)
  (forward-line 1)
  (while (and (not (eobp))
              (not (get-text-property (line-beginning-position) 'xibe-line)))
    (forward-line 1)))

(defun xibe-search-prev ()
  "Move to the previous hit line."
  (interactive)
  (forward-line -1)
  (while (and (not (bobp))
              (not (get-text-property (line-beginning-position) 'xibe-line)))
    (forward-line -1)))

;;;; mode + entry ---------------------------------------------------------------

(defvar xibe-search-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "RET") #'xibe-search-visit)
    (define-key m [mouse-1]   (lambda (e) (interactive "e")
                                (mouse-set-point e) (xibe-search-visit)))
    (define-key m (kbd "n")   #'xibe-search-next)
    (define-key m (kbd "p")   #'xibe-search-prev)
    (define-key m (kbd "g")   (lambda () (interactive)
                                (xibe-search xibe-search--query)))
    (define-key m (kbd "q")   #'quit-window)
    m))

(define-derived-mode xibe-search-mode special-mode "xibe-search"
  "Results of a workspace-wide search."
  (setq-local truncate-lines t)
  (when (fboundp 'display-line-numbers-mode) (display-line-numbers-mode 0))
  (setq-local display-line-numbers nil))

;;;###autoload
(defun xibe-search (query)
  "Search the workspace for QUERY with ripgrep (Zed's Cmd-Shift-F)."
  (interactive
   (list (read-string
          (format "Search [%s]: " (xibe-workspace-name))
          (when (use-region-p)
            (buffer-substring-no-properties (region-beginning) (region-end))))))
  (when (string-empty-p query) (user-error "Empty query"))
  (unless (executable-find "rg")
    (user-error "xibe-search needs ripgrep (rg) on PATH"))
  (let ((root (xibe-workspace-ensure))
        (buf (get-buffer-create xibe-search-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'xibe-search-mode) (xibe-search-mode))
      (when (process-live-p xibe-search--proc)
        (kill-process xibe-search--proc))
      (setq xibe-search--proc nil)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize (format "“%s”  " query) 'face 'bold)
                "Searching…\n\n"))
      (setq xibe-search--query query
            xibe-search--hits 0
            xibe-search--files 0
            xibe-search--last-file nil
            xibe-search--carry ""
            default-directory root)
      (setq xibe-search--proc
            (let ((process-connection-type nil))  ; PIPE: a pty line-wraps at
                                                  ; terminal width and injects
                                                  ; \r, shredding --vimgrep
                                                  ; lines into fragments
              (make-process
               :name "xibe-rg" :buffer buf :noquery t
               :connection-type 'pipe
               :command `("rg" "--vimgrep" "--no-heading" "--color" "never"
                          ,@xibe-search-rg-args "--" ,query ".")
               :filter #'xibe-search--filter
               :sentinel #'xibe-search--sentinel))))
    (pop-to-buffer buf '((display-buffer-reuse-window
                          display-buffer-below-selected)
                         (window-height . 0.35)))))

(provide 'xibe-search)
;;; xibe-search.el ends here
