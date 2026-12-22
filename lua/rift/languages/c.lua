--- C and C++, shared (`languages/cpp.lua` sets the language and inherits
--- everything else).
---
--- Two facts matter here, and neither needs a container:
---
--- **Where the compilation database is.** clangd resolves every include and
--- every flag through `compile_commands.json`. Without one it falls back to
--- guessed flags and reports errors the project's own build does not have,
--- so rift finds it and says so when it cannot. Looked for **on the host**:
--- path parity means the bind mount is the same files, and a host `stat` is
--- free where a container probe is not.
---
--- **Where the background index goes.** See `index_dir`.
local log = require('rift.log')
local provision = require('rift.provision')
local run = require('rift.run')

local M = {}

M.name = 'c'

--- Where a compilation database is conventionally generated, relative to the
--- project root. CMake writes it to the build directory; `bear` and meson
--- put it at the root.
local BUILD_DIRS = { '.', 'build', 'out', 'cmake-build-debug' }

--- Where clangd's background index is written.
---
--- clangd persists it to `.cache/clangd/index/` **beside the
--- `compile_commands.json` it reads** (see `index_mount`), and no flag moves
--- it -- verified against 22.1.6, whose `--help` offers `--background-index`
--- with no path option at all. Under path parity that directory is the
--- developer's own, so rift mounts one of its own over it and the index
--- lands in the host cache instead.
---
--- The mountpoint is two **empty** directories in the project
--- (`.cache/clangd`, in the build directory when the database is there).
--- Nothing is ever written into them, and git does not track empty
--- directories, so nothing reaches the repo. rift creates them itself, as
--- the developer: see `resolve_for`.
---@param root string host project path
---@return string host_dir
function M.index_dir(root)
  -- Not scoped by platform: an index is derived from the source, not from
  -- the target triple, so an amd64 and an arm64 container can share one.
  return provision.project_dir('index', root)
end

--- The directory clangd stores its shards in: `index/` inside the mount.
---
--- rift creates it, as the developer, before clangd can. clangd creates it
--- otherwise, as the container's user -- root, in most images -- with mode
--- 0750 (LLVM's `create_directories` default, 0770, under the container's
--- umask). On Docker Desktop and OrbStack file sharing hands every file to
--- the developer, so nobody noticed. On a native Linux engine the developer
--- then can neither read the shards nor delete them: `:RiftCleanup` and a
--- plain `rm -rf` fail on the directory (RIFT-3; seen on a GitHub runner
--- 2026-12-22 as "clangd saves no shards", which was the runner's user
--- failing to list a root-only directory).
---
--- Made the developer's, and writable by any uid like `index_dir`: clangd
--- still writes its shards as the container's user, but into a directory
--- the developer owns, so they can be read and removed. A directory an older
--- rift left behind, owned by root, is left as it is: clangd keeps using it.
---@param root string host project path
---@return string host_dir
function M.storage_dir(root)
  local dir = M.index_dir(root) .. '/index'
  if not vim.uv.fs_stat(dir) then
    run.mkdir(dir)
    vim.uv.fs_chmod(dir, 511) -- 0777
  end
  return dir
end

--- Where clangd writes inside the container -- the path it would have used
--- anyway, which is the point of mounting over it.
---
--- That is the directory of the compilation database, not the project root:
--- clangd keeps one index per database, beside it. With
--- `--compile-commands-dir=<project>/build` -- every CMake project -- it
--- writes `<project>/build/.cache/clangd/index/` (verified 2026-11-06,
--- 22.1.6, abseil-cpp), so a mount at the root stayed empty while the index
--- went into the developer's build directory. Without a database clangd has
--- no project to index; the root is as good as anywhere.
---@param root string host project path
---@param db_dir string? the directory holding `compile_commands.json`
---@return string
function M.index_mount(root, db_dir)
  return (db_dir or root) .. '/.cache/clangd'
end

--- The compilation database for this project, or nil.
---@param cfg table
---@param lang string `c` or `cpp`: whose `build_dir` to read first
---@param root string host project path
---@return string? dir the directory holding `compile_commands.json`
local function compile_commands(cfg, lang, root)
  -- A C++-only project writes `languages.cpp`; a mixed one may set it once
  -- under `c` for both.
  local configured = vim.tbl_get(cfg, 'languages', lang, 'build_dir')
    or vim.tbl_get(cfg, 'languages', 'c', 'build_dir')
  local candidates = type(configured) == 'string' and configured ~= '' and { configured }
    or BUILD_DIRS

  for _, rel in ipairs(candidates) do
    local dir = rel == '.' and root or (root .. '/' .. rel)
    if vim.fn.filereadable(dir .. '/compile_commands.json') == 1 then
      return dir
    end
  end
  return nil
end

--- The shared implementation, parameterised by the language.
---
--- Explicit rather than read off `M`, because `cpp.lua` copies these
--- functions and they would still close over *this* module's table -- so a
--- `M.name` here would always say `c`, however the caller was reached.
---
--- Asks the image nothing. A `cc --version` probe used to record the
--- compiler, which nothing read; it cost a container on every start.
---@param lang string `c` or `cpp`
---@param cfg table
---@param root string host project path
---@return table resolved partial: `env` and `info`
function M.resolve_for(lang, cfg, root)
  local db_dir = compile_commands(cfg, lang, root)
  local mount = M.index_mount(root, db_dir)
  local info = {
    compile_commands = db_dir,
    extra_mounts = {
      { source = M.index_dir(root), dst = mount },
    },
  }

  -- Created here, as the developer, before Docker gets to it. A native Linux
  -- daemon creates a missing mountpoint as root, inside the developer's own
  -- build directory, and a plain `rm -rf build` then fails on it
  -- (verified 2026-11-14, Docker 27.5). An existing directory is mounted
  -- over as it is.
  run.mkdir(mount)
  M.storage_dir(root)

  if not info.compile_commands then
    log.warn(
      string.format(
        'rift: no compile_commands.json under %s, so clangd will guess compiler flags and '
          .. 'may report errors your build does not. Generate one with '
          .. '`-DCMAKE_EXPORT_COMPILE_COMMANDS=ON` or `bear -- make`, or set '
          .. '`languages.%s.build_dir` in .rift.json.',
        root,
        lang
      )
    )
  end

  -- `env` stays empty: clangd takes its flags from the compilation database
  -- and its own builtin headers from the mount.
  return { env = {}, workdir = root, info = info }
end

---@param cfg table
---@param _app table
---@param root string
---@return table
function M.resolve(cfg, _app, root)
  return M.resolve_for(M.name, cfg, root)
end

return M
