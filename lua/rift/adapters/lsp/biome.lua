--- biome — lint and format for JavaScript, TypeScript, JSON and CSS. The
--- JS analogue of `ruff`: no completions, no type checking, meant to attach
--- *alongside* a checker rather than instead of one. Never in the language's
--- default list; name it in `.rift.json` or enable it in Neovim.
---
--- A single musl-static Rust binary, published for both architectures, so it
--- runs from the read-only mount on Alpine, Debian and `scratch` alike and
--- needs nothing from the image.
---
--- It is, however, the one server rift runs that is **not** a lone process
--- on stdio. `biome lsp-proxy` starts a daemon and forwards to it, and the
--- daemon opens a log directory before it answers `initialize`. It does not
--- create one, so with the default path (`/root/.cache/biome/biome-logs`,
--- absent in a tooling container and unwritable anyway under `--user`) it
--- exits immediately:
---
---     Error reading the log directory/files: No such file or directory
---
--- `sh -c 'mkdir -p …'` is not an option -- the tooling container is cloned
--- from the app image, which may have no shell -- so rift supplies the
--- directory as a writable bind mount instead, which docker creates itself.
--- That is what `state = true` asks for; see `provision.state_dir`.
---
--- Verified 2026-09-12 against biome 2.5.13 on bare `alpine:3.22`: the
--- default path fails, an absent `--log-path` fails the same way, and the
--- bind-mounted one answers `initialize` with
--- `serverInfo: {"name":"biome_lsp","version":"2.5.13"}`.
local adapters = require('rift.adapters.lsp')
local run = require('rift.run')

local M = {}

M.name = 'biome'
M.languages = { 'javascript' }
M.filetypes = {
  'javascript',
  'javascriptreact',
  'typescript',
  'typescriptreact',
  'json',
  'jsonc',
  'css',
}

--- Auxiliary, like `ruff`: lint and format, no type checking, so it
--- attaches beside `tsc` or `vtsls` rather than displacing either.
M.role = 'auxiliary'
M.priority = 3

M.provision = {
  kind = 'static_binary',
  repo = 'biomejs/biome',
  -- A function, not a format string: biome spells architectures the npm way
  -- (`x64`, `arm64`) rather than the release-tarball way, and the asset is a
  -- bare binary with no extension or archive around it.
  asset = function(platform)
    return string.format('biome-linux-%s-musl', platform.arch_npm)
  end,
  bin = 'biome',
}

--- Nothing from the image: one static binary on the mount.
M.requires = {}

--- The daemon's log directory, mounted writable at `/opt/rift-state/biome`.
M.state = true

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  return {
    cmd = run.argv(ctx.cfg, {
      app = ctx.app,
      project = ctx.root,
      entrypoint = ctx.server_bin,
      -- `--log-path` must name a directory that already exists. `state_dir`
      -- created it before this argv was built, so by the time the client
      -- spawns the container the daemon has somewhere to write.
      args = { 'lsp-proxy', '--log-path=' .. ctx.state_dir },
      env = ctx.resolved.env,
      name = ctx.name,
      bin_mount = ctx.bin_mount,
      extra_mounts = ctx.extra_mounts,
    }),
    root_dir = ctx.root,
    filetypes = M.filetypes,
    -- No `before_init` nulling `processId`: that fixup is for servers built
    -- on `vscode-languageserver`, which watch the client pid and exit when
    -- they cannot see it. This is a Rust binary with no such watchdog.
    settings = vim.deepcopy(adapters.overrides(ctx.cfg, M.name).settings or {}),
  }
end

return M
