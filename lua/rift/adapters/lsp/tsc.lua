--- tsc — TypeScript 7's own language server, `tsc --lsp --stdio`.
---
--- The compiler was ported to Go and shipped as mainline `tsc` in TypeScript
--- 7.0 (GA 2026-07-08), which makes it the best fit rift has for this
--- language: a single statically linked binary that runs from the read-only
--- mount with **no `node` at all**, on Alpine, Debian and distroless alike.
--- The `@typescript/native-preview` (`tsgo`) preview it grew out of is
--- superseded and its repo archived; there is no adapter for it.
---
--- Two things make it unlike `ty` or `gopls`:
---
--- **The version is the project's, not rift's.** This server *is* the
--- compiler, so running 7.0.2 against a project pinned to 5.6 would report
--- diagnostics the project's own CI disagrees with. `M.version` takes the
--- version from the resolved toolchain, and `languages/javascript.lua`
--- refuses to pick this adapter at all below 7.
---
--- **It is not a lone binary.** It reads bundled `.d.ts` files from beside
--- itself, so the `npm_binary` kind links the whole package directory and
--- the entrypoint is `/opt/rift/ts/tsc`. See `provision/npm_binary.lua`.
local adapters = require('rift.adapters.lsp')
local run = require('rift.run')

local M = {}

M.name = 'tsc'
M.languages = { 'javascript' }
M.filetypes = { 'javascript', 'javascriptreact', 'typescript', 'typescriptreact' }

--- The primary for this language since TypeScript 7 went GA. Note that
--- `languages/javascript.lua` decides between this and `vtsls` on the
--- project's own TypeScript version *before* priority is consulted: a
--- project pinned below 7 cannot run this server at all.
M.role = 'primary'
M.priority = 1

M.provision = {
  kind = 'npm_binary',
  -- `%s` is the npm architecture: `x64` or `arm64`.
  npm = '@typescript/typescript-linux-%s',
  -- The platform packages are not what anyone pins; the wrapper is, and they
  -- are published in lockstep with it.
  version_from = 'typescript',
  dir = 'ts',
  subdir = 'lib',
  bin = 'tsc',
}

--- Nothing. `node` is what rift uses to *discover* which TypeScript the
--- project depends on, but the server itself is a static binary that needs
--- no runtime at all -- so an image without `node` is not a reason to refuse
--- the attach, it is a reason to fall back to the latest release. The
--- version rule in `languages/javascript.lua` already routes such a project
--- to vtsls by default; a developer who names `tsc` explicitly gets it.
M.requires = {}

--- Install the version the project itself depends on.
---
--- `provision.ensure` still lets an explicit `.rift.json` pin win over this:
--- a developer who pinned a version made a decision, and this is an
--- inference from the project, however good one.
---@param resolved rift.Resolved
---@return string? version
function M.version(resolved)
  return (resolved.info or {}).typescript
end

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
      args = { '--lsp', '--stdio' },
      env = ctx.resolved.env,
      name = ctx.name,
      bin_mount = ctx.bin_mount,
      extra_mounts = ctx.extra_mounts,
    }),
    root_dir = ctx.root,
    filetypes = M.filetypes,
    -- `tsc` watches the client pid too, despite being a Go binary rather
    -- than a `vscode-languageserver` one -- the watchdog is its own, not the
    -- framework's. Measured against 7.0.2: given a `processId` that is not
    -- in its namespace it prints `Parent process <pid> has exited, shutting
    -- down.` and exits 1 after 5.3s; given `null` it was still running after
    -- 30s. The host pid is never in the container's namespace, so without
    -- this every client dies seconds after attaching and rift relaunches it
    -- until the retry budget runs out.
    before_init = function(params)
      params.processId = vim.NIL
    end,
    settings = vim.deepcopy(adapters.overrides(ctx.cfg, M.name).settings or {}),
  }
end

return M
