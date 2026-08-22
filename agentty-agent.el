;;; agentty-agent.el --- agentty in a native grid dock, with follow-along  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Runs agentty's real TUI in a buffer docked on the right, scoped to the
;; active workspace.  Sets AGENTTY_HOST=emacs so agentty emits binary grid
;; frames (decoded natively by agentty-grid.el) and a private OSC 5379
;; whenever a tool touches a file; we intercept it and open that file
;; natively in the editor area (follow-along), turning the agent from a chat
;; box into something that drives the editor.
;;
;; The dock is rendered entirely in-process by the native grid backend
;; (agentty-grid.el + agentty-grid.so): no vterm, no external terminal
;; dependency.  Everything here is standard Emacs.

;;; Code:

(require 'agentty-workspace)
(require 'agentty-layout)
(require 'agentty-install)
;; Native grid renderer -- the sole backend for the agent dock.  Load the .el
;; BY FILENAME: a bare (require 'agentty-grid) would find agentty-grid.so first
;; on the load path and fail, because the module provides `agentty-grid-module',
;; not `agentty-grid'.  The .el itself module-loads the .so.
(load (expand-file-name "agentty-grid.el"
                        (file-name-directory
                         (or load-file-name buffer-file-name default-directory)))
      nil t)

;; Forward declarations for the grid backend.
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
  "When non-nil, follow the files the agent touches (its OSC 5379 hint).
WHICH events actually open/reveal a file is controlled by
`agentty-follow-along-events' — this is the master on/off switch."
  :type 'boolean :group 'agentty)

(defcustom agentty-follow-along-events '(edit write move)
  "Tool kinds whose file hint pulls the file into the editor area.
Each agentty file tool emits an OSC 5379 hint carrying its KIND; only
kinds in this list trigger follow-along.  The default follows
MUTATIONS (edit/write/move) — the changes you actually want to watch —
and leaves reads quiet, so a grep/read sweep no longer thrashes your
windows.  Add `read' to also trail the agent's reads; add `list_dir'
to reveal directories."
  :type '(set (const :tag "edit"     edit)
              (const :tag "write"    write)
              (const :tag "move"     move)
              (const :tag "read"     read)
              (const :tag "list_dir" list_dir))
  :group 'agentty)

(defcustom agentty-follow-along-pulse t
  "When non-nil, briefly pulse the touched line so a follow is noticeable
without being disruptive.  Uses `pulse.el' when available."
  :type 'boolean :group 'agentty)

(defcustom agentty-follow-along-steal-point nil
  "When non-nil, always move point to the touched line, even if you are
already reading that file.  The default (nil) is gentler: if the file is
already visible and you are NOT parked at its end, your point is left
exactly where it was and only a pulse marks the spot — so the agent
re-touching a file you're studying never yanks you around."
  :type 'boolean :group 'agentty)

(defcustom agentty-follow-along-confine t
  "Restrict follow-along to files inside the active workspace.
The follow hint is an OSC payload emitted by the agent process, so its
PATH is untrusted: a confused or hostile agent could point it at any file
(e.g. ~/.ssh/id_rsa).  When non-nil (the default), a hint whose resolved
path escapes `agentty-workspace-root' is IGNORED rather than opened.
Set to nil to follow anywhere the agent points (the old behaviour)."
  :type 'boolean :group 'agentty)

(defface agentty-follow-mutate-face
  '((t :inherit pulse-highlight-start-face :extend t))
  "Face flashed on a line the agent EDIT/WRITE/MOVE-touched."
  :group 'agentty)

(defface agentty-follow-read-face
  '((((background dark))  :background "#2b3b2b" :extend t)
    (((background light)) :background "#e6f2e6" :extend t))
  "Face flashed on a line the agent merely READ."
  :group 'agentty)

(defvar agentty-buffer-name "*agentty*")

;;;; OSC 5379 follow-along -----------------------------------------------------
;;
;; agentty emits:  ESC ] 5379 ; agentty;{"event":"file","kind":..,"path":..} ST
;; The grid backend decodes these out of band and hands the payload to
;; `agentty--handle-follow' (wired via `agentty-grid--follow').

(defvar agentty--follow-window nil
  "Editor window follow-along reuses so touched files don't scatter.")

(defvar agentty--follow-last nil
  "Cons (PATH . LINE) of the file last revealed by follow-along.")

(defun agentty--follow-target-window ()
  "Pick the editor-area window follow-along should reveal files in.
Reuses a remembered window when it is still live and not a side dock,
so a read/edit sweep lands in ONE place instead of scattering buffers."
  (if (and (window-live-p agentty--follow-window)
           (not (window-parameter agentty--follow-window 'window-side)))
      agentty--follow-window
    (setq agentty--follow-window
          (or (get-window-with-predicate
               (lambda (w) (not (window-parameter w 'window-side))))
              (selected-window)))))

(defun agentty--follow-pulse (kind)
  "Flash the current line to mark a KIND follow, if pulsing is enabled."
  (when (and agentty-follow-along-pulse (require 'pulse nil t))
    (let ((face (if (memq kind '(edit write move))
                    'agentty-follow-mutate-face
                  'agentty-follow-read-face)))
      (ignore-errors
        (pulse-momentary-highlight-one-line (point) face)))))

(defun agentty--follow-allowed-p (path)
  "Non-nil if PATH may be opened by follow-along.
When `agentty-follow-along-confine' is set, PATH must resolve to a
location inside `agentty-workspace-root'; the untrusted agent hint can
not steer us into arbitrary files outside the project."
  (or (not agentty-follow-along-confine)
      (let ((root agentty-workspace-root))
        (and root
             (let ((abs  (file-truename (expand-file-name path)))
                    (base (file-truename (file-name-as-directory root))))
               ;; abs must be at or below base (string-prefix on truenames,
               ;; which have symlinks resolved so `..' can't escape).
               (string-prefix-p base (file-name-as-directory abs)))))))

(defun agentty--handle-follow (payload)
  "Handle a decoded OSC 5379 PAYLOAD string (\"agentty;{json}\")."
  (when (and agentty-follow-along
             (string-prefix-p "agentty;" payload))
    (let* ((json (substring payload (length "agentty;")))
           (obj (ignore-errors (json-parse-string json :object-type 'alist))))
      (when obj
        (let* ((event (alist-get 'event obj))
               (path  (alist-get 'path obj))
               (line  (alist-get 'line obj))
               (kind  (let ((k (alist-get 'kind obj)))
                        (and (stringp k) (intern k)))))
          (when (and (equal event "file") path
                     (memq kind agentty-follow-along-events)
                     (agentty--follow-allowed-p path))
            (cond
             ;; A directory listing: don't yank open dired mid-turn; just
             ;; nudge the explorer if one is showing.
             ((and (eq kind 'list_dir) (file-directory-p path))
              (when (fboundp 'agentty-explorer-refresh)
                (ignore-errors (agentty-explorer-refresh))))
             ((file-exists-p path)
              (agentty--open-follow path line kind)))))))))

(defun agentty--open-follow (path line kind)
  "Reveal PATH (at LINE, from a KIND tool) in the editor area, calmly.
Keeps the agent dock focused.  If PATH is already visible and you're
not parked at its end, your point is preserved unless
`agentty-follow-along-steal-point' is set — only a pulse marks the spot."
  (let* ((win (agentty--follow-target-window))
         (agent-win (selected-window))
         (existing (get-file-buffer path))
         ;; Are we actively reading this buffer (visible, point not at tail)?
         (studying (and existing
                        (get-buffer-window existing)
                        (with-current-buffer existing
                          (< (point) (point-max))))))
    (with-selected-window win
      (find-file path)
      (when (and line (integerp line)
                 (or agentty-follow-along-steal-point (not studying)))
        (goto-char (point-min))
        (forward-line (1- line))
        (recenter))
      (agentty--follow-pulse kind))
    (setq agentty--follow-last (cons path line))
    ;; keep the user's focus where it was (usually the agent dock)
    (when (window-live-p agent-win) (select-window agent-win))))

;;;###autoload
(defun agentty-follow-along-toggle ()
  "Toggle whether the editor follows the files the agent touches."
  (interactive)
  (setq agentty-follow-along (not agentty-follow-along))
  (message "agentty follow-along %s"
           (if agentty-follow-along "on" "off")))

;;;###autoload
(defun agentty-follow-visit-last ()
  "Jump to the file follow-along last revealed (even if you dismissed it)."
  (interactive)
  (if agentty--follow-last
      (agentty--open-follow (car agentty--follow-last)
                            (cdr agentty--follow-last)
                            'read)
    (message "agentty: no file touched yet")))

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
    (and buf (agentty-grid-live-p buf))))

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

(defun agentty-show ()
  "Show the Agent dock, spawning agentty at the correct size if needed."
  (interactive)
  (let* ((fresh (not (agentty--live-p)))
         (buf (get-buffer-create agentty-buffer-name))
         (win (agentty-layout-show 'agent buf t)))
    (when fresh
      ;; CRITICAL: dock the buffer FIRST, then start the backend, so it reads
      ;; the real side-window geometry -- starting the PTY before the window
      ;; exists gives agentty a wrong (too-small) size and the TUI overflows.
      (with-selected-window win
        (agentty--grid-spawn buf win)))
    win))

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
    (kill-buffer buf))                       ; grid kill-buffer-hook frees the session
  (agentty-show))

;;;; send editor context -------------------------------------------------------

(defun agentty--send (text)
  "Focus the agent and type TEXT into agentty's composer."
  (let ((win (agentty-show)))
    (agentty-grid-send-string (window-buffer win) text)))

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
