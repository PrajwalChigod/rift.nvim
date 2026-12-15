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
  -- Neither build is static, so each C library has a release directory and
  -- a link of its own (`rust-analyzer-gnu`, `rust-analyzer-musl`): see
  -- `provision.link_name`.
  libc_sensitive = true,
  bin = 'rust-analyzer',
}

M.requires = {
  {
    bin = 'cargo',
    why = 'rust-analyzer loads the crate graph via `cargo metadata`',
    -- `cargo` is usually rustup's proxy. A toolchain file naming a toolchain
    -- the image lacks would have it install that toolchain into the probe,
    -- 14-48 s, past the probe's timeout. `languages/rust.lua` says what is
    -- wrong; here it only has to be quick.
    env = { RUSTUP_AUTO_INSTALL = '0' },
  },
}

--- No `watches_client_pid`: rust-analyzer is a Rust binary on `lsp-server`,
--- which never looks at `processId`.

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  -- rust-analyzer speaks LSP over stdio with no subcommand. The cargo build
  -- directory arrives through `ctx.extra_mounts`, from `languages/rust.lua`.
  return adapters.config(ctx, M)
end

return M
