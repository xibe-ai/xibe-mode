# Changelog

All notable changes to agentty-mode are documented here.  The format
follows [Keep a Changelog](https://keepachangelog.com/) and the project
adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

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
