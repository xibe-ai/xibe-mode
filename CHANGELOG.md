# Changelog

All notable changes to xibe-mode (formerly agentty-mode) are documented
here.  The format follows [Keep a Changelog](https://keepachangelog.com/)
and the project adheres to [Semantic Versioning](https://semver.org/).

## [0.2.0]

### Renamed
- Renamed to xibe-mode (agentty is now xibe); `agentty` names remain as
  obsolete aliases.  Files are now `xibe*.el`, every `agentty-` symbol is
  `xibe-`, the feature is `xibe`, and the project lives at
  <https://github.com/xibe-ai/xibe-mode>.
- `agentty-install-agentty` is now `xibe-install-binary`.
- The managed binary is fetched from `xibe-ai/xibe` releases into
  `~/.emacs.d/xibe/bin/`.

### Compatibility
- New `agentty.el` shim: `(require 'agentty)`, `(use-package agentty ...)`,
  `M-x agentty` and `(agentty-mode 1)` keep working; public commands, user
  options, faces and `agentty-mode-map` are obsolete aliases of the
  `xibe-` names.
- Binary lookup falls back to `agentty` on `PATH` and to a binary already
  installed by agentty-mode under `~/.emacs.d/agentty/bin/`; the installer
  falls back to `agentty-*` release assets for pre-rename versions.
- The agent is launched with `XIBE_HOST=emacs` plus the legacy
  `AGENTTY_HOST=emacs`, and follow-along accepts both the `xibe;` and the
  legacy `agentty;` OSC 5379 payload tag.

### Changed
- Reorganized the repository into a conventional Emacs Lisp layout:
  package `.el` files stay at the root (so `package.el` / MELPA / `vc`
  installs work), the C module source moved to `src/`, tests to `test/`,
  the example config to `examples/`, and the guide to `docs/`.
- `Makefile` gained `compile`, `test`, `lint`, and `clean` targets and
  builds the module from `src/agentty-grid.c`.

### Fixed
- **grid module:** off-by-one heap overflow in the frame accumulator and
  unchecked `realloc` in the decoder.
- **explorer:** run `git status` in the workspace root; parse `-z`
  porcelain so renamed / quoted / non-ASCII paths color correctly;
  guarantee the async scratch buffer is reaped.
- **search:** parse `--vimgrep` paths that contain a colon (Windows drive
  letters); jump by byte column; highlight matches as a regexp.
- **agent:** confine follow-along to the workspace by default
  (`agentty-follow-along-confine`).
- **nav:** honour `agentty-find-file-limit` in the finder.

## [0.1.0]

- Initial release: a Zed-like IDE for Emacs powered by agentty --
  Explorer, native grid-rendered agent dock, follow-along, themes.
