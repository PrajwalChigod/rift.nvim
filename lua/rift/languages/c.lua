--- C toolchain introspection, shared with C++ (`languages/cpp.lua` sets the
--- compiler and inherits everything else).
---
--- Two facts matter here, and neither comes from the toolchain the way
--- Python's `sys.path` or Go's `GOMODCACHE` do:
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

--- The compiler this module probes. `cpp.lua` overrides it.
M.compiler = 'cc'

--- Where a compilation database is conventionally generated, relative to the
--- project root. CMake writes it to the build directory; `bear` and meson
--- put it at the root.
local BUILD_DIRS = { '.', 'build', 'out', 'cmake-build-debug' }

--- Where clangd's background index is written.
---
--- clangd persists it to `<project>/.cache/clangd/index/`, and no flag moves
--- it -- verified against 22.1.6, whose `--help` offers `--background-index`
--- with no path option at all. Under path parity that directory is the
--- developer's own, so rift mounts one of its own over it and the index
--- lands in the host cache instead.
---
--- Docker creates the mountpoint, so two **empty** directories appear in the
--- project (`.cache/clangd`). Nothing is ever written into them, and git
--- does not track empty directories, so nothing reaches the repo.
---@param root string host project path
---@return string host_dir
function M.index_dir(root)
  -- Not scoped by platform: an index is derived from the source, not from
  -- the target triple, so an amd64 and an arm64 container can share one.
  return provision.project_dir('index', root)
end

--- Where clangd writes inside the container -- the path it would have used
--- anyway, which is the point of mounting over it.
---@param root string host project path
---@return string
function M.index_mount(root)
  return root .. '/.cache/clangd'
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

--- The shared implementation, parameterised by the compiler to ask about.
---
--- Explicit rather than read off `M`, because `cpp.lua` copies these
--- functions and they would still close over *this* module's table -- so a
--- `M.compiler` here would always say `cc`, however the caller was reached.
---@param lang string `c` or `cpp`
---@param compiler string
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return table resolved partial: `env` and `info`
function M.resolve_for(lang, compiler, cfg, app, root)
  local info = {
    compile_commands = compile_commands(cfg, lang, root),
    extra_mounts = {
      { source = M.index_dir(root), dst = M.index_mount(root) },
    },
  }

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

  local stdout, err = run.probe(cfg, app, root, compiler, { '--version' })
  if stdout then
    info.compiler = compiler
    -- First line, which is where every cc/c++ puts its identity.
    info.compiler_version = vim.trim((stdout:gsub('\n.*', '')))
  else
    log.debug(string.format('rift: %s probe failed: %s', compiler, tostring(err)))
  end

  -- `env` stays empty: clangd takes its flags from the compilation database
  -- and its own builtin headers from the mount.
  return { env = {}, workdir = root, info = info }
end

---@param cfg table
---@param app table
---@param root string
---@return table
function M.resolve(cfg, app, root)
  return M.resolve_for(M.name, M.compiler, cfg, app, root)
end

return M
