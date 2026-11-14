--- clangd — one adapter for both C and C++.
---
--- Three things make it unlike the other servers rift delivers.
---
--- **It is a directory, not a binary.** clangd resolves its bundled builtin
--- headers (`lib/clang/<ver>/include/stddef.h` and friends) relative to its
--- own location, so the whole package travels together. See
--- `provision/release_dir.lua`.
---
--- **x86_64 glibc only.** Upstream publishes exactly one Linux asset,
--- `clangd-linux-<version>.zip`, and it is glibc-linked. There is no arm64
--- Linux build and no musl build, so those images are refused with a
--- sentence rather than handed a binary that cannot exec. On Apple Silicon
--- the answer is to run the app container as `linux/amd64`, which rift
--- already supports and which Docker Desktop emulates.
---
--- **It writes.** `--background-index` persists an index to
--- `.cache/clangd/index/` beside the compilation database (`<project>/build/`
--- for CMake), with no flag to move it, so `languages/c.lua` mounts a
--- directory from the host cache over that path. The index lands in rift's
--- cache and the repo stays clean.
local adapters = require('rift.adapters.lsp')
local c = require('rift.languages.c')
local path = require('rift.path')

local M = {}

M.name = 'clangd'
--- C first: it is the language module `lsp.attach` resolves against, and the
--- two differ only in which compiler they ask the image about.
M.languages = { 'c', 'cpp' }
M.filetypes = { 'c', 'cpp', 'objc', 'objcpp', 'cuda' }

--- The only C/C++ server.
M.role = 'primary'
M.priority = 1

M.provision = {
  kind = 'release_dir',
  repo = 'clangd/clangd',
  -- The asset carries the version, not the architecture -- there is only one
  -- Linux build. `tag` is merged into the platform table by `asset_name`.
  asset = function(platform)
    if platform.arch_name ~= 'x86_64' then
      return nil,
        string.format(
          'clangd publishes no Linux %s build -- its only Linux asset is x86_64. '
            .. "Run this project's container as linux/amd64 (Docker Desktop emulates it "
            .. 'on Apple Silicon), or install clangd into the image yourself.',
          platform.arch_name
        )
    end
    if platform.libc == 'musl' then
      return nil,
        "clangd's official builds are glibc-linked and this image is musl-based (Alpine). "
          .. 'Bind a glibc image -- the Debian variants of your base image -- or install '
          .. 'clangd into the image yourself.'
    end
    return string.format('clangd-linux-%s.zip', platform.tag)
  end,
  -- clangd publishes no checksum file, so the zip is checked against the
  -- sha256 GitHub records for the asset: see `provision.release_checksum`.
  checksum = 'github_digest',
  -- Neither build is static, so a cached artifact from a project on the
  -- other C library must not be reused: see `provision.wrong_libc`.
  libc_sensitive = true,
  dir = 'clangd',
  subdir = 'bin',
  bin = 'clangd',
}

M.requires = {
  { bin = 'cc', why = 'clangd needs the system headers that come with a compiler' },
}

--- No `watches_client_pid`: measured 2026-09-12 against 22.1.6, clangd
--- answers `initialize` with a `processId` that is not in its namespace and
--- keeps running.

---@param ctx rift.lsp.Ctx
---@return table config for `vim.lsp.config()`
function M.inject(ctx)
  local info = ctx.resolved.info or {}

  local args = {
    '--background-index',
    '--clang-tidy',
    '--header-insertion=iwyu',
  }
  -- Only when there is one. Pointing clangd at a directory with no
  -- compilation database in it is worse than letting it search.
  if info.compile_commands then
    args[#args + 1] = '--compile-commands-dir=' .. info.compile_commands
  end

  -- A `compile_commands.json` generated inside the image names the app's own
  -- paths (`/src/main.c`), not the host's, because that is where the app
  -- built. clangd then reports everything it indexes or reads under that path:
  -- `gd` answers `/src/util.c`, references list the file twice, and the shim
  -- opens a read-only fetched copy instead of the file the developer edits.
  --
  -- clangd's `--path-mappings` translates between the paths the editor uses
  -- (the *client*, host paths under path parity) and the paths clangd sees on
  -- disk (the *server*, the app's mount destination). One pair per project
  -- mount whose destination differs from its host path re-roots the database
  -- entries onto the host, so navigation lands on the real files. Under path
  -- parity (destination == source) there is nothing to translate.
  --
  -- Added from the mount alone, not from what the database actually contains:
  -- clangd runs in the container, so a database generated there (the realistic
  -- case -- the toolchain lives only in the image) names the container paths.
  -- The one case this is imperfect for is a host-rooted database in a
  -- non-parity mount: clangd still resolves flags and `gd` correctly, but
  -- lists each reference twice. That combination is rare (a host build cannot
  -- usually run against container-only dependencies), and reading the database
  -- on every attach to detect it -- megabytes in a large project -- costs more
  -- than the cosmetic duplicate it would avoid. Revisit if it bites in practice.
  local mount = path.new(ctx.app.mounts):in_mount(ctx.root, 'host')
  if mount and mount.destination ~= mount.source then
    args[#args + 1] = string.format('--path-mappings=%s=%s', mount.source, mount.destination)
  end

  -- The index directory, mounted over `.cache/clangd` beside the database,
  -- arrives through `ctx.extra_mounts`, from `languages/c.lua`.
  return adapters.config(ctx, M, { args = args })
end

--- Where clangd's index goes, for `:checkhealth` and for tests. The layout
--- belongs to the language module; this is the pointer to it.
---@param root string
---@return string
function M.index_dir(root)
  return c.index_dir(root)
end

return M
