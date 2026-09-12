--- Rust toolchain introspection.
---
--- One `rustc --print sysroot` round trip against the image's own toolchain.
--- It is the only question worth a container here: rust-analyzer resolves
--- the crate graph through `cargo` on the image's `PATH`, so there is no
--- path list to assemble and nothing for rift to tell it about dependencies.
---
--- A missing `rustc` is **not** an error here. `cargo` is what the server
--- actually needs, and the preflight in `lsp.lua` is what refuses -- it
--- knows which server wanted it and why, and can say so in one message.
---
--- What this module does own is the **build directory**, below.
local languages = require('rift.languages')
local log = require('rift.log')
local run = require('rift.run')

local M = {}

M.name = 'rust'

--- Where rift's build directory is mounted inside the tooling container.
--- Deliberately not under `/opt/rift`, which is the read-only binary mount.
M.TARGET_DIR = '/opt/rift-target'

--- Whose build directory the server writes into.
---
--- rust-analyzer is not a passive reader: it runs `cargo check` for
--- diagnostics and builds proc macros and build scripts, all of which write
--- to the cargo target directory. Left alone that is `<project>/target`,
--- which under path parity is the developer's own -- so a `cargo build` on
--- the host and rift's container would overwrite each other's `debug/`
--- artifacts, each forcing the other to rebuild from scratch, and the
--- container's files would land under whatever uid the app runs as.
---
--- So rift points cargo at a directory in its **host cache** instead, keyed
--- by project and platform. That keeps the governing constraint intact --
--- nothing rift does lands in the project -- and the artifacts outlive both
--- the tooling container and a `docker compose down -v` that would wipe the
--- app container's own target directory.
---
--- An explicit `CARGO_TARGET_DIR` in the app's environment wins: the
--- developer already decided where their builds go, and rift clones their
--- runtime rather than arguing with it.
---@param app table from `container.inspect`
---@param root string host project path
---@return string? host_dir nil when the app's env already names one
local function target_dir(app, root)
  local configured = languages.env(app, 'CARGO_TARGET_DIR')
  if configured and configured ~= '' then
    return nil
  end

  -- The basename is for a human reading `docker inspect` or `du`; the digest
  -- is what makes it unique, since two checkouts may share a name. Per
  -- platform as well: an amd64 image under Rosetta and a native arm64 one
  -- produce artifacts for different targets.
  local key = string.format(
    '%s-%s',
    vim.fs.basename(vim.fs.normalize(root)):gsub('[^%w_.%-]', '-'),
    vim.fn.sha256(root):sub(1, 12)
  )
  local dir = string.format(
    '%s/target/%s/%s',
    run.cache_dir(),
    (app.platform or 'unknown'):gsub('/', '-'),
    key
  )

  vim.fn.mkdir(dir, 'p')
  -- The container runs as the app's user, whose uid need not be the host
  -- user's -- and cargo must be able to write here or every `cargo check`
  -- fails. rift's own cache directory, so the permission stays scoped to it.
  vim.uv.fs_chmod(dir, 511) -- 0777
  return dir
end

---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return table resolved partial: `env` and `info`
function M.resolve(cfg, app, root)
  local info = { cargo_home = languages.env(app, 'CARGO_HOME') }
  local env = {}

  local host_target = target_dir(app, root)
  if host_target then
    env.CARGO_TARGET_DIR = M.TARGET_DIR
    info.target_dir = M.TARGET_DIR
    info.extra_mounts = { { source = host_target, dst = M.TARGET_DIR } }
  else
    info.target_dir = languages.env(app, 'CARGO_TARGET_DIR')
    info.extra_mounts = {}
  end

  local stdout, err = languages.probe(cfg, app, root, 'rustc', { '--print', 'sysroot' })
  if stdout then
    local sysroot = vim.trim(stdout)
    if sysroot ~= '' then
      info.rustc = 'rustc'
      info.sysroot = sysroot
    else
      log.debug('rift: `rustc --print sysroot` printed nothing')
    end
  else
    log.debug('rift: rustc probe failed: ' .. tostring(err))
  end

  return { env = env, workdir = root, info = info }
end

return M
