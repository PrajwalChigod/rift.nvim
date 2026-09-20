--- ruff — lint, format and code actions, and nothing else: it has no
--- completions and is meant to run *alongside* a type checker rather than
--- instead of one.
---
--- A single musl-static Rust binary, like `ty`, so it runs straight from the
--- read-only mount on Alpine, Debian and `scratch` alike.
local adapters = require('rift.adapters.lsp')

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
  -- Every release asset has a `.sha256` beside it.
  checksum = 'sha256_file',
  bin = 'ruff',
}

M.requires = {}

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  return adapters.config(ctx, M, { args = { 'server' } })
end

return M
