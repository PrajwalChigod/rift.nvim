--- vtsls — tsserver wrapped from the VS Code extension, delivered as a JS
--- bundle with a static Node beside it.
---
--- No longer the primary for this language: TypeScript 7's own `tsc --lsp`
--- is a static binary that needs no Node and is where the work is happening.
--- vtsls stays because it is the answer whenever `tsc` is not usable, and
--- those cases are real:
---
--- * a project pinned to TypeScript 6 or older -- `--lsp` arrived in 7, and
---   running 7's compiler against a 5.x project would report diagnostics the
---   project's own CI disagrees with;
--- * Vue, Svelte, Astro, Angular and MDX toolchains, which need the public
---   compiler API that TypeScript 7.0 does not ship until 7.1;
--- * `refactor.*` code actions -- extract-to-function and move-to-new-file
---   are not in `tsc` 7.0.2, and tsserver has had them for years.
---
--- `languages/javascript.lua` decides between the two; this adapter never
--- has to know which case it is in.
local adapters = require('rift.adapters.lsp')
local js_bundle = require('rift.provision.js_bundle')
local run = require('rift.run')

local M = {}

M.name = 'vtsls'
M.languages = { 'javascript' }
M.filetypes = { 'javascript', 'javascriptreact', 'typescript', 'typescriptreact' }

--- Behind `tsc`, and reached deliberately rather than by rank whenever
--- the project's TypeScript rules `tsc` out. See `languages/javascript.lua`.
M.role = 'primary'
M.priority = 2

M.provision = {
  kind = 'js_bundle',
  npm = '@vtsls/language-server',
  -- What the package's own `bin` map points `vtsls` at.
  entry = 'bin/vtsls.js',
  -- Every js_bundle runs node; the bundle is its first argument.
  bin = 'node',
}

--- Nothing from the image: the bundle and its runtime both arrive on the
--- mount. It resolves the project's own `typescript` from `node_modules`,
--- which is a *project* dependency rather than an image one.
M.requires = {}

--- Whether the server exits when it cannot see the client pid, so rift must
--- null `processId`. A property of the server, never of its language or its
--- delivery kind: see `inject`.
M.watches_client_pid = true

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  local overrides = adapters.overrides(ctx.cfg, M.name)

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
    -- vtsls is built on `vscode-languageserver`, which watches the client pid
    -- and exits when it cannot see it. The host pid is not in the container's
    -- namespace, so it would exit seconds after every attach.
    before_init = function(params)
      params.processId = vim.NIL
    end,
    settings = vim.deepcopy(overrides.settings or {}),
  }
end

return M
