# xibe-mode

> **Renamed:** this package was formerly **agentty-mode** (the agent
> agentty is now [xibe](https://xibe.ai)).  Existing configs keep working:
> `(require 'agentty)`, `M-x agentty`, `(agentty-mode 1)` and the old
> `agentty-*` options/faces remain as obsolete aliases (see `agentty.el`).

A clean, **Zed-like IDE for Emacs**, built around
[xibe](https://github.com/xibe-ai/xibe) as the agent.

<p align="center">
  <a href="https://www.gnu.org/software/emacs/"><img alt="Emacs 29.1+" src="https://img.shields.io/badge/Emacs-29.1%2B-7F5AB6?logo=gnuemacs&logoColor=white"></a>
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/License-Apache--2.0-blue.svg"></a>
  <img alt="Pure Elisp" src="https://img.shields.io/badge/deps-zero%20packages-brightgreen">
  <img alt="Themes" src="https://img.shields.io/badge/themes-31-ff69b4">
  <a href="https://github.com/xibe-ai/xibe-mode/stargazers"><img alt="Stars" src="https://img.shields.io/github/stars/xibe-ai/xibe-mode?style=social"></a>
</p>

> **Your editor, your agent, one frame.** A three-dock IDE — file tree ·
> your buffers · a live [xibe](https://github.com/xibe-ai/xibe) coding
> agent — where the agent's edits *open in your editor as it works*.  Built on
> stock Emacs with **no external package dependencies**.

<p align="center">
  <img src="docs/demo.gif" alt="xibe-mode demo" width="100%">
</p>

> **New here?  Read the [GUIDE](docs/GUIDE.md)** — every panel, every key,
> the design decisions, configuration reference and troubleshooting.

Three docks, minimal chrome — Explorer · Editor · xibe:

- **Explorer** — a purpose-built file tree on the left: incremental
  expand/collapse, async git colors, file ops (`a`dd, `r`ename, `d`elete,
  `y`ank path), auto-refresh on disk changes.  Auto-reveals the current file.
- **Editor** — your normal Emacs buffers in the middle, with Zed-style tabs,
  hybrid line numbers, and a breadcrumb modeline.
- **xibe** — xibe's real TUI in a dock on the right, rendered natively
  from binary cell frames: real scrollback (finished turns freeze into
  history), native wheel scrolling, flicker-free streaming.  When the agent
  edits or reads a file it emits a private OSC that xibe-mode intercepts to
  **open that file in your editor** (follow-along).

Built almost entirely on **standard Emacs** (`project.el`, side windows, `tab-line`,
`completing-read`, `filenotify`, `vc-git`) with **no external package dependencies**.
The xibe dock renders through a **native grid module** — xibe paints cells
straight into an Emacs buffer, so there is no terminal-emulator dependency.

## Rendering

The xibe dock is driven by the native grid backend:

- Emacs owns the pty (`make-process`); a small dynamic module
  (`xibe-grid.so`) is a hot **decoder**.  Launched with
  `XIBE_HOST=emacs`, xibe emits **binary grid frames**
  (`maya::RenderBackend::Grid`) — an APC-wrapped stream of cell runs + a style
  table + scrollback **Commit** frames — instead of ANSI.  The module decodes
  each frame into row-patch ops; the Elisp side (`xibe-grid.el`) replays them
  into the buffer: finished turns freeze into **immutable scrollback history**,
  the live region is patched in place (flicker-free), and Emacs owns scrolling
  natively.  No terminal emulation, no ANSI encode/reparse round-trip, no
  `vterm` dependency.  Follow-along works here too (OSC 5379 is parsed out of
  the same stream).

The grid module is **required** — build it once (below) and it is picked up on
next launch.

### Building the grid module

```sh
cd /path/to/xibe-mode
make   # or: gcc -std=c11 -O2 -fPIC -shared -Wall src/xibe-grid.c -o xibe-grid.so
```

Needs `emacs-module.h` (ships with Emacs).  Once `xibe-grid.so` sits next to
the `.el` files, it is loaded on next launch.

## Requirements

- Emacs 29.1+ (built `--with-modules` for the native grid backend)
- A C compiler + `emacs-module.h`, to build `xibe-grid.so`

You do **not** need `xibe` on your `PATH` — xibe-mode installs and manages
its own pinned xibe binary (see below).

## The xibe binary is self-managed

xibe-mode is self-contained. On first use of the xibe dock it downloads its
own pinned xibe binary from xibe's GitHub releases, verifies it against the
release `SHA256SUMS`, makes it executable, and caches it under
`~/.emacs.d/xibe/bin/`. Nothing to install by hand, no `PATH` dependency.

- `M-x xibe-install-binary` — install now (also offered automatically the
  first time you open the agent).
- `M-x xibe-update` — re-download after bumping `xibe-version`.
- `M-x xibe-which` — report which xibe binary will run.

Resolution order: an explicit `xibe-program` you set › the managed binary ›
`xibe` already on your `PATH` › `agentty` on your `PATH` (installs from
before the rename).

```elisp
(setq xibe-version "0.3.0")             ; pinned, reproducible
;; (setq xibe-program "/usr/bin/xibe") ; or point at your own
```

By default the agent launches from your project directory (its cwd) with
`--sandbox off -w /` — unsandboxed, whole-filesystem access boundary. Both are
overridable via `xibe-sandbox` and `xibe-boundary`.

## Install

**1. Get the code** (any one of):

```elisp
;; Emacs 30+ built-in package-vc
(use-package xibe
  :vc (:url "https://github.com/xibe-ai/xibe-mode" :rev :newest))
```

```sh
# or clone manually
git clone https://github.com/xibe-ai/xibe-mode ~/.emacs.d/xibe-mode
```
```elisp
(add-to-list 'load-path "~/.emacs.d/xibe-mode")
(require 'xibe)
```

**2. Build the native grid module** once (needs a C compiler + `emacs-module.h`,
which ships with Emacs):

```sh
cd ~/.emacs.d/xibe-mode
make   # or: gcc -std=c11 -O2 -fPIC -shared -Wall src/xibe-grid.c -o xibe-grid.so
```

**3. Turn it on:**

```elisp
(xibe-mode 1)          ; global; opens the Explorer + xibe on the project
```

Or open a specific project:

```elisp
(xibe "/path/to/project")
```

You do **not** need `xibe` on your `PATH` — xibe-mode downloads and
manages its own pinned binary on first use.

## Keys (Zed-like)

| Key       | Action                              |
|-----------|-------------------------------------|
| `C-p`     | Find file (recent first)            |
| `C-S-p`   | Command palette                     |
| `C-S-f`   | Search project (ripgrep)            |
| `C-S-o`   | Go to symbol                        |
| `C-S-b`   | Switch buffer (workspace-scoped)    |
| `C-b`     | Toggle Explorer                     |
| `C-\`     | Toggle the xibe panel            |
| `C-S-e`   | Reveal current file in Explorer     |
| `C-c a l` | Hybrid ↔ absolute line numbers      |
| `C-c a s` | Send region to the agent            |
| `C-c a d` | Send current definition             |
| `C-c a f` | Reference the current file          |
| `C-c a r` | Restart the agent               |

In the Explorer: `RET`/click open/toggle, `TAB` fold, `a`/`A` new file/dir,
`r` rename, `d` delete, `y` copy path, `u` parent, `c` collapse all, `g`
refresh, `q` hide.  Full tables in the [GUIDE](docs/GUIDE.md).

## Themes

**31 built-in color themes** paint the *whole* UI — editor, gutter, modeline,
tabs, Explorer, and syntax — from one cohesive palette each.  Switch live:

| Key | Action |
|-----|--------|
| `C-c a T` | Pick a theme (completing-read) |
| `C-c a ]` / `C-c a [` | Next / previous |
| `C-c a R` | Random |

Tokyo Night · Catppuccin (Mocha/Macchiato/Latte) · Gruvbox · Nord · Dracula ·
Kanagawa · Rosé Pine (+ Dawn) · Everforest · One Dark · Nightfox · Material
Ocean · Palenight · Solarized · Monokai Pro · Ayu · Oxocarbon · Zenburn ·
GitHub (Dark/Light) · Carbonfox · **Matrix** · **Synthwave '84** · **Cyberpunk**
· Deep Space · Coffee — and more.

```elisp
(setq xibe-color-theme 'tokyo-night)  ; nil = inherit your own colors
```

## How the agent integration works

xibe-mode launches xibe on a pty with `XIBE_HOST=emacs`.  xibe
detects that host and:

- renders **binary grid frames** instead of ANSI (grid backend), and
- whenever a file tool completes, emits

```
OSC 5379 ; xibe;{"event":"file","kind":"edit","path":"…","line":N} ST
```

frame-safe (out-of-band with its TUI rendering).  Both backends parse that
OSC and open the named file at the given line in the editor area — so you
*watch* the agent work in your own buffers, ediff-style review and all your
normal Emacs tooling intact.

No glue library, no reimplementation of xibe in Elisp: the agent runs
itself, xibe-mode just wraps Emacs around it.

## Modules

| File                      | Responsibility                                  |
|---------------------------|-------------------------------------------------|
| `xibe.el`                 | Entry point, `xibe-mode`, wiring                |
| `xibe-workspace.el`       | Project/workspace root (single source of truth) |
| `xibe-install.el`         | Downloads + verifies + manages xibe binary      |
| `xibe-layout.el`          | The 3-dock side-window engine + toggles         |
| `xibe-explorer.el`        | File-tree sidebar (incremental, async git)      |
| `xibe-agent.el`           | xibe dock: native grid backend + follow-along   |
| `xibe-grid.el`            | Native grid renderer (drives `xibe-grid.so`)    |
| `src/xibe-grid.c`         | Dynamic module: binary grid-frame decoder       |
| `xibe-search.el`          | Project-wide ripgrep search pane                |
| `xibe-nav.el`             | File finder, symbol jump, command palette       |
| `xibe-lines.el`           | Hybrid relative/absolute line numbers           |
| `xibe-keys.el`            | The Zed-style keymap (single owner)             |
| `xibe-theme.el`           | Tabs, block cursor, modeline, chrome polish     |
| `xibe-colors.el`          | 31 color themes + live switcher / cycle keys    |
| `agentty.el`              | Backward compat: obsolete `agentty-*` aliases   |
| `test/xibe-grid-tests.el` | Grid replay fuzzer (reference-model diff)       |

Each module owns exactly one concern and `provide`s itself; nothing re-derives
another module's state.

### Repository layout

    xibe*.el            loadable package (kept at the root so package.el /
                        MELPA / vc installs find it on load-path)
    agentty.el          compat shim for the old agentty-mode names
    src/                C source for the native grid module
    test/               batch-Emacs test suite (make test)
    examples/           sample-init.el
    docs/               GUIDE.md and assets
    Makefile            make {module,compile,test,lint,clean,all}

## License

Apache-2.0
