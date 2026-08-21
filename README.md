# Zenith

A clean, **Zed-like IDE for Emacs**, powered by [agentty](https://github.com/1ay1/agentty).

Three docks, minimal chrome:

```
┌───────────┬──────────────────────┬─────────────────┐
│ Explorer  │        Editor        │  Agent (agentty)│
│ file tree │      your buffers    │  agentty TUI    │
└───────────┴──────────────────────┴─────────────────┘
```

- **Explorer** — a purpose-built file tree on the left: expand/collapse, git-dirty
  faces, `RET`/click to open, `g` to refresh. Auto-reveals the current file.
- **Editor** — your normal Emacs buffers in the middle, with optional Zed-style tabs.
- **Agent** — agentty's real TUI running in a terminal dock on the right. Not a chat
  box: when the agent edits or reads a file, it emits a private OSC that Zenith
  intercepts to **open that file natively** (follow-along).

Built almost entirely on **standard Emacs** (`project.el`, side windows, `tab-line`,
`completing-read`, `filenotify`, `vc-git`). The only external dependency is
[`vterm`](https://github.com/akermu/emacs-libvterm) — the one Emacs terminal that
renders agentty's animated full-screen TUI faithfully — and it's needed for the
Agent dock alone.

## Requirements

- Emacs 29.1+
- [`vterm`](https://github.com/akermu/emacs-libvterm) (only for the Agent dock)

You do **not** need `agentty` on your `PATH` — Zenith installs and manages its
own pinned agentty binary (see below).

## The agentty binary is self-managed

Zenith is self-contained. On first use of the Agent dock it downloads its own
pinned agentty binary from agentty's GitHub releases, verifies it against the
release `SHA256SUMS`, makes it executable, and caches it under
`~/.emacs.d/zenith/bin/`. Nothing to install by hand, no `PATH` dependency.

- `M-x zenith-install-agentty` — install now (also offered automatically the
  first time you open the agent).
- `M-x zenith-agentty-update` — re-download after bumping
  `zenith-agentty-version`.
- `M-x zenith-which-agentty` — report which agentty will run.

Resolution order: an explicit `zenith-agentty-program` you set › Zenith's
managed binary › `agentty` already on your `PATH`.

```elisp
(setq zenith-agentty-version "0.3.0")             ; pinned, reproducible
;; (setq zenith-agentty-program "/usr/bin/agentty") ; or point at your own
```

## Install

Clone and add to your `load-path`:

```elisp
(add-to-list 'load-path "/path/to/zenith")
(require 'zenith)
(zenith-mode 1)          ; global; opens the Explorer on the current project
```

Or open a specific project:

```elisp
(zenith "/path/to/project")
```

## Keys (Zed-like)

| Key       | Action                         |
|-----------|--------------------------------|
| `C-p`     | Find file in workspace         |
| `C-S-p`   | Command palette                |
| `C-b`     | Toggle Explorer                |
| `C-\`     | Toggle Agent (agentty)         |
| `C-S-e`   | Reveal current file in Explorer|
| `C-c a s` | Send region to the agent       |
| `C-c a d` | Send current definition        |
| `C-c a f` | Reference the current file     |
| `C-c a r` | Restart the agent              |

In the Explorer: `RET`/`mouse-1` open/toggle, `n`/`p` move, `g` refresh, `q` hide.

## How the agent integration works

Zenith launches `agentty -w <project>` in vterm with `AGENTTY_HOST=emacs`. agentty
detects that host and, whenever a file tool completes, emits

```
OSC 5379 ; agentty;{"event":"file","kind":"edit","path":"…","line":N} ST
```

frame-safe (out-of-band with its TUI rendering). Zenith registers a `5379` OSC
handler on the vterm and opens the named file at the given line in the editor area —
so you *watch* the agent work in your own buffers, ediff-style review and all your
normal Emacs tooling intact.

No glue library, no reimplementation of agentty in Elisp: the agent runs itself,
Zenith just wraps Emacs around it.

## Modules

| File                  | Responsibility                                  |
|-----------------------|-------------------------------------------------|
| `zenith.el`           | Entry point, `zenith-mode`, wiring              |
| `zenith-workspace.el` | Project/workspace root (single source of truth) |
| `zenith-install.el`   | Downloads + verifies + manages agentty binary   |
| `zenith-layout.el`    | The 3-dock side-window engine + toggles         |
| `zenith-explorer.el`  | File-tree sidebar                               |
| `zenith-agent.el`     | agentty in vterm + OSC 5379 follow-along        |
| `zenith-nav.el`       | File finder + command palette                   |
| `zenith-keys.el`      | The Zed-style keymap (single owner)             |
| `zenith-theme.el`     | Modeline + tab polish                           |

Each module owns exactly one concern and `provide`s itself; nothing re-derives
another module's state.

## License

Apache-2.0
