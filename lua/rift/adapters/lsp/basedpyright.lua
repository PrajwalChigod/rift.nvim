--- basedpyright — pyright's fork: stricter defaults, inlay hints, and the
--- same bundle shape, down to the entry script its `bin` map points at.
---
--- A separate file rather than a parameterised pyright, because the registry
--- discovers adapters by globbing this directory: one server, one file, and
--- nothing to register.
local adapters = require('rift.adapters.lsp')
local js_bundle = require('rift.provision.js_bundle')

local M = {}

M.name = 'basedpyright'
M.languages = { 'python' }
M.filetypes = { 'python' }

--- Behind `pyright`, which it is a fork of. The pairing is common -- a
--- basedpyright user often leaves the original enabled too -- and it is
--- exactly the case the one-primary rule exists for.
M.role = 'primary'
M.priority = 3

M.provision = {
  kind = 'js_bundle',
  npm = 'basedpyright',
  entry = 'langserver.index.js',
  bin = 'node',
}

M.requires = {}

--- Same reason as pyright: it is the same `vscode-languageserver` client
--- pid watchdog, and the host pid is not in the container's namespace.
M.watches_client_pid = true

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  return adapters.config(ctx, M, { args = { js_bundle.entry_path(M.provision), '--stdio' } })
end

return M
