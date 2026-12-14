;;; xibe-agent.el --- xibe in a native grid dock, with follow-along  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Runs xibe's real TUI in a buffer docked on the right, scoped to the
;; active workspace.  Sets XIBE_HOST=emacs so xibe emits binary grid
;; frames (decoded natively by xibe-grid.el) and a private OSC 5379
;; whenever a tool touches a file; we intercept it and open that file
;; natively in the editor area (follow-along), turning the agent from a chat
;; box into something that drives the editor.
;;
;; The dock is rendered entirely in-process by the native grid backend
;; (xibe-grid.el + xibe-grid.so): no vterm, no external terminal
;; dependency.  Everything here is standard Emacs.

;;; Code:

(require 'xibe-workspace)
(require 'xibe-layout)
(require 'xibe-install)
;; Native grid renderer -- the sole backend for the agent dock.  Load the .el
;; BY FILENAME: a bare (require 'xibe-grid) would find xibe-grid.so first
;; on the load path and fail, because the module provides `xibe-grid-module',
;; not `xibe-grid'.  The .el itself module-loads the .so.
(load (expand-file-name "xibe-grid.el"
                        (file-name-directory
                         (or load-file-name buffer-file-name default-directory)))
      nil t)

;; Forward declarations for the grid backend.
(declare-function xibe-grid-available-p "xibe-grid")
(declare-function xibe-grid-spawn "xibe-grid" (buf program args cwd win))
(declare-function xibe-grid-send-string "xibe-grid" (buf string))
(declare-function xibe-grid-live-p "xibe-grid" (buf))
(defvar xibe-grid--follow)

(defcustom xibe-program nil
  "xibe executable for the agent dock.
When nil (the default), xibe-mode uses its own MANAGED binary (see
`xibe-install-binary'), installing it on first use.  Set to an absolute
path or a program name to override."
  :type '(choice (const :tag "Managed (auto-install)" nil) string)
  :group 'xibe)
(defcustom xibe-args nil
  "Extra CLI args passed to xibe, e.g. \='(\"-m\" \"...\")."
  :type '(repeat string) :group 'xibe)

(defcustom xibe-sandbox "off"
  "Value for xibe's --sandbox flag (\"off\" | \"on\" | \"auto\").
nil omits the flag (xibe's own default)."
  :type '(choice (const "off") (const "on") (const "auto") (const nil))
  :group 'xibe)

(defcustom xibe-boundary "/"
  "Value for xibe's -w/--workspace filesystem ACCESS BOUNDARY.
This is NOT the working directory -- xibe is launched FROM the Emacs
workspace (that becomes its cwd); -w only bounds how far its file tools may
reach.  \"/\" opens the whole filesystem (the gate off).  Set to nil to omit
the flag and let xibe scope the boundary to its cwd instead."
  :type '(choice (const :tag "Whole filesystem" "/") directory (const nil))
  :group 'xibe)
(defcustom xibe-follow-along t
  "When non-nil, follow the files the agent touches (its OSC 5379 hint).
WHICH events actually open/reveal a file is controlled by
`xibe-follow-along-events' — this is the master on/off switch."
  :type 'boolean :group 'xibe)

(defcustom xibe-follow-along-events '(edit write move)
  "Tool kinds whose file hint pulls the file into the editor area.
Each xibe file tool emits an OSC 5379 hint carrying its KIND; only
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
  :group 'xibe)

(defcustom xibe-follow-along-pulse t
  "When non-nil, briefly pulse the touched line so a follow is noticeable
without being disruptive.  Uses `pulse.el' when available."
  :type 'boolean :group 'xibe)

(defcustom xibe-follow-along-steal-point nil
  "When non-nil, always move point to the touched line, even if you are
already reading that file.  The default (nil) is gentler: if the file is
already visible and you are NOT parked at its end, your point is left
exactly where it was and only a pulse marks the spot — so the agent
re-touching a file you're studying never yanks you around."
  :type 'boolean :group 'xibe)

(defcustom xibe-follow-along-confine t
  "Restrict follow-along to files inside the active workspace.
The follow hint is an OSC payload emitted by the agent process, so its
PATH is untrusted: a confused or hostile agent could point it at any file
(e.g. ~/.ssh/id_rsa).  When non-nil (the default), a hint whose resolved
path escapes `xibe-workspace-root' is IGNORED rather than opened.
Set to nil to follow anywhere the agent points (the old behaviour)."
  :type 'boolean :group 'xibe)

(defface xibe-follow-mutate-face
  '((t :inherit pulse-highlight-start-face :extend t))
  "Face flashed on a line the agent EDIT/WRITE/MOVE-touched."
  :group 'xibe)

(defface xibe-follow-read-face
  '((((background dark))  :background "#2b3b2b" :extend t)
    (((background light)) :background "#e6f2e6" :extend t))
  "Face flashed on a line the agent merely READ."
  :group 'xibe)

(defvar xibe-buffer-name "*xibe*")

;;;; OSC 5379 follow-along -----------------------------------------------------
;;
;; xibe emits:  ESC ] 5379 ; xibe;{"event":"file","kind":..,"path":..} ST
;; (binaries released before the rename -- as agentty -- tag the payload
;; "agentty;" instead; both are accepted).
;; The grid backend decodes these out of band and hands the payload to
;; `xibe--handle-follow' (wired via `xibe-grid--follow').

(defvar xibe--follow-window nil
  "Editor window follow-along reuses so touched files don't scatter.")

(defvar xibe--follow-last nil
  "Cons (PATH . LINE) of the file last revealed by follow-along.")

(defun xibe--follow-target-window ()
  "Pick the editor-area window follow-along should reveal files in.
Reuses a remembered window when it is still live and not a side dock,
so a read/edit sweep lands in ONE place instead of scattering buffers."
  (if (and (window-live-p xibe--follow-window)
           (not (window-parameter xibe--follow-window 'window-side)))
      xibe--follow-window
    (setq xibe--follow-window
          (or (get-window-with-predicate
               (lambda (w) (not (window-parameter w 'window-side))))
              (selected-window)))))

(defun xibe--follow-pulse (kind)
  "Flash the current line to mark a KIND follow, if pulsing is enabled."
  (when (and xibe-follow-along-pulse (require 'pulse nil t))
    (let ((face (if (memq kind '(edit write move))
                    'xibe-follow-mutate-face
                  'xibe-follow-read-face)))
      (ignore-errors
        (pulse-momentary-highlight-one-line (point) face)))))

(defun xibe--follow-allowed-p (path)
  "Non-nil if PATH may be opened by follow-along.
When `xibe-follow-along-confine' is set, PATH must resolve to a
location inside `xibe-workspace-root'; the untrusted agent hint can
not steer us into arbitrary files outside the project."
  (or (not xibe-follow-along-confine)
      (let ((root xibe-workspace-root))
        (and root
             (let ((abs  (file-truename (expand-file-name path)))
                    (base (file-truename (file-name-as-directory root))))
               ;; abs must be at or below base (string-prefix on truenames,
               ;; which have symlinks resolved so `..' can't escape).
               (string-prefix-p base (file-name-as-directory abs)))))))

(defun xibe--handle-follow (payload)
  "Handle a decoded OSC 5379 PAYLOAD string (\"xibe;{json}\").
The legacy \"agentty;{json}\" tag from pre-rename binaries is accepted too."
  (when-let* ((tag (and xibe-follow-along
                        (cond ((string-prefix-p "xibe;" payload) "xibe;")
                              ((string-prefix-p "agentty;" payload) "agentty;")))))
    (let* ((json (substring payload (length tag)))
           (obj (ignore-errors (json-parse-string json :object-type 'alist))))
      (when obj
        (let* ((event (alist-get 'event obj))
               (path  (alist-get 'path obj))
               (line  (alist-get 'line obj))
               (kind  (let ((k (alist-get 'kind obj)))
                        (and (stringp k) (intern k)))))
          (when (and (equal event "file") path
                     (memq kind xibe-follow-along-events)
                     (xibe--follow-allowed-p path))
            (cond
             ;; A directory listing: don't yank open dired mid-turn; just
             ;; nudge the explorer if one is showing.
             ((and (eq kind 'list_dir) (file-directory-p path))
              (when (fboundp 'xibe-explorer-refresh)
                (ignore-errors (xibe-explorer-refresh))))
             ((file-exists-p path)
              (xibe--open-follow path line kind)))))))))

(defun xibe--open-follow (path line kind)
  "Reveal PATH (at LINE, from a KIND tool) in the editor area, calmly.
Keeps the agent dock focused.  If PATH is already visible and you're
not parked at its end, your point is preserved unless
`xibe-follow-along-steal-point' is set — only a pulse marks the spot."
  (let* ((win (xibe--follow-target-window))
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
                 (or xibe-follow-along-steal-point (not studying)))
        (goto-char (point-min))
        (forward-line (1- line))
        (recenter))
      (xibe--follow-pulse kind))
    (setq xibe--follow-last (cons path line))
    ;; keep the user's focus where it was (usually the agent dock)
    (when (window-live-p agent-win) (select-window agent-win))))

;;;###autoload
(defun xibe-follow-along-toggle ()
  "Toggle whether the editor follows the files the agent touches."
  (interactive)
  (setq xibe-follow-along (not xibe-follow-along))
  (message "xibe follow-along %s"
           (if xibe-follow-along "on" "off")))

;;;###autoload
(defun xibe-follow-visit-last ()
  "Jump to the file follow-along last revealed (even if you dismissed it)."
  (interactive)
  (if xibe--follow-last
      (xibe--open-follow (car xibe--follow-last)
                            (cdr xibe--follow-last)
                            'read)
    (message "xibe: no file touched yet")))

;;;; process -------------------------------------------------------------------

(defun xibe--program ()
  "Resolve the xibe executable to run.
Order: an explicit `xibe-program' > xibe-mode's managed binary >
`xibe' on PATH > `agentty' on PATH (installs predating the rename).
When none is available, offer to install the managed binary.  Signals
if the user declines and nothing is on PATH."
  (or (and xibe-program
           (or (executable-find xibe-program)
               (and (file-executable-p xibe-program)
                    xibe-program)))
      (xibe-installed-p)
      (executable-find "xibe")
      (executable-find "agentty")
      (if (y-or-n-p
           (format "xibe-mode needs xibe %s. Download it now (~a few MB)? "
                   xibe-version))
          (xibe-install-binary)
        (user-error
         "xibe: no xibe binary (run M-x xibe-install-binary or set xibe-program)"))))

(defun xibe--live-p ()
  (let ((buf (get-buffer xibe-buffer-name)))
    (and buf (xibe-grid-live-p buf))))

(defun xibe--grid-spawn (buf win)
  "Start xibe via the native grid module in BUF, sized to WIN."
  (let* ((root (xibe-workspace-ensure))
         (program (xibe--program))
         (flags (append
                 (when xibe-sandbox (list "--sandbox" xibe-sandbox))
                 (when xibe-boundary (list "-w" xibe-boundary))
                 xibe-args)))
    (xibe-grid-spawn buf program flags root win)
    (with-current-buffer buf
      (setq xibe-grid--follow
            (when xibe-follow-along #'xibe--handle-follow)))))

(defun xibe-show ()
  "Show the Agent dock, spawning xibe at the correct size if needed."
  (interactive)
  (let* ((fresh (not (xibe--live-p)))
         (buf (get-buffer-create xibe-buffer-name))
         (win (xibe-layout-show 'agent buf t)))
    (when fresh
      ;; CRITICAL: dock the buffer FIRST, then start the backend, so it reads
      ;; the real side-window geometry -- starting the PTY before the window
      ;; exists gives xibe a wrong (too-small) size and the TUI overflows.
      (with-selected-window win
        (xibe--grid-spawn buf win)))
    win))

(defun xibe-toggle ()
  "Toggle the Agent dock."
  (interactive)
  (if (xibe-layout-visible-p 'agent)
      (xibe-layout-hide 'agent)
    (xibe-show)))

(defun xibe-restart ()
  "Kill and respawn xibe (applies changed .xibe config + flags)."
  (interactive)
  (when-let ((buf (get-buffer xibe-buffer-name)))
    (kill-buffer buf))                       ; grid kill-buffer-hook frees the session
  (xibe-show))

;;;; send editor context -------------------------------------------------------

(defun xibe--send (text)
  "Focus the agent and type TEXT into xibe's composer."
  (let ((win (xibe-show)))
    (xibe-grid-send-string (window-buffer win) text)))

(defun xibe-send-region (beg end)
  "Send the active region to xibe as a fenced code block."
  (interactive "r")
  (let* ((file (or (buffer-file-name) (buffer-name)))
         (code (buffer-substring-no-properties beg end))
         (lang (if (boundp 'major-mode)
                   (string-remove-suffix "-mode" (symbol-name major-mode)) "")))
    (xibe--send
     (format "From %s:\n```%s\n%s\n```\n" file lang code))))

(defun xibe-send-defun ()
  "Send the current top-level definition to xibe."
  (interactive)
  (save-excursion
    (mark-defun)
    (xibe-send-region (region-beginning) (region-end))))

(defun xibe-send-buffer ()
  "Send a reference to the current file to xibe."
  (interactive)
  (when-let ((f (buffer-file-name)))
    (xibe--send (format "Look at @%s\n"
                                (file-relative-name
                                 f (or xibe-workspace-root default-directory))))))

(provide 'xibe-agent)
;;; xibe-agent.el ends here
