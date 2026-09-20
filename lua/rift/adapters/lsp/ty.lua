--- ty (Astral) — a single static Rust binary, so it runs straight from the
--- read-only `/opt/rift` mount with nothing else needed in the image. That
--- is why it is the first target: no toolchain, no `requires`, no client
--- pid watchdog.
local adapters = require('rift.adapters.lsp')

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
  -- Every release asset has a `.sha256` beside it.
  checksum = 'sha256_file',
  bin = 'ty',
}

--- Nothing: ty resolves imports itself rather than shelling out to the
--- project's build tools, so a runtime-only image is fine.
M.requires = {}

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  return adapters.config(ctx, M, { args = { 'server' } })
end

return M
