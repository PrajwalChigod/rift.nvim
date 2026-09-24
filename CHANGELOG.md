# Changelog

All notable changes to rift.nvim are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project
uses [Semantic Versioning](https://semver.org/).

## [0.1.0] - 2026-09-24

The first release. rift runs your language servers in throwaway containers
cloned from your project's app container, so they see the dependencies
installed there. Nothing is written into the app container, and no
committed file in your project changes.

### Added

- Commands: `:RiftInit [container]`, `:RiftConnect`, `:RiftDisconnect`,
  `:RiftUpdate [server]`, `:RiftSnapshot` and `:RiftCleanup`.
- Health checks: `:checkhealth rift` and `:checkhealth rift.lsp`.
- Language servers:
  - Python: `ty` (default), `pyright`, `basedpyright`, `ruff`
  - Go: `gopls`
  - JavaScript / TypeScript: `tsc` (TypeScript 7+), `vtsls` (TypeScript 6
    and older), `biome`
  - Rust: `rust_analyzer`
  - C / C++: `clangd`
- `gd` into a dependency opens a read-only copy of the file from the image.
- Servers follow the app container when it is stopped, recreated or
  rebuilt, without a manual `:RiftConnect`.
- Server downloads are checked against the checksums their projects
  publish.
- Per-project settings in a gitignored `.rift.json` (see `:h rift`).

### Requirements

- Neovim 0.12 or newer.
- Docker on this machine: Docker Engine, Docker Desktop or colima. A remote
  Docker engine is refused, and Podman is not supported.

[0.1.0]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.0
