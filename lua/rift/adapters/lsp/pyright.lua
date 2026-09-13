--- pyright — a JS bundle, so it arrives with a static Node beside it and
--- needs nothing at all from the app image.
---
--- The one thing it does need is `processId` nulled: pyright is built on
--- `vscode-languageserver`, which watches the client pid and exits when it
--- cannot see it -- and the host pid is not in the container's namespace.
local adapters = require('rift.adapters.lsp')
local js_bundle = require('rift.provision.js_bundle')
local run = require('rift.run')

local M = {}

M.name = 'pyright'
M.languages = { 'python' }
M.filetypes = { 'python' }

--- Behind `ty` only because `ty` needs nothing from the image and starts
--- faster. A user who has pyright enabled in their own config still gets
--- pyright: what this ranks is rift's guess, not their decision.
M.role = 'primary'
M.priority = 2

M.provision = {
  kind = 'js_bundle',
  npm = 'pyright',
  -- What the package's own `bin` map points `pyright-langserver` at.
  entry = 'langserver.index.js',
  -- Every js_bundle runs node; the bundle is its first argument.
  bin = 'node',
}

--- Nothing: pyright resolves imports itself rather than shelling out to the
--- project's build tools, so a runtime-only image is fine.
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
    before_init = function(params)
      params.processId = vim.NIL
    end,
    settings = vim.deepcopy(adapters.overrides(ctx.cfg, M.name).settings or {}),
  }
end

return M
