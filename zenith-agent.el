;;; zenith-agent.el --- agentty in a vterm dock, with follow-along  -*- lexical-binding: t; -*-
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

(require 'zenith-workspace)
(require 'zenith-layout)
(require 'zenith-install)

(defcustom zenith-agentty-program nil
  "agentty executable for the agent dock.
When nil (the default), Zenith uses its own MANAGED binary (see
`zenith-install-agentty'), installing it on first use.  Set to an absolute
path or a program name to override."
  :type '(choice (const :tag "Managed (auto-install)" nil) string)
  :group 'zenith)
(defcustom zenith-agentty-args nil
  "Extra CLI args passed to agentty (e.g. '(\"-m\" \"...\"))."
  :type '(repeat string) :group 'zenith)

(defcustom zenith-agentty-sandbox "off"
  "Value for agentty's --sandbox flag (\"off\" | \"on\" | \"auto\").
nil omits the flag (agentty's own default)."
  :type '(choice (const "off") (const "on") (const "auto") (const nil))
  :group 'zenith)

(defcustom zenith-agentty-boundary "/"
  "Value for agentty's -w/--workspace filesystem ACCESS BOUNDARY.
This is NOT the working directory -- agentty is launched FROM the Emacs
workspace (that becomes its cwd); -w only bounds how far its file tools may
reach.  \"/\" opens the whole filesystem (the gate off).  Set to nil to omit
the flag and let agentty scope the boundary to its cwd instead."
  :type '(choice (const :tag "Whole filesystem" "/") directory (const nil))
  :group 'zenith)
(defcustom zenith-follow-along t
  "When non-nil, open files the agent touches (its OSC 5379 hint)."
  :type 'boolean :group 'zenith)

(defvar zenith-agent-buffer-name "*zenith-agent*")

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

(defvar zenith-agent--osc-partial ""
  "Accumulator for an OSC payload split across vterm chunks.")

(defun zenith-agent--handle-follow (payload)
  "Handle a decoded OSC 5379 PAYLOAD string (\"agentty;{json}\")."
  (when (and zenith-follow-along
             (string-prefix-p "agentty;" payload))
    (let* ((json (substring payload (length "agentty;")))
           (obj (ignore-errors (json-parse-string json :object-type 'alist))))
      (when obj
        (let ((event (alist-get 'event obj))
              (path  (alist-get 'path obj))
              (line  (alist-get 'line obj)))
          (when (and (equal event "file") path (file-exists-p path))
            (zenith-agent--open-follow path line)))))))

(defun zenith-agent--open-follow (path line)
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

(defun zenith-agent--register-osc ()
  "Register the 5379 OSC handler on the local vterm, if supported."
  (when (boundp 'vterm-osc-handlers)
    (setq-local vterm-osc-handlers
                (cons (cons "5379"
                            (lambda (_command payload)
                              (zenith-agent--handle-follow payload)))
                      (default-value 'vterm-osc-handlers)))))

;;;; process -------------------------------------------------------------------

(defun zenith-agent--program ()
  "Resolve the agentty executable to run.
Order: an explicit `zenith-agentty-program' > Zenith's managed binary >
`agentty' on PATH.  When none is available, offer to install the managed
binary.  Signals if the user declines and nothing is on PATH."
  (or (and zenith-agentty-program
           (or (executable-find zenith-agentty-program)
               (and (file-executable-p zenith-agentty-program)
                    zenith-agentty-program)))
      (zenith-agentty-installed-p)
      (executable-find "agentty")
      (if (y-or-n-p
           (format "Zenith needs agentty %s. Download it now (~a few MB)? "
                   zenith-agentty-version))
          (zenith-install-agentty)
        (user-error
         "Zenith: no agentty (run M-x zenith-install-agentty or set zenith-agentty-program)"))))

(defun zenith-agent--live-p ()
  (let ((buf (get-buffer zenith-agent-buffer-name)))
    (and buf (get-buffer-process buf) t)))

(defun zenith-agent--spawn (buf)
  "Start agentty's vterm process in BUF.  Must be called while BUF is shown
in its side window so vterm reads the real dimensions."
  (let* ((root (zenith-workspace-ensure))
         (default-directory root)          ; <- becomes agentty's cwd
         (program (zenith-agent--program))
         (flags (append
                 (when zenith-agentty-sandbox
                   (list "--sandbox" zenith-agentty-sandbox))
                 (when zenith-agentty-boundary
                   (list "-w" zenith-agentty-boundary))
                 zenith-agentty-args))
         (cmd (string-join
               (cons (shell-quote-argument program)
                     (mapcar #'shell-quote-argument flags))
               " ")))
    (with-current-buffer buf
      (let ((vterm-shell cmd)
            (vterm-environment
             (append '("AGENTTY_HOST=emacs") vterm-environment)))
        (vterm-mode))
      (zenith-agent--register-osc)
      ;; Keep agentty's PTY size synced when the user drags the dock divider
      ;; or the frame resizes -- otherwise maya renders to a stale size and
      ;; the TUI overflows / clips.
      (add-hook 'window-size-change-functions
                #'zenith-agent--on-size-change nil t))))

(defun zenith-agent--on-size-change (frame-or-win)
  "Re-sync agentty's PTY when its window changes size."
  (let ((win (zenith-layout-window 'agent)))
    (when (and win (window-live-p win)
               (or (eq frame-or-win (window-frame win))
                   (eq frame-or-win win)))
      (zenith-agent--sync-size win))))

(defun zenith-agent-show ()
  "Show the Agent dock, spawning agentty at the correct size if needed."
  (interactive)
  (let* ((fresh (not (and (get-buffer zenith-agent-buffer-name)
                          (get-buffer-process zenith-agent-buffer-name))))
         (buf (get-buffer-create zenith-agent-buffer-name))
         (win (zenith-layout-show 'agent buf t)))
    (when fresh
      ;; CRITICAL: dock the buffer FIRST, then start vterm, so vterm reads the
      ;; real side-window geometry -- starting the PTY before the window
      ;; exists gives agentty a wrong (too-small) size and the TUI overflows.
      (unless (require 'vterm nil t)
        (user-error "Zenith agent needs the `vterm' package"))
      (with-selected-window win
        (zenith-agent--spawn buf))
      ;; Belt-and-braces: push the exact window size to the PTY now, and keep
      ;; it synced when the dock is resized.
      (zenith-agent--sync-size win))
    win))

(defun zenith-agent--sync-size (win)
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

(defun zenith-agent-toggle ()
  "Toggle the Agent dock."
  (interactive)
  (if (zenith-layout-visible-p 'agent)
      (zenith-layout-hide 'agent)
    (zenith-agent-show)))

(defun zenith-agent-restart ()
  "Kill and respawn agentty (applies changed .agentty config + flags)."
  (interactive)
  (when-let ((buf (get-buffer zenith-agent-buffer-name)))
    (when (get-buffer-process buf)
      (delete-process (get-buffer-process buf)))
    (kill-buffer buf))
  (zenith-agent-show))

;;;; send editor context -------------------------------------------------------

(defun zenith-agent--send (text)
  "Focus the agent and type TEXT into agentty's composer."
  (let ((win (zenith-agent-show)))
    (with-selected-window win
      (vterm-send-string text))))

(defun zenith-agent-send-region (beg end)
  "Send the active region to agentty as a fenced code block."
  (interactive "r")
  (let* ((file (or (buffer-file-name) (buffer-name)))
         (code (buffer-substring-no-properties beg end))
         (lang (if (boundp 'major-mode)
                   (string-remove-suffix "-mode" (symbol-name major-mode)) "")))
    (zenith-agent--send
     (format "From %s:\n```%s\n%s\n```\n" file lang code))))

(defun zenith-agent-send-defun ()
  "Send the current top-level definition to agentty."
  (interactive)
  (save-excursion
    (mark-defun)
    (zenith-agent-send-region (region-beginning) (region-end))))

(defun zenith-agent-send-buffer ()
  "Send a reference to the current file to agentty."
  (interactive)
  (when-let ((f (buffer-file-name)))
    (zenith-agent--send (format "Look at @%s\n"
                                (file-relative-name
                                 f (or zenith-workspace-root default-directory))))))

(provide 'zenith-agent)
;;; zenith-agent.el ends here
