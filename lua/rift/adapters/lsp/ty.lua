--- ty (Astral) — a single static Rust binary, so it runs straight from the
--- read-only `/opt/rift` mount with nothing else needed in the image. That
--- is why it is the first target: no toolchain, no `requires`, no
--- `before_init` fixups.
local adapters = require('rift.adapters.lsp')
local run = require('rift.run')

local M = {}

M.name = 'ty'
M.languages = { 'python' }
M.filetypes = { 'python' }

--- The default Python checker: no toolchain, no Node, one static binary.
--- `ruff` attaches beside it rather than instead of it.
M.role = 'primary'
M.priority = 1

M.provision = {
  kind = 'static_binary',
  repo = 'astral-sh/ty',
  asset = 'ty-%s-unknown-linux-musl.tar.gz',
  bin = 'ty',
}

--- Nothing: ty resolves imports itself rather than shelling out to the
--- project's build tools, so a runtime-only image is fine.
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
    -- The host path, both sides: the project is mounted at itself, so the
    -- root the server reports back is one the editor already understands.
    root_dir = ctx.root,
    filetypes = M.filetypes,
    settings = vim.deepcopy(adapters.overrides(ctx.cfg, M.name).settings or {}),
  }
end

return M
