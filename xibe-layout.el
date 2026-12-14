;;; xibe-layout.el --- The 3-dock side-window engine  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Owns window placement.  Other modules supply a buffer and ask layout to
;; dock it as 'explorer or 'agent; nothing else pops its own side window.  The
;; middle stays a normal Emacs editing area (tabs optional).

;;; Code:

(defcustom xibe-explorer-width 30
  "Width, in columns, of the Explorer dock." :type 'integer :group 'xibe)
(defcustom xibe-width 74
  "Width, in columns, of the Agent dock." :type 'integer :group 'xibe)
(defcustom xibe-explorer-side 'left
  "Side for the Explorer dock." :type '(choice (const left) (const right))
  :group 'xibe)
(defcustom xibe-side 'right
  "Side for the Agent dock." :type '(choice (const left) (const right))
  :group 'xibe)

(defun xibe-layout--params (dock)
  "Return (SIDE . WIDTH) for DOCK (\\='explorer or \\='agent)."
  (pcase dock
    ('explorer (cons xibe-explorer-side xibe-explorer-width))
    ('agent    (cons xibe-side    xibe-width))
    (_ (error "Unknown dock: %s" dock))))

(defun xibe-layout-window (dock)
  "Return the live window currently showing DOCK, or nil."
  (let ((slot (if (eq dock 'explorer) -1 1)))
    (catch 'hit
      (walk-windows
       (lambda (w)
         (when (and (eq (window-parameter w 'window-side)
                        (car (xibe-layout--params dock)))
                    (eql (window-parameter w 'window-slot) slot))
           (throw 'hit w)))
       nil t)
      nil)))

(defun xibe-layout-show (dock buffer &optional select)
  "Dock BUFFER as DOCK.  When SELECT, move point into it.  Returns the window."
  (let* ((p (xibe-layout--params dock))
         (side (car p)) (width (cdr p))
         (slot (if (eq dock 'explorer) -1 1))
         (win (display-buffer-in-side-window
               buffer
               `((side . ,side) (slot . ,slot)
                 (window-width . ,width)
                 ;; preserve WIDTH and HEIGHT: when the minibuffer grows
                 ;; (tall completion, long prompts) Emacs takes rows from
                 ;; the windows above — height preservation steers that
                 ;; shrink to the editor area so the docks keep their
                 ;; full height instead of losing their bottom rows.
                 (preserve-size . (t . t))
                 (window-parameters . ((no-delete-other-windows . t)
                                       (no-other-window . nil)))))))
    (when win
      (window-preserve-size win nil t)   ; height
      (window-preserve-size win t t))    ; width
    (when (and win select) (select-window win))
    win))

(defun xibe-layout-hide (dock)
  "Hide DOCK if visible."
  (when-let ((w (xibe-layout-window dock)))
    (delete-window w)))

(defun xibe-layout-visible-p (dock)
  "Non-nil when DOCK is currently shown."
  (and (xibe-layout-window dock) t))

(defun xibe-layout-toggle (dock ensure-fn)
  "Toggle DOCK: hide if visible, else call ENSURE-FN to build+show it."
  (if (xibe-layout-visible-p dock)
      (xibe-layout-hide dock)
    (funcall ensure-fn)))

(provide 'xibe-layout)
;;; xibe-layout.el ends here
