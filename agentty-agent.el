;;; agentty-agent.el --- agentty in a vterm dock, with follow-along  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Runs agentty's real TUI in a vterm buffer docked on the right, scoped to the
;; active workspace.  Sets AGENTTY_HOST=emacs so agentty emits a private
;; OSC 5379 whenever a tool touches a file; we intercept it and open that file
;; natively in the editor area (follow-along), turning the agent from a chat
;; box into something that drives the editor.
;;
;; vterm is the one external dependency -- it is the only Emacs terminal that
;; renders agentty's animated full-screen TUI faithfully.  Everything else here
;; is standard Emacs.

;;; Code:

(require 'agentty-workspace)
(require 'agentty-layout)
(require 'agentty-install)
;; Native grid backend (optional).  Load the .el by name -- a bare
;; `require' would match agentty-grid.so first (it provides a different
;; feature) and error; the .el itself owns module-load.
(load (expand-file-name "agentty-grid.el"
                        (file-name-directory (or load-file-name
                                                 buffer-file-name
                                                 default-directory)))
      t t)

;; Forward declarations for the optionally-loaded grid backend.
(declare-function agentty-grid-available-p "agentty-grid")
(declare-function agentty-grid-spawn "agentty-grid" (buf program args cwd win))
(declare-function agentty-grid-send-string "agentty-grid" (buf string))
(declare-function agentty-grid-live-p "agentty-grid" (buf))
(defvar agentty-grid--follow)

(defcustom agentty-program nil
  "agentty executable for the agent dock.
When nil (the default), agentty uses its own MANAGED binary (see
`agentty-install-agentty'), installing it on first use.  Set to an absolute
path or a program name to override."
  :type '(choice (const :tag "Managed (auto-install)" nil) string)
  :group 'agentty)
(defcustom agentty-args nil
  "Extra CLI args passed to agentty, e.g. \='(\"-m\" \"...\")."
  :type '(repeat string) :group 'agentty)

(defcustom agentty-sandbox "off"
  "Value for agentty's --sandbox flag (\"off\" | \"on\" | \"auto\").
nil omits the flag (agentty's own default)."
  :type '(choice (const "off") (const "on") (const "auto") (const nil))
  :group 'agentty)

(defcustom agentty-boundary "/"
  "Value for agentty's -w/--workspace filesystem ACCESS BOUNDARY.
This is NOT the working directory -- agentty is launched FROM the Emacs
workspace (that becomes its cwd); -w only bounds how far its file tools may
reach.  \"/\" opens the whole filesystem (the gate off).  Set to nil to omit
the flag and let agentty scope the boundary to its cwd instead."
  :type '(choice (const :tag "Whole filesystem" "/") directory (const nil))
  :group 'agentty)
(defcustom agentty-follow-along t
  "When non-nil, open files the agent touches (its OSC 5379 hint)."
  :type 'boolean :group 'agentty)

(defcustom agentty-backend 'auto
  "Which renderer drives the agent dock.
`auto' uses the native grid module when it is built and dynamic modules
are available (fast, no external dependency), else falls back to `vterm'.
`grid' forces the module (errors if unavailable); `vterm' forces vterm."
  :type '(choice (const :tag "Auto (grid if built, else vterm)" auto)
                 (const :tag "Native grid module" grid)
                 (const :tag "vterm" vterm))
  :group 'agentty)

(defun agentty--use-grid-p ()
  "Non-nil when the dock should use the native grid backend."
  (pcase agentty-backend
    ('vterm nil)
    ('grid (or (and (fboundp 'agentty-grid-available-p)
                    (agentty-grid-available-p))
               (user-error "agentty-backend is `grid' but the module isn't available")))
    (_ (and (fboundp 'agentty-grid-available-p)
            (agentty-grid-available-p)))))

(defvar agentty-buffer-name "*agentty*")

(declare-function vterm-mode "ext:vterm")
(declare-function vterm-send-string "ext:vterm" (string &optional paste))
(defvar vterm-shell)
(defvar vterm-environment)
(defvar vterm--filter-buffer-substring-hook nil)

;;;; OSC 5379 follow-along -----------------------------------------------------
;;
;; agentty emits:  ESC ] 5379 ; agentty;{"event":"file","kind":..,"path":..} ST
;; vterm hands unrecognized OSC strings to `vterm-osc-handlers' (an alist keyed
;; by the numeric code as a string).  We register 5379.

(defvar agentty--osc-partial ""
  "Accumulator for an OSC payload split across vterm chunks.")

(defun agentty--handle-follow (payload)
  "Handle a decoded OSC 5379 PAYLOAD string (\"agentty;{json}\")."
  (when (and agentty-follow-along
             (string-prefix-p "agentty;" payload))
    (let* ((json (substring payload (length "agentty;")))
           (obj (ignore-errors (json-parse-string json :object-type 'alist))))
      (when obj
        (let ((event (alist-get 'event obj))
              (path  (alist-get 'path obj))
              (line  (alist-get 'line obj)))
          (when (and (equal event "file") path (file-exists-p path))
            (agentty--open-follow path line)))))))

(defun agentty--open-follow (path line)
  "Open PATH at LINE in the editor area without stealing the agent focus."
  (let ((win (or (get-window-with-predicate
                  (lambda (w) (not (window-parameter w 'window-side))))
                 (selected-window)))
        (agent-win (selected-window)))
    (with-selected-window win
      (find-file path)
      (when (and line (integerp line))
        (goto-char (point-min))
        (forward-line (1- line))))
    ;; keep the user's focus where it was (usually the agent dock)
    (when (window-live-p agent-win) (select-window agent-win))))

(defun agentty--register-osc ()
  "Register the 5379 OSC handler on the local vterm, if supported."
  (when (boundp 'vterm-osc-handlers)
    (setq-local vterm-osc-handlers
                (cons (cons "5379"
                            (lambda (_command payload)
                              (agentty--handle-follow payload)))
                      (default-value 'vterm-osc-handlers)))))

;;;; process -------------------------------------------------------------------

(defun agentty--program ()
  "Resolve the agentty executable to run.
Order: an explicit `agentty-program' > agentty's managed binary >
`agentty' on PATH.  When none is available, offer to install the managed
binary.  Signals if the user declines and nothing is on PATH."
  (or (and agentty-program
           (or (executable-find agentty-program)
               (and (file-executable-p agentty-program)
                    agentty-program)))
      (agentty-installed-p)
      (executable-find "agentty")
      (if (y-or-n-p
           (format "agentty needs agentty %s. Download it now (~a few MB)? "
                   agentty-version))
          (agentty-install-agentty)
        (user-error
         "agentty: no agentty (run M-x agentty-install-agentty or set agentty-program)"))))

(defun agentty--live-p ()
  (let ((buf (get-buffer agentty-buffer-name)))
    (and buf
         (if (agentty--use-grid-p)
             (agentty-grid-live-p buf)
           (and (get-buffer-process buf) t)))))

(defun agentty--grid-spawn (buf win)
  "Start agentty via the native grid module in BUF, sized to WIN."
  (let* ((root (agentty-workspace-ensure))
         (program (agentty--program))
         (flags (append
                 (when agentty-sandbox (list "--sandbox" agentty-sandbox))
                 (when agentty-boundary (list "-w" agentty-boundary))
                 agentty-args)))
    (agentty-grid-spawn buf program flags root win)
    (with-current-buffer buf
      (setq agentty-grid--follow
            (when agentty-follow-along #'agentty--handle-follow)))))

(defun agentty--spawn (buf)
  "Start agentty's vterm process in BUF.  Must be called while BUF is shown
in its side window so vterm reads the real dimensions."
  (let* ((root (agentty-workspace-ensure))
         (default-directory root)          ; <- becomes agentty's cwd
         (program (agentty--program))
         (flags (append
                 (when agentty-sandbox
                   (list "--sandbox" agentty-sandbox))
                 (when agentty-boundary
                   (list "-w" agentty-boundary))
                 agentty-args))
         (cmd (string-join
               (cons (shell-quote-argument program)
                     (mapcar #'shell-quote-argument flags))
               " ")))
    (with-current-buffer buf
      (let ((vterm-shell cmd)
            (vterm-environment
             (append '("AGENTTY_HOST=emacs") vterm-environment)))
        (vterm-mode))
      (agentty--register-osc)
      ;; Keep agentty's PTY size synced when the user drags the dock divider
      ;; or the frame resizes -- otherwise maya renders to a stale size and
      ;; the TUI overflows / clips.
      (add-hook 'window-size-change-functions
                #'agentty--on-size-change nil t))))

(defun agentty--on-size-change (frame-or-win)
  "Re-sync agentty's PTY when its window changes size."
  (let ((win (agentty-layout-window 'agent)))
    (when (and win (window-live-p win)
               (or (eq frame-or-win (window-frame win))
                   (eq frame-or-win win)))
      (agentty--sync-size win))))

(defun agentty-show ()
  "Show the Agent dock, spawning agentty at the correct size if needed."
  (interactive)
  (let* ((use-grid (agentty--use-grid-p))
         (fresh (not (agentty--live-p)))
         (buf (get-buffer-create agentty-buffer-name))
         (win (agentty-layout-show 'agent buf t)))
    (when fresh
      ;; CRITICAL: dock the buffer FIRST, then start the backend, so it reads
      ;; the real side-window geometry -- starting the PTY before the window
      ;; exists gives agentty a wrong (too-small) size and the TUI overflows.
      (if use-grid
          (with-selected-window win
            (agentty--grid-spawn buf win))
        (unless (require 'vterm nil t)
          (user-error "agentty agent needs the `vterm' package"))
        (with-selected-window win
          (agentty--spawn buf))
        ;; Belt-and-braces: push the exact window size to the PTY now, and keep
        ;; it synced when the dock is resized.
        (agentty--sync-size win)))
    win))

(defun agentty--sync-size (win)
  "Force agentty's PTY to match WIN's current body size, and keep it synced."
  (when (window-live-p win)
    (let ((proc (get-buffer-process (window-buffer win))))
      (when (process-live-p proc)
        (ignore-errors
          (set-process-window-size proc (window-body-height win)
                                   (window-body-width win)))
        (when (fboundp 'vterm--window-adjust-process-window-size)
          (with-selected-window win
            (ignore-errors (vterm--window-adjust-process-window-size))))))))

(defun agentty-toggle ()
  "Toggle the Agent dock."
  (interactive)
  (if (agentty-layout-visible-p 'agent)
      (agentty-layout-hide 'agent)
    (agentty-show)))

(defun agentty-restart ()
  "Kill and respawn agentty (applies changed .agentty config + flags)."
  (interactive)
  (when-let ((buf (get-buffer agentty-buffer-name)))
    (when (get-buffer-process buf)          ; vterm path
      (delete-process (get-buffer-process buf)))
    (kill-buffer buf))                       ; grid kill-buffer-hook frees the session
  (agentty-show))

;;;; send editor context -------------------------------------------------------

(defun agentty--send (text)
  "Focus the agent and type TEXT into agentty's composer."
  (let ((win (agentty-show)))
    (if (agentty--use-grid-p)
        (agentty-grid-send-string (window-buffer win) text)
      (with-selected-window win
        (vterm-send-string text)))))

(defun agentty-send-region (beg end)
  "Send the active region to agentty as a fenced code block."
  (interactive "r")
  (let* ((file (or (buffer-file-name) (buffer-name)))
         (code (buffer-substring-no-properties beg end))
         (lang (if (boundp 'major-mode)
                   (string-remove-suffix "-mode" (symbol-name major-mode)) "")))
    (agentty--send
     (format "From %s:\n```%s\n%s\n```\n" file lang code))))

(defun agentty-send-defun ()
  "Send the current top-level definition to agentty."
  (interactive)
  (save-excursion
    (mark-defun)
    (agentty-send-region (region-beginning) (region-end))))

(defun agentty-send-buffer ()
  "Send a reference to the current file to agentty."
  (interactive)
  (when-let ((f (buffer-file-name)))
    (agentty--send (format "Look at @%s\n"
                                (file-relative-name
                                 f (or agentty-workspace-root default-directory))))))

(provide 'agentty-agent)
;;; agentty-agent.el ends here
