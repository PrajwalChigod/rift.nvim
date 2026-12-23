<h1 align="center" id="riftnvim">rift.nvim</h1>

Container-aware tooling for Neovim.

When a project's dependencies are installed only inside a Docker container, a
language server running on the host cannot see them — completions are missing
and diagnostics are wrong. rift runs the server where the dependencies
actually are: as PID 1 of its own throwaway container, cloned at `docker run`
time from the container your project already uses. It needs no change to your
Dockerfile, `docker-compose.yml` or `devcontainer.json`, and never writes
anything into your container.

```vim
:RiftInit          " once per project: picks your container, writes .rift.json
```

Then open a file. The server attaches, resolving imports from the image, and
`gd` works — on your own code and into your dependencies.

<h2 align="center" id="requirements">Requirements</h2>

- Neovim 0.12+ (rift uses `vim.lsp.config`/`vim.lsp.enable`)
- A `docker` CLI that can reach a daemon on this machine — Docker Desktop,
  OrbStack or colima. A remote engine (`ssh://`, a non-local `tcp://`)
  cannot see the files rift mounts, and is refused. On macOS the engine
  sets how fast a large project loads: see `:h rift-macos-performance`
- A container for the project. It need not bind-mount the project, and need
  not be running.

<h2 align="center" id="install">Install</h2>

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ 'PrajwalChigod/rift.nvim', lazy = false, opts = {} }
```

`lazy = false` is deliberate: with `defaults = { lazy = true }` in lazy.nvim's
setup, a spec that says nothing about when to load would never load rift.
`setup()` is optional — the commands exist either way. It enables connecting
automatically at startup for projects that are already bound. Load rift at
startup, as this spec does, rather than on `VeryLazy`: until it has connected
it holds back the servers it runs, so your own config cannot start them from
the host first.

<h2 align="center" id="your-lsp-config">Your LSP config</h2>

rift registers each server it runs itself, so it works with no LSP config at
all. If you have one, keep it: rift contributes the `cmd` and the few fields
the container needs, and your `on_attach`, keymaps, capabilities and
`settings` still apply.

| Your setup | Works with rift |
|---|---|
| `vim.lsp.config()` / `vim.lsp.enable()`, anywhere — at startup or in a `FileType` callback | yes |
| `lsp/<server>.lua` files on your runtimepath | yes |
| [nvim-lspconfig](https://github.com/neovim/nvim-lspconfig)'s `lsp/` configs, enabled with `vim.lsp.enable()` | yes |
| mason-lspconfig's automatic enable, which calls `vim.lsp.enable()` | yes |
| `require('lspconfig').<server>.setup{}` — the legacy framework | **no** |
| `vim.lsp.start()` called directly | **no** |

The last two start servers without going through `vim.lsp.config`, so rift
cannot stop them starting on the host. `:RiftConnect` replaces a host client
it finds, but the next buffer may start another. The legacy `setup{}` is
deprecated in nvim-lspconfig; move those servers to `vim.lsp.config()` and
`vim.lsp.enable()`.

Servers rift has no adapter for (see [Servers](#servers)) are left alone and
keep running on the host.

<h2 align="center" id="use">Use</h2>

| Command | |
|---|---|
| `:RiftInit [container]` | Bind this project to a container. Run once; it discovers via compose or bind mounts, and asks rather than guessing. |
| `:RiftConnect` | The everyday verb. Idempotent, runs itself at startup, makes the running servers match what the project asks for, follows your container across restarts and rebuilds, cleans up strays. |
| `:RiftDisconnect` | Stop rift's servers. The binding stays, so the next Neovim connects again. |
| `:RiftUpdate [server]` | Install the newest release of the servers running on `latest` and restart the ones that moved. A pinned version is left alone. |
| `:RiftSnapshot` | Run the servers on a `docker commit` of the app container, so a package installed into it after it started resolves. Lasts until `:RiftDisconnect` or a rebuild. |
| `:RiftCleanup` | Stop rift's servers and remove `.rift.json`, its exclude entry (kept while another worktree still has a `.rift.json`), its snapshot images and this project's cached env file and fetched files. Server binaries stay. |

`:checkhealth rift` and `:checkhealth rift.lsp` explain anything that is not
working.

<h2 align="center" id="footprint">Footprint</h2>

- **Host** — a cache under `stdpath('cache')/rift/`, and Docker volumes
  labelled `rift.kind` for std's source and cargo's build folder, which a
  VM engine reads faster than shared folders (`setup({ volumes = false })`
  turns them off)
- **Project** — one `.rift.json`, which rift adds to
  `.git/info/exclude` rather than the shared `.gitignore`. A server that
  insists on writing beside your source gets a directory from rift's cache
  mounted over the path it wants, so only the empty mountpoint is left behind
  — `clangd` leaves an empty `.cache/clangd` next to your
  `compile_commands.json`, and git does not track empty directories.
- **Your container** — nothing. rift never writes into it, and never recreates
  it.
- **The repo** — nothing. No Dockerfile, Compose, `.dockerignore` or
  `devcontainer.json` changes, so there is nothing for a reviewer to reject.

One container per running server appears in `docker ps`, named
`rift-<project>-<server>-…` and labelled `rift.project`. It uses your app image's layers, so it
costs almost no disk, and it dies when Neovim closes its stdin.

<h2 align="center" id="servers">Servers</h2>

| Language | Server |
|---|---|
| Python | [`ty`](https://github.com/astral-sh/ty), [`pyright`](https://github.com/microsoft/pyright), [`basedpyright`](https://github.com/detachhead/basedpyright), [`ruff`](https://github.com/astral-sh/ruff) |
| Go | [`gopls`](https://github.com/golang/tools/tree/master/gopls) |
| JavaScript / TypeScript | [`tsc`](https://www.typescriptlang.org/), [`ts_ls`](https://github.com/typescript-language-server/typescript-language-server), [`biome`](https://biomejs.dev/) |
| Rust | [`rust-analyzer`](https://github.com/rust-lang/rust-analyzer) |
| C / C++ | [`clangd`](https://clangd.llvm.org/) |

`ruff` and `biome` lint and format rather than complete, so they attach
alongside a type checker rather than instead of one — and only when you ask
for them, in `.rift.json` or by enabling them in Neovim. The checkers are the
other way round: two of them on one buffer publish contradictory diagnostics
over each other, so when rift is the one inferring — you have both `ty` and
`pyright` enabled, or `pyright` and `basedpyright` — it attaches one and tells
you which. A list you wrote in `.rift.json` is a decision and is taken
verbatim, two checkers included.

More servers are being added. Each is delivered from a host cache and mounted
read-only into the tooling container, Alpine or Debian alike — nothing is ever
installed into your image.

`clangd` reads your `compile_commands.json` — rift looks for it at the
project root and in the usual build directories, and says so if it finds
none. It also indexes: rift points that index at its own cache rather than
the `.cache/clangd` directory clangd would otherwise fill in your project.
On Apple Silicon and other arm64 hosts rift runs LLVM's native arm64 clangd
through a small runtime of its own, in your amd64 or arm64 container alike,
2-3x faster than the emulated build (the first start of each version
downloads 1.8 GB). On x86_64 hosts it runs clangd's official build, which is
glibc-only, so an Alpine image is declined there. Either way,
`"source": "image"` runs the clangd your image already has.

`gopls` is the first server that needs something from your image: it resolves
dependencies by shelling out to `go list`, so the image must carry the Go
toolchain. rift checks before attaching, and if you have bound the
runtime-only stage of a multi-stage build it says so and names the other
compose services you could bind instead. `rust-analyzer` is checked the same
way, for `cargo`. gopls's own caches are kept in rift's host cache, so a new
Neovim does not type-check the project from nothing again.

Rust also *writes*: `rust-analyzer` diagnoses by running `cargo check`. rift
points it at a build directory in its own host cache rather than your
project's `target/`, so a `cargo build` on the host and the server in the
container never clobber each other's artifacts — and the cache survives a
`docker compose down -v`, so the cold check is paid once. When your image has no
std source (the `rust:*-slim` images do not), rift downloads the one for your
image's exact toolchain once, instead of rust-analyzer fetching it into a
throwaway container on every start.

For JavaScript and TypeScript, rift picks the server from **the TypeScript
your project depends on**, because with TypeScript 7 the server *is* the
compiler — `tsc --lsp` is a single static binary that needs no Node at all.
A project on 7 or newer gets `tsc` at its own exact version; anything older
gets `ts_ls` (`typescript-language-server`), which runs the project's own
`tsserver`. Running 7's compiler against a project pinned to 5.x would report
diagnostics your CI disagrees with, which is why rift does not. A TypeScript
project rift finds no `typescript` for gets neither, and rift says why: `ts_ls`
cannot start without one.

`ts_ls` is pinned: rift installs one exact version of it, from a tarball
checked against a sha512 recorded in rift itself, and a newer release reaches
you only with a rift release.

A `node_modules` on a named volume works: rift mounts that volume a second
time at your project's path, so the server resolves imports the same way the
app container does. That holds for every `node_modules` below the project
root, so the packages of a pnpm or npm workspace resolve too.

A `node_modules` that exists only inside the image does not: when the
Dockerfile copies the source and runs `npm ci`, and the container mounts
nothing, the packages are an image layer beside the image's copy of the
source, and a server reading your files at their host path never looks
there. rift says so when it connects, and in `:checkhealth rift.lsp`.
Bind-mount the project, put `node_modules` on a volume, or install the
packages on the host.

`biome` is the one server that needs somewhere to write: `biome lsp-proxy`
runs a daemon that opens a log directory before it will answer, and does not
create one. rift supplies it as a writable bind mount out of the host cache,
at `/opt/rift-state/biome` — `/opt/rift` itself stays read-only, nothing is
written into your container, and nothing needs a shell, so it still works on
a distroless image. Those logs are one file per hour of use and biome removes
none of them, so rift prunes anything older than a week on each connect.

<h2 align="center" id="compared-with-devcontainers">Compared with devcontainers</h2>

devcontainer-based plugins own the container lifecycle: they build and start
one from `devcontainer.json`. rift is the Neovim equivalent of VS Code's
*Attach to Running Container* — it takes the container you already have and
puts tooling next to it.

<h2 align="center" id="documentation">Documentation</h2>

`:h rift.nvim`
