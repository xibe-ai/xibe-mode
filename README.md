# agentty-mode

A clean, **Zed-like IDE for Emacs**, built around
[agentty](https://github.com/1ay1/agentty) as the agent.

<p align="center">
  <a href="https://www.gnu.org/software/emacs/"><img alt="Emacs 29.1+" src="https://img.shields.io/badge/Emacs-29.1%2B-7F5AB6?logo=gnuemacs&logoColor=white"></a>
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/License-Apache--2.0-blue.svg"></a>
  <img alt="Pure Elisp" src="https://img.shields.io/badge/deps-zero%20packages-brightgreen">
  <img alt="Themes" src="https://img.shields.io/badge/themes-31-ff69b4">
  <a href="https://github.com/1ay1/agentty-mode/stargazers"><img alt="Stars" src="https://img.shields.io/github/stars/1ay1/agentty-mode?style=social"></a>
</p>

> **Your editor, your agent, one frame.** A three-dock IDE — file tree ·
> your buffers · a live [agentty](https://github.com/1ay1/agentty) coding
> agent — where the agent's edits *open in your editor as it works*.  Built on
> stock Emacs with **no external package dependencies**.

<p align="center">
  <img src="docs/demo.gif" alt="agentty-mode demo" width="100%">
</p>

> **New here?  Read the [GUIDE](docs/GUIDE.md)** — every panel, every key,
> the design decisions, configuration reference and troubleshooting.

Three docks, minimal chrome — Explorer · Editor · agentty:

- **Explorer** — a purpose-built file tree on the left: incremental
  expand/collapse, async git colors, file ops (`a`dd, `r`ename, `d`elete,
  `y`ank path), auto-refresh on disk changes.  Auto-reveals the current file.
- **Editor** — your normal Emacs buffers in the middle, with Zed-style tabs,
  hybrid line numbers, and a breadcrumb modeline.
- **agentty** — agentty's real TUI in a dock on the right, rendered natively
  from binary cell frames: real scrollback (finished turns freeze into
  history), native wheel scrolling, flicker-free streaming.  When the agent
  edits or reads a file it emits a private OSC that agentty-mode intercepts to
  **open that file in your editor** (follow-along).

Built almost entirely on **standard Emacs** (`project.el`, side windows, `tab-line`,
`completing-read`, `filenotify`, `vc-git`) with **no external package dependencies**.
The agentty dock renders through a **native grid module** — agentty paints cells
straight into an Emacs buffer, so there is no terminal-emulator dependency.

## Rendering

The agentty dock is driven by the native grid backend:

- Emacs owns the pty (`make-process`); a small dynamic module
  (`agentty-grid.so`) is a hot **decoder**.  Launched with
  `AGENTTY_HOST=emacs`, agentty emits **binary grid frames**
  (`maya::RenderBackend::Grid`) — an APC-wrapped stream of cell runs + a style
  table + scrollback **Commit** frames — instead of ANSI.  The module decodes
  each frame into row-patch ops; the Elisp side (`agentty-grid.el`) replays them
  into the buffer: finished turns freeze into **immutable scrollback history**,
  the live region is patched in place (flicker-free), and Emacs owns scrolling
  natively.  No terminal emulation, no ANSI encode/reparse round-trip, no
  `vterm` dependency.  Follow-along works here too (OSC 5379 is parsed out of
  the same stream).

The grid module is **required** — build it once (below) and it is picked up on
next launch.

### Building the grid module

```sh
cd /path/to/agentty-mode
make   # or: gcc -std=c11 -O2 -fPIC -shared -Wall src/agentty-grid.c -o agentty-grid.so
```

Needs `emacs-module.h` (ships with Emacs).  Once `agentty-grid.so` sits next to
the `.el` files, it is loaded on next launch.

## Requirements

- Emacs 29.1+ (built `--with-modules` for the native grid backend)
- A C compiler + `emacs-module.h`, to build `agentty-grid.so`

You do **not** need `agentty` on your `PATH` — agentty-mode installs and manages
its own pinned agentty binary (see below).

## The agentty binary is self-managed

agentty-mode is self-contained. On first use of the agentty dock it downloads its
own pinned agentty binary from agentty's GitHub releases, verifies it against the
release `SHA256SUMS`, makes it executable, and caches it under
`~/.emacs.d/agentty/bin/`. Nothing to install by hand, no `PATH` dependency.

- `M-x agentty-install-agentty` — install now (also offered automatically the
  first time you open the agent).
- `M-x agentty-update` — re-download after bumping `agentty-version`.
- `M-x agentty-which` — report which agentty binary will run.

Resolution order: an explicit `agentty-program` you set › the managed binary ›
`agentty` already on your `PATH`.

```elisp
(setq agentty-version "0.3.0")             ; pinned, reproducible
;; (setq agentty-program "/usr/bin/agentty") ; or point at your own
```

By default the agent launches from your project directory (its cwd) with
`--sandbox off -w /` — unsandboxed, whole-filesystem access boundary. Both are
overridable via `agentty-sandbox` and `agentty-boundary`.

## Install

**1. Get the code** (any one of):

```elisp
;; Emacs 30+ built-in package-vc
(use-package agentty
  :vc (:url "https://github.com/1ay1/agentty-mode" :rev :newest))
```

```sh
# or clone manually
git clone https://github.com/1ay1/agentty-mode ~/.emacs.d/agentty-mode
```
```elisp
(add-to-list 'load-path "~/.emacs.d/agentty-mode")
(require 'agentty)
```

**2. Build the native grid module** once (needs a C compiler + `emacs-module.h`,
which ships with Emacs):

```sh
cd ~/.emacs.d/agentty-mode
make   # or: gcc -std=c11 -O2 -fPIC -shared -Wall src/agentty-grid.c -o agentty-grid.so
```

**3. Turn it on:**

```elisp
(agentty-mode 1)          ; global; opens the Explorer + agentty on the project
```

Or open a specific project:

```elisp
(agentty "/path/to/project")
```

You do **not** need `agentty` on your `PATH` — agentty-mode downloads and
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
| `C-\`     | Toggle the agentty panel            |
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
(setq agentty-color-theme 'tokyo-night)  ; nil = inherit your own colors
```

## How the agent integration works

agentty-mode launches agentty on a pty with `AGENTTY_HOST=emacs`.  agentty
detects that host and:

- renders **binary grid frames** instead of ANSI (grid backend), and
- whenever a file tool completes, emits

```
OSC 5379 ; agentty;{"event":"file","kind":"edit","path":"…","line":N} ST
```

frame-safe (out-of-band with its TUI rendering).  Both backends parse that
OSC and open the named file at the given line in the editor area — so you
*watch* the agent work in your own buffers, ediff-style review and all your
normal Emacs tooling intact.

No glue library, no reimplementation of agentty in Elisp: the agent runs
itself, agentty-mode just wraps Emacs around it.

## Modules

| File                    | Responsibility                                  |
|-------------------------|-------------------------------------------------|
| `agentty.el`            | Entry point, `agentty-mode`, wiring             |
| `agentty-workspace.el`  | Project/workspace root (single source of truth) |
| `agentty-install.el`    | Downloads + verifies + manages agentty binary   |
| `agentty-layout.el`     | The 3-dock side-window engine + toggles         |
| `agentty-explorer.el`   | File-tree sidebar (incremental, async git)      |
| `agentty-agent.el`      | agentty dock: native grid backend + follow-along |
| `agentty-grid.el`       | Native grid renderer (drives `agentty-grid.so`) |
| `src/agentty-grid.c`    | Dynamic module: binary grid-frame decoder       |
| `agentty-search.el`     | Project-wide ripgrep search pane                |
| `agentty-nav.el`        | File finder, symbol jump, command palette       |
| `agentty-lines.el`      | Hybrid relative/absolute line numbers           |
| `agentty-keys.el`       | The Zed-style keymap (single owner)             |
| `agentty-theme.el`      | Tabs, block cursor, modeline, chrome polish     |
| `agentty-colors.el`     | 31 color themes + live switcher / cycle keys    |
| `test/agentty-grid-tests.el` | Grid replay fuzzer (reference-model diff)  |

Each module owns exactly one concern and `provide`s itself; nothing re-derives
another module's state.

### Repository layout

    agentty*.el         loadable package (kept at the root so package.el /
                        MELPA / vc installs find it on load-path)
    src/                C source for the native grid module
    test/               batch-Emacs test suite (make test)
    examples/           sample-init.el
    docs/               GUIDE.md and assets
    Makefile            make {module,compile,test,lint,clean,all}

## License

Apache-2.0
