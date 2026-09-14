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
local provision = require('rift.provision')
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

  -- Scoped by platform as well as project: an amd64 image under Rosetta and
  -- a native arm64 one produce artifacts for different targets, and sharing
  -- one directory between them would make every switch a full rebuild.
  return provision.project_dir('target', root, (app.platform or 'unknown'):gsub('/', '-'))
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

  local stdout, err = run.probe(cfg, app, root, 'rustc', { '--print', 'sysroot' })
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
