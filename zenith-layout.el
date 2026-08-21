;;; zenith-layout.el --- The 3-dock side-window engine  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Owns window placement.  Other modules supply a buffer and ask layout to
;; dock it as 'explorer or 'agent; nothing else pops its own side window.  The
;; middle stays a normal Emacs editing area (tabs optional).

;;; Code:

(defcustom zenith-explorer-width 30
  "Width, in columns, of the Explorer dock." :type 'integer :group 'zenith)
(defcustom zenith-agent-width 74
  "Width, in columns, of the Agent dock." :type 'integer :group 'zenith)
(defcustom zenith-explorer-side 'left
  "Side for the Explorer dock." :type '(choice (const left) (const right))
  :group 'zenith)
(defcustom zenith-agent-side 'right
  "Side for the Agent dock." :type '(choice (const left) (const right))
  :group 'zenith)

(defun zenith-layout--params (dock)
  "Return (SIDE . WIDTH) for DOCK (\\='explorer or \\='agent)."
  (pcase dock
    ('explorer (cons zenith-explorer-side zenith-explorer-width))
    ('agent    (cons zenith-agent-side    zenith-agent-width))
    (_ (error "Unknown dock: %s" dock))))

(defun zenith-layout-window (dock)
  "Return the live window currently showing DOCK, or nil."
  (let ((slot (if (eq dock 'explorer) -1 1)))
    (catch 'hit
      (walk-windows
       (lambda (w)
         (when (and (eq (window-parameter w 'window-side)
                        (car (zenith-layout--params dock)))
                    (eql (window-parameter w 'window-slot) slot))
           (throw 'hit w)))
       nil t)
      nil)))

(defun zenith-layout-show (dock buffer &optional select)
  "Dock BUFFER as DOCK.  When SELECT, move point into it.  Returns the window."
  (let* ((p (zenith-layout--params dock))
         (side (car p)) (width (cdr p))
         (slot (if (eq dock 'explorer) -1 1))
         (win (display-buffer-in-side-window
               buffer
               `((side . ,side) (slot . ,slot)
                 (window-width . ,width)
                 (preserve-size . (t . nil))
                 (window-parameters . ((no-delete-other-windows . t)
                                       (no-other-window . nil)))))))
    (when (and win select) (select-window win))
    win))

(defun zenith-layout-hide (dock)
  "Hide DOCK if visible."
  (when-let ((w (zenith-layout-window dock)))
    (delete-window w)))

(defun zenith-layout-visible-p (dock)
  "Non-nil when DOCK is currently shown."
  (and (zenith-layout-window dock) t))

(defun zenith-layout-toggle (dock ensure-fn)
  "Toggle DOCK: hide if visible, else call ENSURE-FN to build+show it."
  (if (zenith-layout-visible-p dock)
      (zenith-layout-hide dock)
    (funcall ensure-fn)))

(provide 'zenith-layout)
;;; zenith-layout.el ends here
