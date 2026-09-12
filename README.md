# rift.nvim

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

## Requirements

- Neovim 0.12+ (rift uses `vim.lsp.config`/`vim.lsp.enable` and never calls
  nvim-lspconfig)
- A `docker` CLI that can reach a daemon — Docker Desktop, colima, podman or a
  remote engine
- A container for the project. It need not bind-mount the project, and need
  not be running.

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ 'PrajwalChigod/rift.nvim', opts = {} }
```

`setup()` is optional — the commands exist either way. It enables connecting
automatically at startup for projects that are already bound.

## Use

| Command | |
|---|---|
| `:RiftInit [container]` | Bind this project to a container. Run once; it discovers via compose or bind mounts, and asks rather than guessing. |
| `:RiftConnect` | The everyday verb. Idempotent, runs itself at startup, follows your container across restarts and rebuilds, cleans up strays. |
| `:RiftDisconnect[!]` | Stop rift's servers. With `!`, forget the binding too. |

`:checkhealth rift` and `:checkhealth rift.lsp` explain anything that is not
working.

## Footprint

- **Host** — a cache under `stdpath('cache')/rift/`
- **Project** — one `.rift.json`, which rift offers to add to
  `.git/info/exclude` rather than the shared `.gitignore`
- **Your container** — nothing. rift never writes into it, and never recreates
  it.
- **The repo** — nothing. No Dockerfile, Compose, `.dockerignore` or
  `devcontainer.json` changes, so there is nothing for a reviewer to reject.

One container per running server appears in `docker ps`, named
`rift-<project>-<server>-<nvim-pid>`. It uses your app image's layers, so it
costs almost no disk, and it dies when Neovim closes its stdin.

## Servers

| Language | Server |
|---|---|
| Python | [`ty`](https://github.com/astral-sh/ty), [`pyright`](https://github.com/microsoft/pyright), [`basedpyright`](https://github.com/detachhead/basedpyright), [`ruff`](https://github.com/astral-sh/ruff) |
| Go | [`gopls`](https://github.com/golang/tools/tree/master/gopls) |
| JavaScript / TypeScript | [`tsc`](https://www.typescriptlang.org/), [`vtsls`](https://github.com/yioneko/vtsls), [`biome`](https://biomejs.dev/) |
| Rust | [`rust-analyzer`](https://github.com/rust-lang/rust-analyzer) |

rift installs the build that matches your image's C library where that
matters — `rust-analyzer` ships no static binary, and its musl and glibc
releases each fail to start on the other's image.

`ruff` and `biome` lint and format rather than complete, so they attach
alongside a type checker rather than instead of one — and only when you ask
for them, in `.rift.json` or by enabling them in Neovim. More servers are being added. Each is delivered from a host cache and mounted
read-only into the tooling container — nothing is ever installed into your
image.

`gopls` is the first server that needs something from your image: it resolves
dependencies by shelling out to `go list`, so the image must carry the Go
toolchain. rift checks before attaching, and if you have bound the
runtime-only stage of a multi-stage build it says so and names the other
compose services you could bind instead. `rust-analyzer` is checked the same
way, for `cargo`.

Rust also *writes*: `rust-analyzer` diagnoses by running `cargo check`. rift
points it at a build directory in its own host cache rather than your
project's `target/`, so a `cargo build` on the host and the server in the
container never clobber each other's artifacts — and the cache survives a
`docker compose down -v`, so the cold check is paid once.

For JavaScript and TypeScript, rift picks the server from **the TypeScript
your project depends on**, because with TypeScript 7 the server *is* the
compiler — `tsc --lsp` is a single static binary that needs no Node at all.
A project on 7 or newer gets `tsc` at its own exact version; anything older
gets `vtsls`, which loads the project's own `tsserver`. Running 7's compiler
against a project pinned to 5.x would report diagnostics your CI disagrees
with, which is why rift does not.

A `node_modules` on a named volume works: rift mounts that volume a second
time at your project's path, so the server resolves imports the same way the
app container does.

`biome` is the one server that needs somewhere to write: `biome lsp-proxy`
runs a daemon that opens a log directory before it will answer, and does not
create one. rift supplies it as a writable bind mount out of the host cache,
at `/opt/rift-state/biome` — `/opt/rift` itself stays read-only, nothing is
written into your container, and nothing needs a shell, so it still works on
a distroless image. Those logs are one file per hour of use and biome removes
none of them, so rift prunes anything older than a week on each connect.

## Compared with devcontainers

devcontainer-based plugins own the container lifecycle: they build and start
one from `devcontainer.json`. rift is the Neovim equivalent of VS Code's
*Attach to Running Container* — it takes the container you already have and
puts tooling next to it.

## Documentation

`:h rift.nvim`
