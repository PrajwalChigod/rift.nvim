# Changelog

All notable changes to rift.nvim are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project
uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Python programs and tests can be debugged in the container. In a bound
  project, existing nvim-dap `launch` configurations of type `python` or
  `debugpy` run in a tooling container of their own, with no change to the
  configuration, the image or the app. See `:help rift-dap`. (RIFT-17,
  RIFT-18, RIFT-19, RIFT-20)
- `adapters.dap` in `.rift.json`: `aliases` chooses which nvim-dap types
  rift takes over, and `overrides` pins a debug adapter's version.

## [0.2.0] - 2026-12-23

### Fixed

- pyright, basedpyright and ts_ls work in a musl image without libstdc++,
  as `python:*-alpine` ships. rift used to refuse them there and name
  the package to add. It now runs its glibc Node through its own small
  runtime instead, so nothing has to change in the image, and
  `:checkhealth rift.lsp` says so, with the package as the way to use
  the musl build. (RIFT-52, #55)
- A server started again just after it stopped -- `:lsp stop` or a
  crash, then a file of its type opened before docker had removed the
  old container -- no longer quits with "exit code 125". rift waits up to
  about 3 seconds for the old container to go and starts the server
  again, saying nothing; container names stay as they were. (RIFT-64,
  #60)
- The Go modules check finds the module cache where the image's own
  `go env` puts it. An image that set neither `GOMODCACHE` nor `GOPATH`
  keeps modules under `$HOME/go/pkg/mod`, so a module cache on a volume
  there was missed, an extra probe container ran, and the warning named
  `$GOMODCACHE` instead of the real path. The answer is saved for the
  container and its image, so a restart asks nothing.
- `go_install` looks for its shared link under the same name that
  provisioning links it under. A libc-sensitive server installed this way
  would otherwise have been rebuilt from source on every connect.
- clangd's index is saved on a native Linux Docker engine. clangd
  created its `index/` folder in rift's cache as root with mode 0750, so
  the developer couldn't read the shards and `:RiftCleanup` couldn't
  remove the folder. rift now creates `index/` itself, as the developer,
  before clangd starts. Docker Desktop and OrbStack were not affected.

### Changed

- clangd runs natively on an arm64 Docker engine (Apple Silicon, arm64
  Linux). clangd publishes no arm64 Linux build, so rift used to run the
  amd64 one under emulation. It now streams LLVM's own arm64 clangd,
  verified against GitHub's recorded sha256, and starts it through a small
  glibc runtime rift copies once out of a pinned `debian:bookworm-slim`,
  so it works on any image, musl included. `overrides.clangd.source =
  "image"` uses the image's own clangd instead, and `:checkhealth
  rift.lsp` says which one runs. (RIFT-11, #49, #50, #51, #52, #53, #56,
  #58)
- `:RiftCleanup` also removes the server versions, rift's runtime and
  std's source that no other project uses, and says what it kept and for
  which project. Each attach records which of them the project runs
  from, in `use/<project>.json` in rift's cache; a project whose folder
  is gone stops counting, and one with a running rift container counts
  in any Neovim. `:RiftUpdate` still keeps the version it replaces until
  a cleanup finds nobody using it. The help gives a one-line way to
  remove all of rift's data. (RIFT-62, #57)
- rust-analyzer reads std's source, and cargo builds, on Docker volumes
  instead of folders in rift's cache, which a VM engine (Docker Desktop,
  OrbStack, colima) shares slowly: measured on Docker Desktop, 1.2 s off
  each start and 6.7 s off the background check of every later start.
  No server waits for one: the first connect prepares them in the
  background and the next start uses them; if that fails, rift keeps
  using the folders and says so. The build volume's folder is owned by
  the app's user, so a non-root app can write there. `setup({ volumes =
  false })` turns this off; `.rift.json` records the value and rift warns
  when the two differ. `:RiftCleanup` removes the project's build volume,
  and std's volume with its host copy. rift's footprint is now its cache,
  `.rift.json` and Docker volumes labelled `rift.kind`. (RIFT-15,
  RIFT-63, #59)
- `:h rift` says next to `overrides.<server>.version` that a server
  binary placed in rift's binaries folder by hand is not supported, and
  that pinning is how to choose a version.

## [0.1.17] - 2026-12-15

### Added

- rift tells you when a Go project's modules are downloaded on every
  start, the same way it already does for Rust's crates. When `go.mod`
  names modules the image's module cache lacks, and there is no vendor
  directory and no module cache on a volume of the app, gopls fetches
  them into each throwaway container on every start and cannot load the
  workspace offline. rift now probes once per image, `go.mod` and
  `go.sum`, and says so at connect and in `:checkhealth rift.lsp`, with
  the fixes: the module cache on a named volume, or `go mod download` in
  the app and `:RiftSnapshot`.
- `:checkhealth rift` tells Docker Desktop, OrbStack and colima apart
  instead of assuming Docker Desktop. Each engine gets its own memory
  setting and shared-path check, and on macOS a probe reports how the
  project reaches the engine's VM, with a warning for gRPC FUSE and a
  comparison against OrbStack's share. See `:h rift-macos-performance`.

### Fixed

- `:RiftInit` in a git worktree no longer stops at "no compose services
  found for this project" with no way forward. compose names the project
  after the directory, so a worktree found none of the main checkout's
  services although its app container, bindable since 0.1.16, was running
  all along. The message now says to start the stack or bind a running
  container, and in a worktree also names each container that mounts
  another checkout of the repository, with the command to bind it.
- rust-analyzer's glibc and musl builds no longer share one link. A
  connect to a project on the other C library moved it, so a
  rust-analyzer of the first project that restarted afterward ran a build
  it could not exec. Each C library now has its own link,
  rust-analyzer-gnu and rust-analyzer-musl, and a connect only ever moves
  its own.
- A bind mount whose source is spelled differently from the project path
  -- for example a stack started from `~/Projects/app` while the
  directory is `~/projects/app` on disk -- is now matched. Discovery
  compared compose's spelling against the on-disk path Neovim uses and
  missed the mount, so go-to-definition answered with the container path
  instead of the host one. Each bind source is now resolved the same way
  `getcwd()` is before the comparison. A project opened through a
  symlinked directory is matched the same way.
- `:RiftInit` no longer offers rift's own server containers as the app to
  bind. They mount the project at its host path too, so with servers
  running, discovery could list them next to the app, or ask you to pick
  between them.

## [0.1.16] - 2026-11-20

### Fixed

- A git worktree bound to the container of another checkout of the same
  repository reads its own code. The app mounts the other checkout (say
  `./:/src`), and rift's servers got that mount too, so clangd answered
  from the other checkout and `gd` opened its files, writable. rift now
  mounts each bind whose source lies in another checkout from the same
  place in yours, at the same destination, in its own containers only; the
  app container is never touched. `:RiftInit` and `:checkhealth rift` say
  which checkout the container runs. See `:h rift-worktrees`.
- `gd` into a module the server downloaded itself opens it. When `go.mod`
  or `Cargo.toml` names a module the image lacks, gopls or cargo fetches it
  into the server's own tooling container; rift looked only in the app
  container, and `gd` failed with "Invalid cursor line" and left an empty,
  writable buffer. rift now copies such a file, read-only, from the
  server's container, and when neither container has it, says how to get
  the dependency into the app.
- A dependency file opened before switching containers is read again.
  After binding another worktree's container, or after a rebuild, a jump
  into a dependency reused the old buffer: the previous container's file
  with the new server's positions. A shown buffer is now read from the new
  container and the others are dropped, to be fetched afresh.
- Working on a glibc project and a musl (Alpine) one in turn no longer
  breaks the first one's servers. Both Node builds sat behind one link, and
  a connect to the other project moved it, so a server of the first that
  restarted ran a Node it could not exec. Each C library now has a link of
  its own. A Node already on disk is linked again, not downloaded.
- `:RiftCleanup` in one worktree no longer leaves the `.rift.json` of the
  others untracked. git's exclude file is shared by every worktree; rift
  now keeps the `.rift.json` line while another worktree, or another
  project in the same checkout, still has one, and says so.

## [0.1.15] - 2026-11-15

### Added

- rift tells you when a Rust project's crates are downloaded on every
  start. When the crates in `Cargo.lock` are neither in the image nor in a
  registry on a volume of the app, each tooling container fetched them
  again and lost them when it exited: 1.0-1.7 s on every start for a small
  project, more for a real one, and no workspace offline. rift now says so
  once per session when it connects and in `:checkhealth rift.lsp`, with
  the two fixes: put `$CARGO_HOME/registry` (and `git`, for git
  dependencies) on a named volume, or `cargo fetch` in the app and run
  `:RiftSnapshot`. A registry already on a volume or bind needs no
  question; otherwise rift asks once per image and `Cargo.lock`.

### Fixed

- A `rust-toolchain.toml` that names a toolchain the image lacks no longer
  slows every connect or fails in silence. rust-analyzer attached but never
  loaded the workspace, with the reason only in `:LspLog`, and rift's own
  checks had rustup install the toolchain into each throwaway container
  until they timed out, holding the Rust attach for 10 s. rift now asks
  with rustup's auto-install off, and says once per session, and in
  `:checkhealth rift.lsp`, which file asks for which toolchain and how to
  provide it. The connect on the reproduction went from 10.3 s to 0.7 s.
- `pyright`, `basedpyright` and `ts_ls` on an Alpine image without
  `libstdc++` are refused with the reason. rift's Node for musl needs
  `libgcc_s` and `libstdc++` from the image; without them (plain `alpine`,
  `python:*-alpine`, `golang:*-alpine`) the server exited 127 three times
  and rift gave up without saying why. rift now checks Node once per image
  and names the missing library and the fix (`apk add libstdc++`), at
  connect and in `:checkhealth rift.lsp`.
- In a monorepo whose packages each keep `node_modules` on a volume of
  their own -- the usual Compose shape for a pnpm workspace -- a package's
  own dependencies resolve. Only the `node_modules` at the project root was
  mounted at its host path, so the server reported "Cannot find module" for
  every dependency of `packages/*`. Every `node_modules` volume or bind
  below the project root is now mounted there, and pnpm's links into the
  root's `.pnpm` store resolve too.

### Changed

- Each language chooses and attaches its servers on its own. A connect
  chose every language's servers in turn before attaching any, so in a
  project with Python and a `package.json`, `ty` waited on the 300-400 ms
  question that decides between `tsc` and `ts_ls`. A language's warnings
  are reported after its servers attach, so a warning that needs a
  question no longer holds the servers back.
- Switching between a glibc project and a musl (Alpine) one no longer
  downloads Node again. Each switch re-downloaded and unpacked Node (6-40 s,
  and a failure offline) although both builds were already on disk; rift
  now reuses the one it has. rust-analyzer's release is reused the same
  way.

## [0.1.14] - 2026-11-14

### Changed

- Rust resolves std without a download on every start. rust-analyzer needs
  std's source, and when the image has none -- the `rust:*-slim` images do
  not -- it ran `rustup component add rust-src` inside its tooling
  container, which is thrown away with Neovim: 9 MB fetched and 78 MB
  unpacked each time, and std never resolved offline or behind a proxy.
  rift now asks the image's `rustc` which toolchain it is, downloads that
  toolchain's source once into its cache, checked against the published
  checksum and the compiler's own commit, and mounts it read-only. An image
  with its own source, or a `RUST_SRC_PATH` the container sets, is left
  alone. On a Docker Desktop Mac, std definitions and diagnostics on an
  axum service came about 0.45 s sooner; on Linux, with no file sharing
  in the way, the saving should be closer to the 1.7 s the download took.

## [0.1.13] - 2026-11-14

### Fixed

- clangd's index no longer lands in a CMake project's build directory.
  clangd keeps its index beside the `compile_commands.json` it reads, and
  rift redirected only the one at the project root, so with the database
  in `build/` (CMake's layout) the index was written to
  `build/.cache/clangd/index/` in your tree, and `:RiftCleanup` left it
  there. rift now redirects the index wherever the database is. An index
  already in your build directory is no longer used or updated; delete
  `build/.cache/clangd` to reclaim the space.
- clangd's download is verified. clangd publishes no checksum file, so its
  zip was unpacked as it arrived. It is now checked against the sha256
  GitHub records for every release asset, read from the release's asset
  page, and refused on a mismatch or when the page lists no digest for it.
  GitHub records digests only for files uploaded since June 2025, so a
  clangd pinned before 20.1.8 can no longer be installed; pin 20.1.8 or
  later.
- clangd's empty `.cache/clangd` mountpoint no longer blocks deleting your
  build directory. On a native Linux Docker the daemon created it as root,
  so a plain `rm -rf build` failed with "Permission denied"; rift now
  creates it as you. The one earlier versions left at your project root
  is still root's: remove it with `sudo rm -rf .cache/clangd`.

## [0.1.12] - 2026-10-30

### Added

- `:checkhealth rift` shows how much memory and how many CPUs Docker has
  for its containers. In a Rust project on Docker Desktop it adds what that
  means for rust-analyzer's `cargo check`, the first thing to run out of
  memory on a large crate (in an 8 GiB VM a 6,000-file crate did), and
  where to raise it.

### Changed

- A project with more than one server connects sooner: the servers now
  attach side by side instead of one after another. What one server waits
  on -- a question rift asks the image, a download on first use -- no
  longer holds up the next, and each server starts as soon as its own
  attach is done. The first install of `tsc` and `biome` in a TypeScript
  project, or of `ty` and `ruff`, downloads both at once. Two servers that
  need the same answer or rift's own Node still ask and download it once.
- The first connect to a container asks the image its questions at the
  same time rather than in turn: whether the toolchain a server needs is
  there, and which C library the image has. Measured on Rust, the first
  connect to a container went from 574-641 ms to 399-500 ms. Later
  sessions were already asking nothing.
- Go answers sooner from the second start on. gopls's file cache and Go's
  build cache used to live inside the tooling container and went with it,
  so every new Neovim type-checked the project from nothing. They are now
  kept in rift's cache, under `gocache/`, per project and platform. On a
  1,000-file module the first hover went from 1.9-2.0 s to 1.2-1.3 s. A
  `GOCACHE` or `GOPLSCACHE` your container already sets is left alone.
  `:RiftCleanup` removes them.
- A JavaScript or TypeScript project whose `node_modules` is part of the
  bind mount connects about 200 ms sooner from the second start on. Which
  TypeScript the project is on was asked with a throwaway container on
  every connect; rift now saves the answer and only checks, on the host,
  that the `package.json` it came from has not changed. The same goes for
  a project with a `package.json` and no TypeScript, such as a Python
  project with front-end tooling. With `node_modules` on a volume rift
  still asks every time, because the host cannot see it change.

## [0.1.11] - 2026-10-29

### Changed

- Connecting starts fewer throwaway containers, so servers start sooner.
  Each one rift ran to ask the image a question cost 130-280 ms, one after
  another, before the server could start.
  - Rust and C/C++ no longer ask the image for `rustc`'s sysroot or the
    compiler's version: nothing used the answer. About 150 ms sooner.
  - Python and Go no longer ask the interpreter or `go env` on connect: the
    servers find the toolchain themselves. About 150 ms sooner. A missing
    Python interpreter is no longer warned about on connect; a server that
    needs one still refuses, and says why.
  - What rift found that holds as long as the container and its image do
    -- that `cargo`, `go` or `cc` is on the image's `PATH`, and which C
    library it has -- is now saved, so the next Neovim asks nothing. About
    300 ms sooner for Rust and C/C++, 150 ms for Go, `pyright`,
    `basedpyright` and `ts_ls`. A recreated or rebuilt container is asked
    again, and so is one after `:RiftInit` or `:RiftDisconnect`.
    `:RiftCleanup` removes what was saved.

### Fixed

- A C library check that timed out no longer counts as a musl (Alpine)
  image. rift now falls back to glibc, as it already did when docker could
  not run the check.

## [0.1.10] - 2026-10-29

### Fixed

- Connecting no longer resets the options you set on open buffers. When a
  server attached, rift re-ran every `FileType` autocmd on each open buffer
  of that server's filetypes, so ftplugins and the file's modeline were
  applied again and a `:setlocal shiftwidth=2` went back to the filetype's
  default. It happened on every connect and reconnect: startup, a container
  restart or rebuild, a `.rift.json` change, `:RiftSnapshot`. rift now
  re-runs only Neovim's own LSP attach on those buffers.
- Connecting with many files open is faster. Re-running every `FileType`
  autocmd also ran syntax and treesitter again on each buffer, once per
  server: 85 ms with 41 buffers open and a minimal config, during which the
  editor was blocked.

## [0.1.9] - 2026-10-29

### Fixed

- `:checkhealth rift.lsp` no longer reports a server that has not started
  yet as dead. Neovim starts a server on the first buffer of its filetype,
  so a server rift enabled for files you have not opened has no container
  yet, and the report called that an error: "tooling container … is gone —
  the server process died". It showed for every server when Neovim was
  started in a project without a file, and for `tsc` in a Python project
  with a `package.json`. Such a server now reads "enabled; starts when a …
  buffer is opened". A server that did die is still an error, and now says
  the exit code it quit with.
- The same report no longer says `tsc` was "chosen by the project's own
  toolchain" for a plain JavaScript project, where rift found no
  TypeScript. It now says `tsc` is rift's default.
- A server you stop yourself (`:lsp stop`) stays stopped. `tsc` exits with
  code 1 even after a clean shutdown, so rift took `:lsp stop tsc` for a
  crash and started `tsc` again within seconds, under Neovim's "quit with
  exit code 1" warning. rift now treats any exit after a stop was asked
  for as deliberate, whatever its exit code: it does not restart the
  server, the warning is not shown, and `:checkhealth rift.lsp` reports
  "stopped on request" instead of an error. The next buffer of its
  filetype, or `:RiftConnect`, starts it again. A server that crashes is
  still restarted as before.

## [0.1.8] - 2026-10-29

### Fixed

- On Docker Desktop, rift could miss a project's bind mount and warn that
  the container "has no bind mount covering" the project when it had one.
  Docker Desktop sometimes reports a bind's source as `/host_mnt/Users/...`
  (the path inside its VM) instead of `/Users/...`: for a container created
  with a bind and a second `-v` (about one in twenty, in our runs), for one
  created through Docker Desktop's raw socket, and for one given a
  `/host_mnt/...` path directly. rift now reads such a source as the host
  path, so bind-mount discovery finds the container, the warning is gone,
  and a container path maps back to your file. The prefix is dropped only
  when the `/host_mnt` path does not exist on your machine and the path
  without it does, so a real `/host_mnt` directory is left alone.

## [0.1.7] - 2026-10-29

### Changed

- rift now loads its LSP adapters only from its own directory. Before, it
  looked for `lua/rift/adapters/lsp/<name>.lua` in every plugin on the
  runtimepath, so another plugin's file there could add a server to rift,
  or replace one of rift's own (a file named `pyright.lua` earlier on the
  runtimepath was loaded instead of rift's `pyright`). Such a file is now
  ignored, and a `.rift.json` naming a server only it provided is refused
  as unknown. Adapters were already documented as internal; nothing that
  rift ships changes.

## [0.1.6] - 2026-10-29

### Changed

- **`ts_ls` replaces `vtsls`** for projects on TypeScript 6 or older. `vtsls`
  could not start at all: its npm package declares its dependencies instead
  of bundling them, so every project rift sent to it got no server, while
  rift said it was attaching one. Installing those dependencies meant
  trusting 18 packages from five publishers. `ts_ls`
  (`typescript-language-server`) is one package with no dependencies, and it
  runs your project's own TypeScript, so a 5.8 project is checked by 5.8.
- `ts_ls` is pinned: rift installs exactly `typescript-language-server`
  6.0.2, from one tarball checked against a sha512 recorded in rift itself,
  never a later release on its own. `:RiftUpdate` leaves it alone, and
  `adapters.lsp.overrides.ts_ls.version` is ignored with a warning.
- A TypeScript project rift finds no `typescript` for (a `tsconfig.json`,
  with nothing installed or nothing rift can see) now gets no server, and
  rift says why and what to do: once when it connects, and in
  `:checkhealth rift.lsp`. `ts_ls` cannot start without the project's
  TypeScript, and `tsc` 7 would check the project against the wrong version.
  This message, and the one naming the TypeScript version a project is on,
  are now said once per session rather than on every connect.
- In an image with no `node`, rift asks its own Node which TypeScript the
  project uses, so the right server is still chosen.

### Removed

- The `vtsls` adapter. A `.rift.json` that names `vtsls`, in
  `adapters.lsp.servers` or `adapters.lsp.overrides`, is refused with a
  message saying `ts_ls` replaced it. Its settings are not `vtsls`'s, so
  move them by hand. rift's earlier `vtsls` download stays in its cache
  (`bin/*/versions/@vtsls` and `bin/*/lib/js/@vtsls` under
  `stdpath('cache')/rift/`); it is unused, and safe to delete.

## [0.1.5] - 2026-10-03

### Fixed

- rift now says so when a JavaScript or TypeScript project's packages cannot
  be found. With the source and `node_modules` baked into the image (the
  Dockerfile copies the source and runs `npm ci`) and nothing mounted, the
  server attached, reported nothing and resolved no package, while rift said
  "LSP still works against the image's dependencies". rift now warns once
  when it connects, and in `:checkhealth rift.lsp`, with the ways out:
  bind-mount the project, put `node_modules` on a volume, or install the
  packages on the host. The packages are still not resolved from the image.
- The "no bind mount" message no longer promises that the image's
  dependencies are used, which was not true for every language.
- A container recreated from the same image with different mounts is now
  looked at again. Adding a `node_modules` volume and running `docker compose
  up` left rift with what it had found before, so the server still got no
  `node_modules` and `:checkhealth rift.lsp` kept warning, until
  `:RiftDisconnect` or a restart of Neovim.

## [0.1.4] - 2026-10-03

### Fixed

- Stopping a server on purpose no longer prints "Client X quit with exit
  code N". `:RiftDisconnect`, `:RiftUpdate`, `:RiftCleanup` and switching
  servers ended with a warning that looked like a crash, because some servers
  answer a clean shutdown with a non-zero status (`tsc` exits 1) and Neovim
  reports any of those. rift now hides the warning for a stop it asked for;
  a server that really crashes is still reported.
- `:RiftDisconnect` right after opening a file no longer logs "container
  survived ty shutdown; the server did not exit on stdin EOF". A server that
  was still starting was terminated before its container had attached, which
  left the container running until rift removed it. rift now lets the server
  finish starting and shuts it down the normal way.

## [0.1.3] - 2026-10-02

### Fixed

- A server your config enables after rift has connected is no longer
  ignored. With a config that enables its servers on their first `FileType`
  and Neovim started on no file, rift connected first, saw nothing enabled,
  ran its default (`ty` for Python) and silently dropped your `pyright`. It
  now notices when your config enables one of its servers later, switches
  that language to it, runs it in the container and says so. A language that
  `.rift.json` names servers for is left alone.
- Stopping a server rift had only just started no longer leaves it running.
  A client that was still starting was missed, and one that was found was
  killed before its container had attached, so switching servers (or
  `:RiftDisconnect` right after opening a file) could leave the old one and
  its container behind. rift now lets a server that is still starting finish
  and then shuts it down the normal way.

## [0.1.2] - 2026-10-02

### Fixed

- `gd` (and the other go-to commands) no longer shows the wrong file for a
  path that exists only in the container. When a server reported a file such
  as `/etc/os-release` or `/usr/include/stdio.h`, rift saw that the host has
  that directory and treated it as a new local file: an empty, editable
  buffer on macOS, and on Linux the host's own copy of the file instead of
  the container's. Paths reported by a rift server are now opened from the
  container.

## [0.1.1] - 2026-09-26

### Fixed

- clangd now navigates to your own files when `compile_commands.json` was
  generated inside the container. Such a database names the app's paths
  (e.g. `/src/main.c`), which exist only in the tooling container, so `gd`,
  references and workspace symbols used to land on read-only copies fetched
  from the image. clangd is now told how the project is mounted
  (`--path-mappings`), so they resolve to the files you edit.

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

[0.2.0]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.2.0
[0.1.17]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.17
[0.1.16]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.16
[0.1.15]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.15
[0.1.14]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.14
[0.1.13]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.13
[0.1.12]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.12
[0.1.11]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.11
[0.1.10]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.10
[0.1.9]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.9
[0.1.8]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.8
[0.1.7]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.7
[0.1.6]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.6
[0.1.5]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.5
[0.1.4]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.4
[0.1.3]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.3
[0.1.2]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.2
[0.1.1]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.1
[0.1.0]: https://github.com/PrajwalChigod/rift.nvim/releases/tag/v0.1.0
