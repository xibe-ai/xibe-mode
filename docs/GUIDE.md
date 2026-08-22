# agentty-mode Guide

Everything you need to *use agentty-mode well* — the layout, every panel,
every key, and the design decisions that make it fast.

## The layout

```
┌───────────┬──────────────────────┬─────────────────┐
│ Explorer  │        Editor        │     agentty     │
│ file tree │     your buffers     │   agent panel   │
└───────────┴──────────────────────┴─────────────────┘
```

Enable with `(agentty-mode 1)` (or `M-x agentty`).  Both docks are side
windows: your editor buffers never open inside them.

## Keys at a glance

| Key       | Action                                        |
|-----------|-----------------------------------------------|
| `C-p`     | Find file (recent files first)                |
| `C-S-p`   | Command palette                               |
| `C-S-f`   | Search project (ripgrep)                      |
| `C-S-o`   | Go to symbol in buffer                        |
| `C-S-b`   | Switch buffer (workspace-scoped)              |
| `C-b`     | Toggle Explorer                               |
| `C-\`     | Toggle agent panel                            |
| `C-S-e`   | Reveal current file in Explorer               |
| `C-c a l` | Toggle hybrid/absolute line numbers           |
| `C-c a T` | Pick a color theme (completing-read)          |
| `C-c a ]` | Next color theme                              |
| `C-c a [` | Previous color theme                          |
| `C-c a R` | Random color theme                            |
| `C-c a s` | Send region to the agent                      |
| `C-c a d` | Send current defun to the agent               |
| `C-c a f` | Reference current file in the agent           |
| `C-c a r` | Restart the agent                             |
| `C-c o`   | Open another workspace                        |

## The agent panel

The panel runs **agentty's real TUI** — not a chat box.  agentty renders
into a binary cell grid that a small C module decodes straight into the
buffer: no ANSI re-parsing, no terminal emulator in the middle.

What you get:

- **Real scrollback.**  Finished turns freeze into immutable history;
  wheel up and read while the stream continues below.  Scroll to the
  bottom to re-attach — the composer pins itself flush to the bottom
  edge.
- **Native scrolling.**  The wheel, the scrollbar, `S-PgUp`/`S-PgDn`,
  `S-Home`/`S-End` all scroll Emacs.  Everything else — including
  `S-Tab`, `C-arrows`, `F`-keys — goes to agentty with correct terminal
  encodings.
- **No overscroll.**  Neither past the top nor past the bottom; the
  bottom edge is clamped before redisplay paints, like the top edge.
- **Full-rate animation.**  Spinners/reveal effects run at agentty's
  33 ms tick; frames are applied atomically, so nothing flickers.

Panel keys: everything types into agentty except the scroll keys above,
`C-x o` (leave the panel), `C-x b`, and `C-x C-x` (send a literal
`C-x`).

### Follow-along

When the agent reads or edits a file, agentty emits a private escape
code; agentty-mode opens that file in the editor.  Disable with
`(setq agentty-follow-along nil)`.

## The Explorer

A purpose-built tree (not dired, not treemacs):

| Key         | Action                                    |
|-------------|-------------------------------------------|
| `RET`/click | Open file / toggle directory              |
| `TAB`       | Toggle directory                          |
| `a` / `A`   | New file / new directory (at point)       |
| `r` / `d`   | Rename / delete (to trash)                |
| `y`         | Copy workspace-relative path              |
| `u`         | Jump to parent                            |
| `c`         | Collapse all                              |
| `g`         | Refresh                                   |
| `j/k/n/p`   | Move                                      |
| `q`         | Hide the dock                             |

Notes on behavior:

- Expanding/collapsing splices only that subtree — point and scroll
  never move.
- Git status is asynchronous: the tree paints instantly, colors arrive
  when git answers (yellow = modified, green = untracked; directories
  inherit the strongest child state).
- The tree watches expanded directories and refreshes itself when files
  change on disk (debounced, position-preserving).

## Project search (`C-S-f`)

Asynchronous ripgrep with results grouped by file:

- `n` / `p` move between hits, `RET`/click jumps to file:line:col.
- `g` reruns the query, `q` closes.
- With an active region, `C-S-f` pre-fills it as the query.

## Line numbers (`agentty-lines-mode`)

Hybrid numbers, the vim/Zed trick:

- The **current line** shows its absolute number, bold.
- **Every other line** shows its distance from point.
- So the gutter literally displays the argument for a jump: see `7`,
  type `C-u 7 C-n` (or use `M-x agentty-goto-line-hybrid`).

Only `prog-mode`/`conf-mode` buffers get numbers — text, org, docks and
terminals stay clean.  `C-c a l` flips hybrid ↔ absolute per buffer;
`(setq agentty-lines-relative nil)` makes absolute the default.

## Appearance

Applied by `agentty-theme-apply` when the mode starts; everything is
restored when it turns off:

- Zed-flat **tabs** derived from your active theme — the current tab
  merges with the editor background, modified files carry `●`.
- Solid **block cursor**, no blink (`agentty-block-cursor`).
- Compact **modeline**: `● path › to › file  branch  ln:col  mode`.
- Hairline window dividers, slim fringes, pixel-precision scrolling.

## Workspaces

The workspace root is detected from the current project
(`project.el` / git).  `C-c o` opens a different workspace — the
Explorer, finder, search, and the agent all re-scope to it.

## Configuration reference

```elisp
;; Panels
(setq agentty-explorer-side 'left     ; or 'right
      agentty-explorer-width 30
      agentty-side 'right
      agentty-width 74)

;; Agent
(setq agentty-program "~/projects/agentty/build/agentty" ; explicit binary
      agentty-follow-along t
      agentty-sandbox nil            ; e.g. "off"
      agentty-args '())

;; Looks
(setq agentty-tabs t
      agentty-minimal-modeline t
      agentty-block-cursor t
      agentty-color-theme 'tokyo-night    ; one of 31 (nil = inherit yours)
      agentty-ui-font-scale 0.9          ; whole UI font size (1.0 = off)
      agentty-lines-relative t
      agentty-editor-truncate-lines t   ; no line wrap in editor buffers
      agentty-editor-text-scale 0)      ; EXTRA editor-only step on top of UI scale

;; 31 built-in color themes cover the whole UI (editor, gutter, modeline, tabs,
;; Explorer, syntax).  Switch live with C-c a ] / [ (cycle), C-c a T (pick),
;; C-c a R (random) — or M-x agentty-theme-pick.  A few of them:
;;   tokyo-night  catppuccin-mocha  gruvbox-dark  nord  dracula  kanagawa
;;   rose-pine  everforest-dark  ayu-dark  oxocarbon  synthwave  cyberpunk
;;   matrix  monokai-pro  github-dark  … plus light: catppuccin-latte,
;;   github-light, solarized-light, rose-pine-dawn.

;; Search
(setq agentty-search-rg-args '("--smart-case" "--hidden" "--glob" "!.git/"))
```

## Performance notes (what makes it fast)

- The grid module decodes agentty's frames in C; Elisp replay costs
  ~0.1 ms per frame.
- Frames coalesce on a 16 ms clock — one buffer update + one redisplay
  per ~60 Hz tick regardless of PTY chunk rate.
- The panel buffer disables bidi scanning and font-lock (faces come
  from the wire), and replay batches raise the GC threshold so
  collections land between frames.
- Scroll gestures always win: a replay never moves a window the user is
  scrolling; the tail re-attaches through a heartbeat, so no state can
  wedge.

## Troubleshooting

| Symptom | Check |
|---|---|
| Panel is black | `M-x agentty-which` — is the binary current?  `M-x agentty-grid-stats` — are chunks arriving? |
| Wheel scroll feels off | You're on an old build — update; scrolling is native now. |
| No git colors in tree | Is the workspace a git repo?  Colors arrive async, give it a beat. |
| No search | `rg` must be on PATH. |
| Module missing | `make` (or `gcc -std=c11 -O2 -fPIC -shared -Wall src/agentty-grid.c -o agentty-grid.so`) |
