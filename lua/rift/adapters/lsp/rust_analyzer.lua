--- rust-analyzer — one static binary from the release, plus the image's own
--- cargo.
---
--- Named `rust_analyzer`, with the underscore, because that is the name
--- Neovim and nvim-lspconfig know it by: `vim.lsp.enable('rust_analyzer')`
--- in a user's config is what `adapters.detect` looks for, and a hyphen here
--- would make rift's server and theirs two different servers.
---
--- Like gopls, it does not resolve dependencies itself -- it runs
--- `cargo metadata` for the crate graph and `cargo check` for diagnostics --
--- so the image's toolchain is a hard dependency, declared in `requires` and
--- preflighted before rift attaches. Unlike gopls, a release binary exists,
--- so delivery is an ordinary download.
---
--- Where those `cargo` runs *write* is `languages/rust.lua`'s business: it
--- hands back a `CARGO_TARGET_DIR` in rift's host cache so the server never
--- builds into the developer's own `target/`.
local adapters = require('rift.adapters.lsp')
local run = require('rift.run')

local M = {}

M.name = 'rust_analyzer'
M.languages = { 'rust' }
M.filetypes = { 'rust' }

M.provision = {
  kind = 'static_binary',
  repo = 'rust-lang/rust-analyzer',
  -- A bare gzipped executable, not a tarball. The project publishes a musl
  -- build for x86_64 only; on aarch64 the glibc one is all there is, so an
  -- arm64 Alpine image is the one combination rift cannot serve. Say it in
  -- the asset name rather than pretending both are static.
  asset = function(platform)
    local libc = platform.arch_name == 'x86_64' and 'musl' or 'gnu'
    return string.format('rust-analyzer-%s-unknown-linux-%s.gz', platform.arch_name, libc)
  end,
  bin = 'rust-analyzer',
}

M.requires = {
  { bin = 'cargo', why = 'rust-analyzer loads the crate graph via `cargo metadata`' },
}

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  return {
    cmd = run.argv(ctx.cfg, {
      app = ctx.app,
      project = ctx.root,
      -- rust-analyzer speaks LSP over stdio with no subcommand.
      entrypoint = ctx.server_bin,
      args = {},
      env = ctx.resolved.env,
      name = ctx.name,
      bin_mount = ctx.bin_mount,
      -- The cargo build directory, mounted out of rift's host cache.
      extra_mounts = ctx.resolved.info.extra_mounts,
    }),
    root_dir = ctx.root,
    filetypes = M.filetypes,
    -- No `before_init` nulling `processId`: that fixup is for servers built
    -- on `vscode-languageserver`, which watch the client pid and exit when
    -- they cannot see it. rust-analyzer is a Rust binary on `lsp-server`,
    -- which never looks at it.
    settings = vim.deepcopy(adapters.overrides(ctx.cfg, M.name).settings or {}),
  }
end

return M
