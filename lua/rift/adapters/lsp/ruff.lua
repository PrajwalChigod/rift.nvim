--- ruff — lint, format and code actions, and nothing else: it has no
--- completions and is meant to run *alongside* a type checker rather than
--- instead of one.
---
--- A single musl-static Rust binary, like `ty`, so it runs straight from the
--- read-only mount on Alpine, Debian and `scratch` alike.
local adapters = require('rift.adapters.lsp')
local run = require('rift.run')

local M = {}

M.name = 'ruff'
M.languages = { 'python' }
M.filetypes = { 'python' }

--- Auxiliary: lint and format only, so it attaches *beside* whichever
--- checker won rather than competing with one.
M.role = 'auxiliary'
M.priority = 3

M.provision = {
  kind = 'static_binary',
  repo = 'astral-sh/ruff',
  asset = 'ruff-%s-unknown-linux-musl.tar.gz',
  bin = 'ruff',
}

M.requires = {}

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  return {
    cmd = run.argv(ctx.cfg, {
      app = ctx.app,
      project = ctx.root,
      entrypoint = ctx.server_bin,
      args = { 'server' },
      env = ctx.resolved.env,
      name = ctx.name,
      bin_mount = ctx.bin_mount,
      extra_mounts = ctx.extra_mounts,
    }),
    root_dir = ctx.root,
    filetypes = M.filetypes,
    settings = vim.deepcopy(adapters.overrides(ctx.cfg, M.name).settings or {}),
  }
end

return M
