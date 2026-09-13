--- gopls — the first server that needs something from the app image.
---
--- gopls does not resolve imports itself: it shells out to the Go build
--- system (`go list`, `go env`) for the module graph, the module cache and
--- the standard library. That makes the image's own toolchain a hard
--- dependency, declared in `requires` and preflighted before rift attaches.
--- A runtime-only multi-stage image -- the final `FROM alpine` with just a
--- compiled binary in it -- has no `go`, and the honest answer there is to
--- refuse and point at the build stage rather than attach a server that
--- will report every import as broken.
---
--- Delivery is `go_install` rather than `static_binary` because
--- `golang/tools` publishes source tags only; there is no release binary to
--- download. See `provision/go_install.lua`.
local adapters = require('rift.adapters.lsp')
local run = require('rift.run')

local M = {}

M.name = 'gopls'
M.languages = { 'go' }
M.filetypes = { 'go', 'gomod', 'gowork', 'gotmpl' }

--- The only Go server that matters.
M.role = 'primary'
M.priority = 1

M.provision = {
  kind = 'go_install',
  module = 'golang.org/x/tools/gopls',
  bin = 'gopls',
  -- Only the floor, not the version gopls is built with: `GOTOOLCHAIN=auto`
  -- in the builder fetches whatever the module's `go.mod` asks for, so this
  -- pin does not have to be chased every time gopls raises its minimum.
  builder_image = 'golang:1.25-alpine',
}

M.requires = {
  { bin = 'go', why = 'gopls resolves dependencies via `go list`' },
}

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  return {
    cmd = run.argv(ctx.cfg, {
      app = ctx.app,
      project = ctx.root,
      -- gopls speaks LSP over stdio with no subcommand.
      entrypoint = ctx.server_bin,
      args = {},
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
