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

--- The only Rust server.
M.role = 'primary'
M.priority = 1

M.provision = {
  kind = 'static_binary',
  repo = 'rust-lang/rust-analyzer',
  -- A bare gzipped executable, not a tarball -- and, unlike every other
  -- `static_binary` rift delivers, **not static**. Measured 2026-09-12
  -- against the 2026-09-07 release: all three Linux assets are dynamically
  -- linked, the glibc ones against `ld-linux`, the musl one against
  -- `ld-musl` *and* `libgcc_s.so.1`. Neither runs on the other's image, and
  -- the wrong one fails to exec at all -- exit 127, which is
  -- indistinguishable from a missing binary.
  --
  -- So the asset follows the image's C library rather than a rule of thumb.
  -- `x86_64` has both builds; `aarch64` has only glibc, so an arm64 musl
  -- image is the one combination rift cannot serve, and it says so rather
  -- than handing over a binary that cannot start.
  asset = function(platform)
    if platform.libc == 'musl' then
      if platform.arch_name ~= 'x86_64' then
        return nil,
          string.format(
            'rust-analyzer publishes no musl build for %s, and this image has no glibc. '
              .. 'Bind a glibc-based image (the `rust:1`/`rust:1-slim` Debian variants) '
              .. 'instead of an Alpine one.',
            platform.arch_name
          )
      end
      return string.format('rust-analyzer-%s-unknown-linux-musl.gz', platform.arch_name)
    end

    return string.format('rust-analyzer-%s-unknown-linux-gnu.gz', platform.arch_name)
  end,
  -- Neither build is static, so a cached artifact from a project on the
  -- other C library must not be reused: see `provision.wrong_libc`.
  libc_sensitive = true,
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
      extra_mounts = ctx.extra_mounts,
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
