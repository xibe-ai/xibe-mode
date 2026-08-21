;;; agentty-theme.el --- Modeline + face polish for the Zed feel  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; Small, optional cosmetic layer: a minimal modeline and clean editor tabs so
;; the frame reads like Zed.  No color theme is imposed -- it inherits the
;; user's, only tightening chrome.  Toggled by `agentty-theme-apply' /
;; `agentty-theme-restore', which `agentty-mode' calls.

;;; Code:

(require 'tab-line nil t)

(defcustom agentty-tabs t
  "When non-nil, show Zed-style editor tabs via `tab-line-mode'."
  :type 'boolean :group 'agentty)

(defcustom agentty-minimal-modeline t
  "When non-nil, use a compact agentty modeline in editor buffers."
  :type 'boolean :group 'agentty)

(defcustom agentty-block-cursor t
  "When non-nil, use a solid block cursor (the Zed/terminal look)."
  :type 'boolean :group 'agentty)

(defcustom agentty-ui-font-scale 0.9
  "Scale factor for the WHOLE UI font, applied frame-wide by `agentty-mode'.
1.0 leaves the font untouched; 0.9 is one step smaller.  Because every
window inherits the `default' face, this shrinks the editor, the Explorer,
the agentty dock, and the minibuffer uniformly.  Reverted on mode off."
  :type 'number :group 'agentty)

;;;; tabs (Zed look) -----------------------------------------------------------

(defun agentty-theme--shade (hex delta)
  "Lighten (+) or darken (-) HEX color by DELTA (0-100 scale-ish)."
  (if (and (stringp hex) (string-prefix-p "#" hex) (= (length hex) 7))
      (apply #'format "#%02x%02x%02x"
             (mapcar (lambda (i)
                       (let ((c (string-to-number
                                 (substring hex (1+ (* i 2)) (+ 3 (* i 2))) 16)))
                         (min 255 (max 0 (+ c (* delta 2))))))
                     '(0 1 2)))
    hex))


(defun agentty-theme--tab-name (buffer &optional _bufs)
  "Tab label: \" ● name \" when modified, padded for breathing room."
  (let ((name (buffer-name buffer)))
    (concat " "
            (if (and (buffer-file-name buffer)
                     (buffer-modified-p buffer))
                "● " "")
            name " ")))

(defun agentty-theme--style-tabs ()
  "Restyle tab-line into flat, quiet, Zed-like tabs.
Derives colors from the CURRENT theme so it works on any palette:
active tab = editor background (reads as part of the buffer);
inactive tabs recede into a slightly darker strip; no boxes, no 3-D."
  (let* ((bg      (face-attribute 'default :background nil t))
         (fg      (face-attribute 'default :foreground nil t))
         (dim     (face-attribute 'shadow  :foreground nil t))
         (strip   (if (eq (frame-parameter nil 'background-mode) 'light)
                      "#00000012" "#ffffff0c"))) ; translucent-ish fallback
    (ignore strip)
    ;; the bar behind the tabs: slightly offset from the editor bg
    (set-face-attribute 'tab-line nil
                        :background (agentty-theme--shade bg -6)
                        :foreground dim
                        :height 0.95
                        :box nil :inherit nil)
    ;; current tab: merges with the editor — the Zed signature
    (set-face-attribute 'tab-line-tab-current nil
                        :background bg :foreground fg
                        :weight 'semibold
                        :box `(:line-width (6 . 3) :color ,bg))
    ;; other tabs: quiet, flat
    (set-face-attribute 'tab-line-tab nil
                        :background (agentty-theme--shade bg -6)
                        :foreground dim
                        :box `(:line-width (6 . 3)
                               :color ,(agentty-theme--shade bg -6)))
    (set-face-attribute 'tab-line-tab-inactive nil
                        :inherit 'tab-line-tab :background 'unspecified)
    (when (facep 'tab-line-highlight)   ; hover
      (set-face-attribute 'tab-line-highlight nil
                          :background (agentty-theme--shade bg 8)
                          :foreground fg :box nil)))
  (setq tab-line-close-button-show nil        ; Zed shows × on hover only;
        tab-line-new-button-show nil          ; Emacs can't — cleaner without
        tab-line-separator ""
        tab-line-tab-name-function #'agentty-theme--tab-name))

(defvar agentty-theme--saved nil "Saved settings for restore.")

(defun agentty-theme--branch ()
  "Current git branch, cached per buffer (cheap modeline)."
  (or (and (boundp 'agentty-theme--branch-cache) agentty-theme--branch-cache)
      (setq-local agentty-theme--branch-cache
                  (or (when-let* ((f (or buffer-file-name default-directory))
                                  (b (ignore-errors
                                       (car (process-lines
                                             "git" "-C"
                                             (file-name-directory (expand-file-name f))
                                             "rev-parse" "--abbrev-ref" "HEAD")))))
                        (concat " " b))   ; git-branch glyph if font has it
                      ""))))

(defun agentty-theme--breadcrumb ()
  "Workspace-relative path of the current file (Zed's breadcrumb)."
  (if-let* ((f buffer-file-name)
            (root (and (boundp 'agentty-workspace-root)
                       agentty-workspace-root)))
      (if (string-prefix-p root (expand-file-name f))
          (string-join (split-string (file-relative-name f root) "/") " › ")
        (buffer-name))
    (buffer-name)))

(defun agentty-theme--mode-line ()
  "A compact Zed-ish modeline: ● name › path • branch • ln:col • mode."
  '("%e" " "
    (:eval (if (buffer-modified-p) (propertize "● " 'face 'warning) "  "))
    (:eval (propertize (agentty-theme--breadcrumb) 'face 'mode-line-buffer-id))
    "  "
    (:eval (propertize (agentty-theme--branch) 'face 'shadow))
    "  "
    (:eval (propertize (format "%d:%d" (line-number-at-pos) (current-column))
                       'face 'shadow))
    "  "
    (:eval (propertize (format-mode-line mode-name) 'face 'shadow))
    "  "
    (:eval (when (fboundp 'agentty-workspace-name)
             (when-let ((n (agentty-workspace-name)))
               (propertize (concat " " n) 'face 'shadow))))))

(defun agentty-theme-apply ()
  "Apply agentty cosmetic tweaks."
  (unless agentty-theme--saved
    (setq agentty-theme--saved
          (list :tab-line global-tab-line-mode
                :ml (default-value 'mode-line-format)
                :cursor (default-value 'cursor-type)
                :font-height (face-attribute 'default :height nil t))))
  ;; Whole-UI font size: scale the `default' face height once, frame-wide.
  ;; Every window/dock inherits `default', so this shrinks the editor, the
  ;; Explorer, the agentty pane and the minibuffer together.  Guarded so a
  ;; scale of 1.0 (or a non-integer saved height) is a no-op.
  (let ((base (plist-get agentty-theme--saved :font-height)))
    (when (and (numberp agentty-ui-font-scale)
               (/= agentty-ui-font-scale 1.0)
               (integerp base) (> base 0))
      (set-face-attribute 'default nil
                          :height (max 1 (round (* base agentty-ui-font-scale))))))
  (when (and agentty-tabs (fboundp 'global-tab-line-mode))
    (global-tab-line-mode 1)
    (agentty-theme--style-tabs))
  (when agentty-minimal-modeline
    (setq-default mode-line-format (agentty-theme--mode-line)))
  ;; Solid block cursor, steady (no blink) — the Zed/terminal look.
  (when agentty-block-cursor
    (setq-default cursor-type 'box)
    (when (fboundp 'blink-cursor-mode) (blink-cursor-mode -1)))
  ;; ── quiet chrome ──
  ;; window dividers: hairline, not the chunky default scroll-bar gap
  (when (fboundp 'window-divider-mode)
    (setq window-divider-default-places t
          window-divider-default-bottom-width 1
          window-divider-default-right-width 1)
    (window-divider-mode 1))
  ;; fringes: slim — code sits closer to the edge, like Zed's gutter
  (when (fboundp 'fringe-mode) (fringe-mode '(6 . 6)))
  ;; region: keep the theme's color but never override glyph faces
  (set-face-attribute 'region nil :extend t)
  ;; selected/unselected window contrast: dim the inactive modeline
  (set-face-attribute 'mode-line-inactive nil :box nil)
  (ignore-errors (set-face-attribute 'mode-line nil :box nil))
  ;; minibuffer: cap growth (tall completion lists get a quarter of the
  ;; frame, not half) — combined with dock height-preservation this keeps
  ;; the minibuffer from eating the panes above it.
  (setq max-mini-window-height 0.25)
  ;; smooth sub-line scrolling everywhere it exists
  (when (fboundp 'pixel-scroll-precision-mode)
    (pixel-scroll-precision-mode 1)))

(defun agentty-theme-restore ()
  "Undo agentty cosmetic tweaks."
  (when agentty-theme--saved
    (when (fboundp 'global-tab-line-mode)
      (global-tab-line-mode (if (plist-get agentty-theme--saved :tab-line) 1 -1)))
    (setq-default mode-line-format (plist-get agentty-theme--saved :ml))
    (setq-default cursor-type (or (plist-get agentty-theme--saved :cursor) t))
    ;; restore the original whole-UI font height
    (let ((h (plist-get agentty-theme--saved :font-height)))
      (when (integerp h)
        (set-face-attribute 'default nil :height h)))
    (setq agentty-theme--saved nil)))

(provide 'agentty-theme)
;;; agentty-theme.el ends here
