;;; agentty-colors.el --- A big palette of agentty color themes + switcher  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; A curated set of cohesive COLOR themes for the whole agentty UI, plus a
;; picker and cycle keys.  Each theme is a compact plist of ~12 colors; one
;; function (`agentty-colors-apply') paints every surface agentty cares about
;; from that plist: the editor default, region, current-line, gutter/line
;; numbers, fringe, modeline, cursor, the Zed tab faces, the Explorer, and
;; syntax (font-lock) so code reads coherently on any palette.
;;
;; It does NOT touch the user's global custom theme machinery — it only sets
;; agentty's own faces + `default', and remembers the pre-agentty values so
;; `agentty-colors-restore' puts everything back.
;;
;;   M-x agentty-theme-pick        choose from the list (completing-read)
;;   C-c a T                       pick
;;   C-c a ]                       next theme
;;   C-c a [                       previous theme
;;
;; Set a default with `(setq agentty-color-theme 'tokyo-night)' before the mode
;; turns on, or just cycle in-session.

;;; Code:

(require 'cl-lib)
(require 'tab-line nil t)
(require 'hl-line nil t)
(require 'paren nil t)
(require 'display-line-numbers nil t)

(defgroup agentty-colors nil
  "Color themes for agentty-mode."
  :group 'agentty :prefix "agentty-color")

;;;; palette --------------------------------------------------------------------
;; Each theme plist keys (all "#rrggbb"):
;;   :bg      editor background          :fg      default foreground
;;   :bg-alt  panels / inactive strips   :fg-dim  comments / shadow
;;   :sel     region background          :line    current-line background
;;   :accent  cursor / active tab hint / prompts / primary syntax
;;   :kw :str :fn :num :type :const      syntax hues (fall back to accent/fg)
;;   :warn :err :ok                      status hues
;;   :light   non-nil => light background (affects contrast math)

(defconst agentty-colors-themes
  '(;; ── dark ────────────────────────────────────────────────────────────────
    (tokyo-night
     :name "Tokyo Night" :bg "#1a1b26" :bg-alt "#16161e" :fg "#c0caf5"
     :fg-dim "#565f89" :sel "#283457" :line "#1e2030" :accent "#7aa2f7"
     :kw "#bb9af7" :str "#9ece6a" :fn "#7aa2f7" :num "#ff9e64" :type "#2ac3de"
     :const "#ff9e64" :warn "#e0af68" :err "#f7768e" :ok "#9ece6a")
    (tokyo-storm
     :name "Tokyo Storm" :bg "#24283b" :bg-alt "#1f2335" :fg "#c0caf5"
     :fg-dim "#565f89" :sel "#2e3c64" :line "#292e42" :accent "#7aa2f7"
     :kw "#bb9af7" :str "#9ece6a" :fn "#7aa2f7" :num "#ff9e64" :type "#2ac3de"
     :const "#ff9e64" :warn "#e0af68" :err "#f7768e" :ok "#9ece6a")
    (catppuccin-mocha
     :name "Catppuccin Mocha" :bg "#1e1e2e" :bg-alt "#181825" :fg "#cdd6f4"
     :fg-dim "#6c7086" :sel "#313244" :line "#292c3c" :accent "#89b4fa"
     :kw "#cba6f7" :str "#a6e3a1" :fn "#89b4fa" :num "#fab387" :type "#f9e2af"
     :const "#fab387" :warn "#f9e2af" :err "#f38ba8" :ok "#a6e3a1")
    (catppuccin-macchiato
     :name "Catppuccin Macchiato" :bg "#24273a" :bg-alt "#1e2030" :fg "#cad3f5"
     :fg-dim "#6e738d" :sel "#363a4f" :line "#2a2e42" :accent "#8aadf4"
     :kw "#c6a0f6" :str "#a6da95" :fn "#8aadf4" :num "#f5a97f" :type "#eed49f"
     :const "#f5a97f" :warn "#eed49f" :err "#ed8796" :ok "#a6da95")
    (gruvbox-dark
     :name "Gruvbox Dark" :bg "#282828" :bg-alt "#1d2021" :fg "#ebdbb2"
     :fg-dim "#928374" :sel "#3c3836" :line "#32302f" :accent "#83a598"
     :kw "#fb4934" :str "#b8bb26" :fn "#8ec07c" :num "#d3869b" :type "#fabd2f"
     :const "#d3869b" :warn "#fabd2f" :err "#fb4934" :ok "#b8bb26")
    (everforest-dark
     :name "Everforest Dark" :bg "#2d353b" :bg-alt "#272e33" :fg "#d3c6aa"
     :fg-dim "#859289" :sel "#3d484d" :line "#343f44" :accent "#a7c080"
     :kw "#e67e80" :str "#a7c080" :fn "#83c092" :num "#d699b6" :type "#dbbc7f"
     :const "#d699b6" :warn "#dbbc7f" :err "#e67e80" :ok "#a7c080")
    (nord
     :name "Nord" :bg "#2e3440" :bg-alt "#272c36" :fg "#d8dee9"
     :fg-dim "#616e88" :sel "#3b4252" :line "#333a47" :accent "#88c0d0"
     :kw "#81a1c1" :str "#a3be8c" :fn "#88c0d0" :num "#b48ead" :type "#8fbcbb"
     :const "#b48ead" :warn "#ebcb8b" :err "#bf616a" :ok "#a3be8c")
    (dracula
     :name "Dracula" :bg "#282a36" :bg-alt "#21222c" :fg "#f8f8f2"
     :fg-dim "#6272a4" :sel "#44475a" :line "#2b2e3b" :accent "#bd93f9"
     :kw "#ff79c6" :str "#f1fa8c" :fn "#50fa7b" :num "#bd93f9" :type "#8be9fd"
     :const "#bd93f9" :warn "#ffb86c" :err "#ff5555" :ok "#50fa7b")
    (one-dark
     :name "One Dark" :bg "#282c34" :bg-alt "#21252b" :fg "#abb2bf"
     :fg-dim "#5c6370" :sel "#3e4451" :line "#2c313a" :accent "#61afef"
     :kw "#c678dd" :str "#98c379" :fn "#61afef" :num "#d19a66" :type "#e5c07b"
     :const "#d19a66" :warn "#e5c07b" :err "#e06c75" :ok "#98c379")
    (kanagawa
     :name "Kanagawa" :bg "#1f1f28" :bg-alt "#16161d" :fg "#dcd7ba"
     :fg-dim "#727169" :sel "#2d4f67" :line "#223249" :accent "#7e9cd8"
     :kw "#957fb8" :str "#98bb6c" :fn "#7e9cd8" :num "#ffa066" :type "#7aa89f"
     :const "#ffa066" :warn "#e6c384" :err "#e82424" :ok "#98bb6c")
    (rose-pine
     :name "Rosé Pine" :bg "#191724" :bg-alt "#1f1d2e" :fg "#e0def4"
     :fg-dim "#6e6a86" :sel "#2a283e" :line "#21202e" :accent "#c4a7e7"
     :kw "#31748f" :str "#f6c177" :fn "#ebbcba" :num "#eb6f92" :type "#9ccfd8"
     :const "#eb6f92" :warn "#f6c177" :err "#eb6f92" :ok "#9ccfd8")
    (nightfox
     :name "Nightfox" :bg "#192330" :bg-alt "#131a24" :fg "#cdcecf"
     :fg-dim "#71839b" :sel "#2b3b51" :line "#212e3f" :accent "#719cd6"
     :kw "#9d79d6" :str "#81b29a" :fn "#719cd6" :num "#f4a261" :type "#dbc074"
     :const "#f4a261" :warn "#dbc074" :err "#c94f6d" :ok "#81b29a")
    (material-ocean
     :name "Material Ocean" :bg "#0f111a" :bg-alt "#090b10" :fg "#a6accd"
     :fg-dim "#4b526d" :sel "#1f2233" :line "#161b28" :accent "#82aaff"
     :kw "#c792ea" :str "#c3e88d" :fn "#82aaff" :num "#f78c6c" :type "#ffcb6b"
     :const "#f78c6c" :warn "#ffcb6b" :err "#f07178" :ok "#c3e88d")
    (palenight
     :name "Palenight" :bg "#292d3e" :bg-alt "#22252e" :fg "#bfc7d5"
     :fg-dim "#676e95" :sel "#3a3f58" :line "#2f3347" :accent "#82aaff"
     :kw "#c792ea" :str "#c3e88d" :fn "#82aaff" :num "#f78c6c" :type "#ffcb6b"
     :const "#f78c6c" :warn "#ffcb6b" :err "#f07178" :ok "#c3e88d")
    (solarized-dark
     :name "Solarized Dark" :bg "#002b36" :bg-alt "#00252e" :fg "#93a1a1"
     :fg-dim "#586e75" :sel "#073642" :line "#04303b" :accent "#268bd2"
     :kw "#859900" :str "#2aa198" :fn "#268bd2" :num "#d33682" :type "#b58900"
     :const "#cb4b16" :warn "#b58900" :err "#dc322f" :ok "#859900")
    (monokai-pro
     :name "Monokai Pro" :bg "#2d2a2e" :bg-alt "#221f22" :fg "#fcfcfa"
     :fg-dim "#727072" :sel "#403e41" :line "#353236" :accent "#ffd866"
     :kw "#ff6188" :str "#ffd866" :fn "#a9dc76" :num "#ab9df2" :type "#78dce8"
     :const "#ab9df2" :warn "#fc9867" :err "#ff6188" :ok "#a9dc76")
    (ayu-dark
     :name "Ayu Dark" :bg "#0b0e14" :bg-alt "#0d1017" :fg "#bfbdb6"
     :fg-dim "#565b66" :sel "#1c212b" :line "#131721" :accent "#e6b450"
     :kw "#ff8f40" :str "#aad94c" :fn "#ffb454" :num "#d2a6ff" :type "#59c2ff"
     :const "#d2a6ff" :warn "#e6b450" :err "#f26d78" :ok "#aad94c")
    (oxocarbon
     :name "Oxocarbon" :bg "#161616" :bg-alt "#0d0d0d" :fg "#f2f4f8"
     :fg-dim "#525252" :sel "#262626" :line "#1e1e1e" :accent "#78a9ff"
     :kw "#ff7eb6" :str "#42be65" :fn "#82cfff" :num "#3ddbd9" :type "#be95ff"
     :const "#3ddbd9" :warn "#ee5396" :err "#fa4d56" :ok "#42be65")
    (zenburn
     :name "Zenburn" :bg "#3f3f3f" :bg-alt "#383838" :fg "#dcdccc"
     :fg-dim "#7f9f7f" :sel "#4f4f4f" :line "#494949" :accent "#8cd0d3"
     :kw "#f0dfaf" :str "#cc9393" :fn "#93e0e3" :num "#dca3a3" :type "#dfaf8f"
     :const "#dca3a3" :warn "#e3ceab" :err "#e37170" :ok "#7f9f7f")
    (github-dark
     :name "GitHub Dark" :bg "#0d1117" :bg-alt "#010409" :fg "#c9d1d9"
     :fg-dim "#484f58" :sel "#1f2937" :line "#161b22" :accent "#58a6ff"
     :kw "#ff7b72" :str "#a5d6ff" :fn "#d2a8ff" :num "#79c0ff" :type "#ffa657"
     :const "#79c0ff" :warn "#d29922" :err "#f85149" :ok "#3fb950")
    (nordic-aurora
     :name "Nordic Aurora" :bg "#242933" :bg-alt "#1e222a" :fg "#d8dee9"
     :fg-dim "#60728a" :sel "#39404f" :line "#2e3440" :accent "#b48ead"
     :kw "#81a1c1" :str "#a3be8c" :fn "#88c0d0" :num "#d08770" :type "#8fbcbb"
     :const "#d08770" :warn "#ebcb8b" :err "#bf616a" :ok "#a3be8c")
    (carbonfox
     :name "Carbonfox" :bg "#161616" :bg-alt "#0c0c0c" :fg "#f2f4f8"
     :fg-dim "#6b6b6b" :sel "#2a2a2a" :line "#1e1e1e" :accent "#78a9ff"
     :kw "#ee5396" :str "#25be6a" :fn "#08bdba" :num "#33b1ff" :type "#be95ff"
     :const "#33b1ff" :warn "#08bdba" :err "#ee5396" :ok "#25be6a")
    (matrix
     :name "Matrix" :bg "#0b0f0b" :bg-alt "#060906" :fg "#9fe89f"
     :fg-dim "#2f5f2f" :sel "#123212" :line "#0f160f" :accent "#39ff14"
     :kw "#39ff14" :str "#7fffd4" :fn "#66ff66" :num "#adff2f" :type "#00fa9a"
     :const "#adff2f" :warn "#eaff00" :err "#ff3131" :ok "#39ff14")
    (synthwave
     :name "Synthwave '84" :bg "#241b2f" :bg-alt "#1a1226" :fg "#f5eefb"
     :fg-dim "#7c6f9c" :sel "#39304f" :line "#2a2140" :accent "#ff7edb"
     :kw "#fede5d" :str "#72f1b8" :fn "#36f9f6" :num "#ff8b39" :type "#fe4450"
     :const "#ff8b39" :warn "#fede5d" :err "#fe4450" :ok "#72f1b8")
    (cyberpunk
     :name "Cyberpunk" :bg "#0a0a12" :bg-alt "#05050a" :fg "#f0f0ff"
     :fg-dim "#4a4a6a" :sel "#1a1a3a" :line "#12121f" :accent "#00e5ff"
     :kw "#ff003c" :str "#f6ff00" :fn "#00e5ff" :num "#ff8a00" :type "#c400ff"
     :const "#ff8a00" :warn "#f6ff00" :err "#ff003c" :ok "#00ff9f")
    (deep-space
     :name "Deep Space" :bg "#0c0e1a" :bg-alt "#070812" :fg "#c8cde0"
     :fg-dim "#3f4666" :sel "#1a1f3a" :line "#12152a" :accent "#6c8cff"
     :kw "#b48cff" :str "#69d2b0" :fn "#6c8cff" :num "#ffab6c" :type "#5cc8ff"
     :const "#ffab6c" :warn "#ffd166" :err "#ff6b8a" :ok "#69d2b0")
    (coffee
     :name "Coffee" :bg "#26211d" :bg-alt "#1e1a17" :fg "#e6d5c3"
     :fg-dim "#8a7663" :sel "#3a3128" :line "#2f2823" :accent "#d9a066"
     :kw "#c97c5d" :str "#a3b86c" :fn "#d9a066" :num "#e0b080" :type "#c9b070"
     :const "#e0b080" :warn "#e0b080" :err "#cc6b5a" :ok "#a3b86c")
    ;; ── light ────────────────────────────────────────────────────────────────
    (catppuccin-latte
     :name "Catppuccin Latte" :light t :bg "#eff1f5" :bg-alt "#e6e9ef" :fg "#4c4f69"
     :fg-dim "#8c8fa1" :sel "#dce0e8" :line "#e6e9ef" :accent "#1e66f5"
     :kw "#8839ef" :str "#40a02b" :fn "#1e66f5" :num "#fe640b" :type "#df8e1d"
     :const "#fe640b" :warn "#df8e1d" :err "#d20f39" :ok "#40a02b")
    (github-light
     :name "GitHub Light" :light t :bg "#ffffff" :bg-alt "#f6f8fa" :fg "#24292f"
     :fg-dim "#8c959f" :sel "#dbeafe" :line "#f6f8fa" :accent "#0969da"
     :kw "#cf222e" :str "#0a3069" :fn "#8250df" :num "#0550ae" :type "#953800"
     :const "#0550ae" :warn "#9a6700" :err "#cf222e" :ok "#1a7f37")
    (solarized-light
     :name "Solarized Light" :light t :bg "#fdf6e3" :bg-alt "#eee8d5" :fg "#657b83"
     :fg-dim "#93a1a1" :sel "#eee8d5" :line "#f2ead3" :accent "#268bd2"
     :kw "#859900" :str "#2aa198" :fn "#268bd2" :num "#d33682" :type "#b58900"
     :const "#cb4b16" :warn "#b58900" :err "#dc322f" :ok "#859900")
    (rose-pine-dawn
     :name "Rosé Pine Dawn" :light t :bg "#faf4ed" :bg-alt "#fffaf3" :fg "#575279"
     :fg-dim "#9893a5" :sel "#dfdad9" :line "#f2e9e1" :accent "#907aa9"
     :kw "#286983" :str "#ea9d34" :fn "#d7827e" :num "#b4637a" :type "#56949f"
     :const "#b4637a" :warn "#ea9d34" :err "#b4637a" :ok "#56949f"))
  "The agentty color-theme palette.  Alist of (SYMBOL . plist).")

(defcustom agentty-color-theme 'tokyo-night
  "The active agentty color theme (a symbol keying `agentty-colors-themes').
nil means don't apply any color theme (inherit the user's palette)."
  :type (cons 'choice
              (cons '(const :tag "None (inherit)" nil)
                    (mapcar (lambda (e)
                              (list 'const :tag (or (plist-get (cdr e) :name)
                                                    (symbol-name (car e)))
                                    (car e)))
                            agentty-colors-themes)))
  :group 'agentty-colors)

(defcustom agentty-colors-theme-agentty-pane t
  "When non-nil, also tint the agentty grid pane's default face to the theme.
The agentty TUI paints its own colors, but its EMPTY cells / background use
the buffer `default', so tinting keeps the dock consistent with the theme."
  :type 'boolean :group 'agentty-colors)

;;;; apply ----------------------------------------------------------------------

(defvar agentty-colors--saved nil
  "Alist of (FACE . SPEC-PLIST) captured before the first apply, for restore.")

(defun agentty-colors--get (sym)
  "Return the plist for theme SYM, or nil."
  (cdr (assq sym agentty-colors-themes)))

(defun agentty-colors--capture (faces)
  "Snapshot the :foreground/:background of FACES once, for restore.
Faces not yet defined (their library unloaded) are skipped; `--set' likewise
no-ops on them, so apply/restore stay balanced."
  (unless agentty-colors--saved
    (setq agentty-colors--saved
          (cons (cons 'default--height (face-attribute 'default :height nil t))
                (delq nil
                      (mapcar
                       (lambda (f)
                         (when (facep f)
                           (cons f (list :foreground (face-attribute f :foreground nil t)
                                         :background (face-attribute f :background nil t)))))
                       faces))))))

(defun agentty-colors--set (face &rest props)
  "Set FACE attributes PROPS, ignoring errors if FACE is absent."
  (when (facep face)
    (apply #'set-face-attribute face nil props)))

(defconst agentty-colors--managed-faces
  '(default region hl-line fringe line-number line-number-current-line
    cursor mode-line mode-line-inactive mode-line-buffer-id
    tab-line tab-line-tab tab-line-tab-current tab-line-tab-inactive
    tab-line-highlight minibuffer-prompt link isearch lazy-highlight
    show-paren-match show-paren-mismatch vertical-border window-divider success
    font-lock-keyword-face font-lock-string-face font-lock-comment-face
    font-lock-comment-delimiter-face font-lock-function-name-face
    font-lock-variable-name-face font-lock-type-face font-lock-constant-face
    font-lock-builtin-face font-lock-number-face font-lock-doc-face
    font-lock-preprocessor-face font-lock-warning-face
    agentty-explorer-dir agentty-explorer-file)
  "Faces `agentty-colors-apply' repaints (and captures for restore).")

(defun agentty-colors-apply (&optional sym)
  "Paint the whole agentty UI with color theme SYM (default `agentty-color-theme').
Sets `default' and every surface face from the theme plist so the editor,
gutter, modeline, tabs, Explorer, and syntax read coherently.  Idempotent;
call again to switch themes.  With SYM nil / \\='none, restores."
  (interactive)
  (let* ((sym (or sym agentty-color-theme))
         (th  (and sym (agentty-colors--get sym))))
    (if (not th)
        (agentty-colors-restore)
      (agentty-colors--capture agentty-colors--managed-faces)
      (setq agentty-color-theme sym)
      (cl-flet ((c (k &optional fallback) (or (plist-get th k) fallback)))
      (let* ((bg (c :bg)) (fg (c :fg)) (bg-alt (c :bg-alt))
             (dim (c :fg-dim)) (sel (c :sel)) (line (c :line))
             (accent (c :accent))
             (kw (c :kw accent)) (str (c :str)) (fn (c :fn accent))
             (num (c :num accent)) (type (c :type)) (const (c :const num))
             (warn (c :warn)) (err (c :err)) (ok (c :ok str)))
        ;; core surfaces
        (agentty-colors--set 'default :background bg :foreground fg)
        (agentty-colors--set 'region :background sel :foreground 'unspecified :extend t)
        (agentty-colors--set 'hl-line :background line :extend t)
        (agentty-colors--set 'fringe :background bg :foreground dim)
        (agentty-colors--set 'cursor :background accent)
        (agentty-colors--set 'vertical-border :foreground bg-alt)
        (agentty-colors--set 'window-divider :foreground bg-alt)
        ;; gutter / line numbers
        (agentty-colors--set 'line-number :background bg :foreground dim)
        (agentty-colors--set 'line-number-current-line :background line
                             :foreground accent :weight 'semibold)
        ;; modeline
        (agentty-colors--set 'mode-line :background bg-alt :foreground fg :box nil)
        (agentty-colors--set 'mode-line-inactive :background bg-alt
                             :foreground dim :box nil)
        (agentty-colors--set 'mode-line-buffer-id :foreground accent :weight 'semibold)
        ;; tabs (Zed look): active merges with editor bg, rest recede
        (agentty-colors--set 'tab-line :background bg-alt :foreground dim :box nil)
        (agentty-colors--set 'tab-line-tab :background bg-alt :foreground dim
                             :box `(:line-width (6 . 3) :color ,bg-alt))
        (agentty-colors--set 'tab-line-tab-current :background bg :foreground fg
                             :weight 'semibold
                             :box `(:line-width (6 . 3) :color ,bg))
        (agentty-colors--set 'tab-line-tab-inactive :background bg-alt :foreground dim)
        (agentty-colors--set 'tab-line-highlight :background sel :foreground fg :box nil)
        ;; misc chrome
        (agentty-colors--set 'minibuffer-prompt :foreground accent :weight 'semibold)
        (agentty-colors--set 'link :foreground accent :underline t)
        (agentty-colors--set 'success :foreground ok :weight 'normal)
        (agentty-colors--set 'isearch :background accent :foreground bg)
        (agentty-colors--set 'lazy-highlight :background sel :foreground fg)
        (agentty-colors--set 'show-paren-match :background accent :foreground bg
                             :weight 'bold)
        (agentty-colors--set 'show-paren-mismatch :background err :foreground bg)
        ;; Explorer
        (agentty-colors--set 'agentty-explorer-dir :foreground accent :weight 'semibold)
        (agentty-colors--set 'agentty-explorer-file :foreground fg)
        ;; syntax
        (agentty-colors--set 'font-lock-keyword-face :foreground kw :weight 'normal)
        (agentty-colors--set 'font-lock-string-face :foreground str)
        (agentty-colors--set 'font-lock-comment-face :foreground dim :slant 'italic)
        (agentty-colors--set 'font-lock-comment-delimiter-face :foreground dim)
        (agentty-colors--set 'font-lock-doc-face :foreground dim :slant 'italic)
        (agentty-colors--set 'font-lock-function-name-face :foreground fn)
        (agentty-colors--set 'font-lock-variable-name-face :foreground fg)
        (agentty-colors--set 'font-lock-type-face :foreground (or type accent))
        (agentty-colors--set 'font-lock-constant-face :foreground const)
        (agentty-colors--set 'font-lock-builtin-face :foreground (or type accent))
        (agentty-colors--set 'font-lock-number-face :foreground num)
        (agentty-colors--set 'font-lock-preprocessor-face :foreground kw)
        (agentty-colors--set 'font-lock-warning-face :foreground warn :weight 'bold)
        ;; tell Emacs the frame's brightness so built-ins pick sane defaults
        (set-frame-parameter nil 'background-mode (if (c :light) 'light 'dark))))
      (when (called-interactively-p 'any)
        (message "agentty theme: %s" (or (plist-get th :name) sym))))
    sym))

(defun agentty-colors-restore ()
  "Restore the faces `agentty-colors-apply' changed to their pre-agentty values."
  (interactive)
  (when agentty-colors--saved
    (dolist (entry agentty-colors--saved)
      (pcase entry
        (`(default--height . ,h)
         (when (integerp h) (set-face-attribute 'default nil :height h)))
        (`(,face . ,spec)
         (when (facep face)
           (set-face-attribute face nil
                               :foreground (or (plist-get spec :foreground) 'unspecified)
                               :background (or (plist-get spec :background) 'unspecified))))))
    (setq agentty-colors--saved nil)))

;;;; switching ------------------------------------------------------------------

(defun agentty-colors--names ()
  "Alist of (DISPLAY-NAME . SYMBOL) for completion."
  (mapcar (lambda (e)
            (cons (or (plist-get (cdr e) :name) (symbol-name (car e))) (car e)))
          agentty-colors-themes))

;;;###autoload
(defun agentty-theme-pick (&optional name)
  "Pick an agentty color theme by NAME (completing-read) and apply it live."
  (interactive)
  (let* ((alist (agentty-colors--names))
         (name (or name (completing-read
                         "agentty theme: " (mapcar #'car alist) nil t)))
         (sym  (cdr (assoc name alist))))
    (when sym
      (agentty-colors-apply sym)
      (message "agentty theme: %s" name))))

(defun agentty-colors--cycle (step)
  "Switch to the theme STEP positions from the current one (wraps)."
  (let* ((syms (mapcar #'car agentty-colors-themes))
         (n    (length syms))
         (cur  (or (cl-position agentty-color-theme syms) 0))
         (next (nth (mod (+ cur step) n) syms)))
    (agentty-colors-apply next)
    (message "agentty theme: %s (%d/%d)"
             (or (plist-get (agentty-colors--get next) :name) next)
             (1+ (mod (+ cur step) n)) n)))

;;;###autoload
(defun agentty-theme-next ()
  "Cycle to the next agentty color theme."
  (interactive) (agentty-colors--cycle 1))

;;;###autoload
(defun agentty-theme-previous ()
  "Cycle to the previous agentty color theme."
  (interactive) (agentty-colors--cycle -1))

;;;###autoload
(defun agentty-theme-random ()
  "Jump to a random agentty color theme."
  (interactive)
  (let* ((syms (mapcar #'car agentty-colors-themes))
         (pick (nth (random (length syms)) syms)))
    (agentty-colors-apply pick)
    (message "agentty theme: %s" (or (plist-get (agentty-colors--get pick) :name) pick))))

(provide 'agentty-colors)
;;; agentty-colors.el ends here
