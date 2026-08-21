# agentty-mode

A clean, **Zed-like IDE for Emacs**, built around
[agentty](https://github.com/1ay1/agentty) as the agent.

> **New here?  Read the [GUIDE](GUIDE.md)** — every panel, every key,
> the design decisions, configuration reference and troubleshooting.

Three docks, minimal chrome:

```
┌───────────┬──────────────────────┬─────────────────┐
│ Explorer  │        Editor        │      agentty     │
│ file tree │      your buffers    │   agentty TUI    │
└───────────┴──────────────────────┴─────────────────┘
```

- **Explorer** — a purpose-built file tree on the left: expand/collapse, git-dirty
  faces, `RET`/click to open, `g` to refresh. Auto-reveals the current file.
- **Editor** — your normal Emacs buffers in the middle, with optional Zed-style tabs.
- **agentty** — agentty's real TUI running in a terminal dock on the right. Not a
  chat box: when the agent edits or reads a file, it emits a private OSC that
  agentty-mode intercepts to **open that file natively** (follow-along).

Built almost entirely on **standard Emacs** (`project.el`, side windows, `tab-line`,
`completing-read`, `filenotify`, `vc-git`). The agentty dock renders through one of
two backends: a **native grid module** (default when built — no external
dependency, agentty paints cells straight into an Emacs buffer) or
[`vterm`](https://github.com/akermu/emacs-libvterm) as a fallback.

## Rendering backends

The agentty dock can be driven two ways, selected by `agentty-backend`:

- **`grid`** (native, preferred) — a small dynamic module (`agentty-grid.so`,
  `emacs-module.h`) owns the pty and a hot decode loop. Launched with
  `AGENTTY_HOST=emacs`, agentty emits **binary grid frames**
  (`maya::RenderBackend::Grid`) — an APC-wrapped stream of cell runs + a style
  table — instead of ANSI. The module decodes each frame to a resolved cell
  snapshot; the Elisp side (`agentty-grid.el`) splats it into the buffer and
  applies faces. No terminal emulation, no ANSI encode/reparse round-trip, and
  **no `vterm` dependency**.
- **`vterm`** — the classic path: agentty's ANSI TUI in an `emacs-libvterm`
  terminal. Used automatically when the module isn't built (non-Linux, no C
  compiler, or dynamic modules disabled), and it's the one that also carries the
  OSC 5379 follow-along today.

`agentty-backend` is `auto` by default: grid when `agentty-grid.so` is present and
dynamic modules work, else vterm. Force either with `(setq agentty-backend 'grid)`
or `'vterm`.

### Building the grid module

```sh
cd /path/to/agentty-mode
gcc -std=c11 -O2 -fPIC -shared agentty-grid.c -o agentty-grid.so -lutil
```

Needs `emacs-module.h` (ships with Emacs) and Linux (`forkpty`, `-lutil`). Once
`agentty-grid.so` sits next to the `.el` files, `auto` picks it up on next launch.

## Requirements

- Emacs 29.1+ (built `--with-modules` for the native grid backend — the default)
- A C compiler + `emacs-module.h`, to build `agentty-grid.so` (native backend)
- [`vterm`](https://github.com/akermu/emacs-libvterm) — only if you use the vterm
  fallback (`agentty-backend` = `vterm`, or the module isn't built)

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

Clone and add to your `load-path`:

```elisp
(add-to-list 'load-path "/path/to/agentty-mode")
(require 'agentty)
(agentty-mode 1)          ; global; opens the Explorer on the current project
```

Or open a specific project:

```elisp
(agentty "/path/to/project")
```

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

In the Explorer: `RET`/`mouse-1` open/toggle, `n`/`p` move, `g` refresh, `q` hide.

## How the agent integration works

agentty-mode launches agentty in vterm with `AGENTTY_HOST=emacs`. agentty detects
that host and, whenever a file tool completes, emits

```
OSC 5379 ; agentty;{"event":"file","kind":"edit","path":"…","line":N} ST
```

frame-safe (out-of-band with its TUI rendering). agentty-mode registers a `5379`
OSC handler on the vterm and opens the named file at the given line in the editor
area — so you *watch* the agent work in your own buffers, ediff-style review and
all your normal Emacs tooling intact.

No glue library, no reimplementation of agentty in Elisp: the agent runs itself,
agentty-mode just wraps Emacs around it.

## Modules

| File                    | Responsibility                                  |
|-------------------------|-------------------------------------------------|
| `agentty.el`            | Entry point, `agentty-mode`, wiring             |
| `agentty-workspace.el`  | Project/workspace root (single source of truth) |
| `agentty-install.el`    | Downloads + verifies + manages agentty binary   |
| `agentty-layout.el`     | The 3-dock side-window engine + toggles         |
| `agentty-explorer.el`   | File-tree sidebar                               |
| `agentty-agent.el`      | agentty dock: grid/vterm backend + OSC follow-along |
| `agentty-grid.el`       | Native grid renderer (drives `agentty-grid.so`) |
| `agentty-grid.c`        | Dynamic module: pty + binary grid-frame decoder |
| `agentty-nav.el`        | File finder + command palette                   |
| `agentty-keys.el`       | The Zed-style keymap (single owner)             |
| `agentty-theme.el`      | Modeline + tab polish                           |

Each module owns exactly one concern and `provide`s itself; nothing re-derives
another module's state.

## License

Apache-2.0
