--- Go.
---
--- Starting a server asks the image nothing (`resolve`): gopls finds the
--- toolchain on the image's `PATH` itself. What `resolve` does own is where
--- gopls and `go` keep their caches, below.
---
--- `introspect` is one `go env -json` round trip against the image's own
--- toolchain. Every value is what that `go` reports, never a path rift
--- assembled: `GOROOT` and `GOMODCACHE` in particular move with the base
--- image and with `GOTOOLCHAIN`, so guessing them would be wrong exactly on
--- the images that are hardest to debug.
---
--- A missing `go` is **not** an error here. It is reported by the preflight
--- in `lsp.lua`, which knows which server wanted it and why, and can say so
--- in one message instead of two.
local languages = require('rift.languages')
local log = require('rift.log')
local provision = require('rift.provision')
local run = require('rift.run')

local M = {}

M.name = 'go'

--- What `go env` is asked for.
---
--- `GOMODCACHE` is the interesting one: dependencies live there, inside the
--- image's layers rather than on the host. `GOFLAGS` is recorded
--- because `-mod=vendor` changes where gopls resolves imports from, which
--- is the first thing to look at when it resolves them wrongly.
local VARS = { 'GOMODCACHE', 'GOPATH', 'GOROOT', 'GOFLAGS', 'GOVERSION' }

--- Decode `go env -json` output into `info` fields.
---@param stdout string
---@return table? info
local function parse(stdout)
  local ok, decoded = pcall(vim.json.decode, vim.trim(stdout))
  if not ok or type(decoded) ~= 'table' then
    return nil
  end

  local info = {}
  for _, var in ipairs(VARS) do
    local value = decoded[var]
    if type(value) == 'string' and value ~= '' then
      info[var:lower()] = value
    end
  end

  -- `GOROOT` is the one value every Go toolchain reports. Without it the
  -- answer came from something that is not `go env`.
  if not info.goroot then
    return nil
  end

  return info
end

--- Where rift's cache directory for the project is mounted inside the
--- tooling container. Not under `/opt/rift`, which is the read-only binary
--- mount.
M.CACHE_DIR = '/opt/rift-gocache'

--- The caches gopls fills and where each goes under `CACHE_DIR`: gopls's
--- own file cache (type-checking results, indexes) and the Go build cache
--- its `go list` calls write to.
local CACHES = {
  { var = 'GOPLSCACHE', dir = 'gopls' },
  { var = 'GOCACHE', dir = 'go-build' },
}

--- Keep gopls's caches between starts.
---
--- A tooling container lives as long as one Neovim, and both caches default
--- to the user cache directory inside it, so every start type-checked the
--- project from nothing. Kept, the first answer at 9,000 files went from
--- 9.2 s to 6.7 s (measured with a Docker volume, 2026-10-03).
---
--- So rift points them at a directory in its **host cache**, keyed by
--- project and platform, as it does cargo's build directory. Nothing lands
--- in the project or in the app container. The rest of the environment --
--- `GOFLAGS`, `GOPATH` and friends -- is the image's own and arrives through
--- the app's env file.
---
--- A cache the app's environment already places is left where it is: the
--- developer decided, perhaps on a volume their builds share.
---@param _cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return table resolved partial: `env` and `info`
function M.resolve(_cfg, app, root)
  local env = {}
  for _, cache in ipairs(CACHES) do
    local configured = languages.env(app, cache.var)
    if not configured or configured == '' then
      env[cache.var] = M.CACHE_DIR .. '/' .. cache.dir
    end
  end

  if next(env) == nil then
    return { env = env, workdir = root, info = { extra_mounts = {} } }
  end

  -- Scoped by platform: an amd64 image under emulation and a native arm64
  -- one build for different targets.
  local host = provision.project_dir('gocache', root, (app.platform or 'unknown'):gsub('/', '-'))
  return {
    env = env,
    workdir = root,
    info = { extra_mounts = { { source = host, dst = M.CACHE_DIR } } },
  }
end

--- What the image's `go` reports about itself.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return table info `go` (nil when there is none), and the `VARS` it reports,
---  lowercased
function M.introspect(cfg, app, root)
  local args = { 'env', '-json' }
  vim.list_extend(args, VARS)

  local stdout, err = run.probe(cfg, app, root, 'go', args)

  if stdout then
    local info = parse(stdout)
    if info then
      info.go = 'go'
      return info
    end
    log.debug('rift: `go env -json` returned unparseable output: ' .. stdout)
  else
    log.debug('rift: go probe failed: ' .. tostring(err))
  end

  return {}
end

return M
