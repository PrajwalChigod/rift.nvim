--- basedpyright — pyright's fork: stricter defaults, inlay hints, and the
--- same bundle shape, down to the entry script its `bin` map points at.
---
--- A separate file rather than a parameterised pyright, because the registry
--- discovers adapters by globbing this directory: one server, one file, and
--- nothing to register.
local adapters = require('rift.adapters.lsp')
local js_bundle = require('rift.provision.js_bundle')
local run = require('rift.run')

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

--- Whether the server exits when it cannot see the client pid, so rift must
--- null `processId`. A property of the server, never of its language or its
--- delivery kind: see `inject`.
M.watches_client_pid = true

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  return {
    cmd = run.argv(ctx.cfg, {
      app = ctx.app,
      project = ctx.root,
      entrypoint = ctx.server_bin,
      args = { js_bundle.entry_path(M.provision), '--stdio' },
      env = ctx.resolved.env,
      name = ctx.name,
      bin_mount = ctx.bin_mount,
      extra_mounts = ctx.extra_mounts,
    }),
    root_dir = ctx.root,
    filetypes = M.filetypes,
    -- Same reason as pyright: it is the same `vscode-languageserver` client
    -- pid watchdog, and the host pid is not in the container's namespace.
    before_init = function(params)
      params.processId = vim.NIL
    end,
    settings = vim.deepcopy(adapters.overrides(ctx.cfg, M.name).settings or {}),
  }
end

return M
