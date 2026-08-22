;;; agentty-search.el --- Zed-style project-wide search  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Cmd-Shift-F, the Zed way: ripgrep the workspace asynchronously into a
;; clean, navigable results buffer — matches grouped under file headers,
;; hit counts, n/p motion, RET / mouse to jump, live highlight of the
;; matched text.  No dependencies beyond rg on PATH.

;;; Code:

(require 'agentty-workspace)
(require 'subr-x)

(defgroup agentty-search nil "Project search." :group 'agentty)

(defface agentty-search-file
  '((t :inherit font-lock-function-name-face :weight bold))
  "File headers in search results." :group 'agentty-search)
(defface agentty-search-line-number '((t :inherit shadow))
  "Line numbers in search results." :group 'agentty-search)
(defface agentty-search-match '((t :inherit match))
  "The matched text." :group 'agentty-search)
(defface agentty-search-count '((t :inherit shadow))
  "Hit counts." :group 'agentty-search)

(defcustom agentty-search-rg-args
  '("--smart-case" "--hidden" "--glob" "!.git/")
  "Extra arguments passed to ripgrep."
  :type '(repeat string) :group 'agentty-search)

(defvar agentty-search-buffer-name "*agentty-search*")
(defvar-local agentty-search--proc nil)
(defvar-local agentty-search--query nil)
(defvar-local agentty-search--hits 0)
(defvar-local agentty-search--files 0)
(defvar-local agentty-search--last-file nil)
(defvar-local agentty-search--carry "")

;;;; result insertion -----------------------------------------------------------

(defun agentty-search--insert-line (file line col text query)
  "Append one hit to the results buffer."
  (let ((inhibit-read-only t))
    (save-excursion
      (goto-char (point-max))
      ;; new file section?
      (unless (equal file agentty-search--last-file)
        (setq agentty-search--last-file file
              agentty-search--files (1+ agentty-search--files))
        (unless (bobp) (insert "\n"))
        (insert (propertize (abbreviate-file-name file)
                            'face 'agentty-search-file
                            'agentty-file file)
                "\n"))
      (setq agentty-search--hits (1+ agentty-search--hits))
      (let* ((lnum (propertize (format "%5d: " line)
                               'face 'agentty-search-line-number))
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
                                             'face 'agentty-search-match)))))
            (condition-case nil
                (funcall scan #'re-search-forward)
              (invalid-regexp
               (remove-text-properties (point-min) (point-max) '(face nil))
               (funcall scan #'search-forward))))
          (setq body (buffer-string)))
        (insert (propertize (concat lnum body "\n")
                            'agentty-file file
                            'agentty-line line
                            'agentty-col col
                            'mouse-face 'highlight))))))

(defun agentty-search--filter (proc chunk)
  "Parse rg --vimgrep output incrementally."
  (let ((buf (process-buffer proc)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        ;; ignore a chunk from a superseded search whose buffer was reused
        (when (eq proc agentty-search--proc)
        (setq agentty-search--carry (concat agentty-search--carry chunk))
        (let ((lines (split-string agentty-search--carry "\r?\n")))
          ;; last element may be a partial line; carry it
          (setq agentty-search--carry (car (last lines)))
          (dolist (l (butlast lines))
            ;; PATH:LINE:COL:TEXT -- the path itself may contain colons
            ;; (Windows drive letters, odd filenames), so match the two
            ;; numeric fields explicitly and let the path be non-greedy.
            (when (string-match
                   "\\`\\(.+?\\):\\([0-9]+\\):\\([0-9]+\\):\\(.*\\)\\'" l)
              (agentty-search--insert-line
               (expand-file-name (match-string 1 l) (agentty-workspace-ensure))
               (string-to-number (match-string 2 l))
               (string-to-number (match-string 3 l))
               (match-string 4 l)
               agentty-search--query)))))))))

(defun agentty-search--sentinel (proc _ev)
  (let ((buf (process-buffer proc)))
    (when (and (buffer-live-p buf)
               (eq proc (buffer-local-value 'agentty-search--proc buf))
               (memq (process-status proc) '(exit signal)))
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (save-excursion
            (goto-char (point-min))
            (when (re-search-forward "^Searching…" nil t)
              (replace-match
               (propertize
                (format "%d matches in %d files"
                        agentty-search--hits agentty-search--files)
                'face 'agentty-search-count)))))))))

;;;; jumping --------------------------------------------------------------------

(defun agentty-search--goto-byte-col (col)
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

(defun agentty-search-visit ()
  "Open the hit (or file header) at point in the editor area."
  (interactive)
  (let ((file (get-text-property (line-beginning-position) 'agentty-file))
        (line (get-text-property (line-beginning-position) 'agentty-line))
        (col  (get-text-property (line-beginning-position) 'agentty-col)))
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
            (agentty-search--goto-byte-col col))
          (recenter))))))

(defun agentty-search-next ()
  "Move to the next hit line."
  (interactive)
  (forward-line 1)
  (while (and (not (eobp))
              (not (get-text-property (line-beginning-position) 'agentty-line)))
    (forward-line 1)))

(defun agentty-search-prev ()
  "Move to the previous hit line."
  (interactive)
  (forward-line -1)
  (while (and (not (bobp))
              (not (get-text-property (line-beginning-position) 'agentty-line)))
    (forward-line -1)))

;;;; mode + entry ---------------------------------------------------------------

(defvar agentty-search-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "RET") #'agentty-search-visit)
    (define-key m [mouse-1]   (lambda (e) (interactive "e")
                                (mouse-set-point e) (agentty-search-visit)))
    (define-key m (kbd "n")   #'agentty-search-next)
    (define-key m (kbd "p")   #'agentty-search-prev)
    (define-key m (kbd "g")   (lambda () (interactive)
                                (agentty-search agentty-search--query)))
    (define-key m (kbd "q")   #'quit-window)
    m))

(define-derived-mode agentty-search-mode special-mode "agentty-search"
  "Results of a workspace-wide search."
  (setq-local truncate-lines t)
  (when (fboundp 'display-line-numbers-mode) (display-line-numbers-mode 0))
  (setq-local display-line-numbers nil))

;;;###autoload
(defun agentty-search (query)
  "Search the workspace for QUERY with ripgrep (Zed's Cmd-Shift-F)."
  (interactive
   (list (read-string
          (format "Search [%s]: " (agentty-workspace-name))
          (when (use-region-p)
            (buffer-substring-no-properties (region-beginning) (region-end))))))
  (when (string-empty-p query) (user-error "Empty query"))
  (unless (executable-find "rg")
    (user-error "agentty-search needs ripgrep (rg) on PATH"))
  (let ((root (agentty-workspace-ensure))
        (buf (get-buffer-create agentty-search-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'agentty-search-mode) (agentty-search-mode))
      (when (process-live-p agentty-search--proc)
        (kill-process agentty-search--proc))
      (setq agentty-search--proc nil)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize (format "“%s”  " query) 'face 'bold)
                "Searching…\n\n"))
      (setq agentty-search--query query
            agentty-search--hits 0
            agentty-search--files 0
            agentty-search--last-file nil
            agentty-search--carry ""
            default-directory root)
      (setq agentty-search--proc
            (let ((process-connection-type nil))  ; PIPE: a pty line-wraps at
                                                  ; terminal width and injects
                                                  ; \r, shredding --vimgrep
                                                  ; lines into fragments
              (make-process
               :name "agentty-rg" :buffer buf :noquery t
               :connection-type 'pipe
               :command `("rg" "--vimgrep" "--no-heading" "--color" "never"
                          ,@agentty-search-rg-args "--" ,query ".")
               :filter #'agentty-search--filter
               :sentinel #'agentty-search--sentinel))))
    (pop-to-buffer buf '((display-buffer-reuse-window
                          display-buffer-below-selected)
                         (window-height . 0.35)))))

(provide 'agentty-search)
;;; agentty-search.el ends here
