--- ts_ls — `typescript-language-server`, the LSP wrapper around the
--- project's own `tsserver`. nvim-lspconfig's name for it, so a config that
--- enables `ts_ls` is taken over and run in the container like any other.
---
--- The answer whenever `tsc` cannot be used, which in practice means a
--- project on TypeScript 6 or older: `tsc --lsp` arrived in 7, and running
--- 7's compiler against a 5.x project reports diagnostics the project's own
--- CI disagrees with. `languages/javascript.lua` decides between the two;
--- this adapter never has to know which case it is in.
---
--- **It runs the project's TypeScript, never its own.** It ships none, and
--- loads `tsserver` from the project's `node_modules`: measured against
--- 6.0.2 on a project pinned to 5.8.3, it logs `Using Typescript version
--- (workspace) 5.8.3` and runs that `tsserver.js`. So the version is right by
--- construction. The cost is that a project with no `typescript` gets no
--- server -- `initialize` fails with "Could not find a valid TypeScript
--- installation" -- which is why the version rule never picks it there.
---
--- It replaced `vtsls` in 0.1.6. `vtsls` 0.3.0 declares its dependencies
--- rather than bundling them, so it could not start from one tarball, and
--- installing them meant trusting 18 packages from five publishers. This is
--- one package with no dependencies at all.
local adapters = require('rift.adapters.lsp')

local M = {}

M.name = 'ts_ls'
M.languages = { 'javascript' }
M.filetypes = { 'javascript', 'javascriptreact', 'typescript', 'typescriptreact' }

--- Behind `tsc`, and reached deliberately rather than by rank whenever the
--- project's TypeScript rules `tsc` out. See `languages/javascript.lua`.
M.role = 'primary'
M.priority = 2

M.provision = {
  kind = 'js_bundle',
  npm = 'typescript-language-server',
  -- What the package's own `bin` map points `typescript-language-server` at.
  entry = 'lib/cli.mjs',
  -- Every js_bundle runs node; the bundle is its first argument.
  bin = 'node',
  -- **Pinned**, unlike the other servers rift installs: what runs is the
  -- tarball named here and nothing else, checked against the sha512 the
  -- registry published for it (npm's `dist.integrity`, as hex), so a release
  -- published later -- or a tarball swapped under this one -- is never
  -- picked up. `:RiftUpdate` leaves it alone, and `overrides.ts_ls.version`
  -- is ignored with a warning. Bump it in a reviewed commit, to a release at
  -- least two weeks old whose npm provenance verifies (`npm audit
  -- signatures` in a throwaway container).
  --
  -- 6.0.2: published 2026-10-09 by GitHub Actions with provenance; no
  -- dependencies, no install scripts; needs Node >= 22.22.2 (rift's is
  -- 24.21.0).
  pin = {
    version = '6.0.2',
    tarball = 'https://registry.npmjs.org/typescript-language-server/-/'
      .. 'typescript-language-server-6.0.2.tgz',
    sha512 = '3e1ed097ec64509bcc6a69e487587e68a3fa1f12d1ee5ad621890f9fdfcb641'
      .. '909749660b488fb3a856190362d43bcc53d33e6a991ce557694286cb3f4cdaad5',
  },
}

--- Nothing from the image: Node arrives on the mount, and the TypeScript
--- comes from the project's `node_modules`, which is a *project*
--- dependency rather than an image one.
M.requires = {}

--- Built on `vscode-languageserver`, which watches the client pid. Measured
--- against 6.0.2: given a `processId` outside its namespace it exits 1 after
--- 3.5s; given `null` it was still running after 20s.
M.watches_client_pid = true

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  return adapters.config(ctx, M, { args = { ctx.entry, '--stdio' } })
end

return M
