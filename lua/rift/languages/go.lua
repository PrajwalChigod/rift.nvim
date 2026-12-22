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

--- Where the image's `go` keeps downloaded modules: its own `GOMODCACHE`
--- (`introspect`), never one assembled from the app's environment. An image
--- that sets neither `GOMODCACHE` nor `GOPATH` keeps them under
--- `$HOME/go/pkg/mod`, and `go env` also reads its own config file, so only
--- `go` knows for certain.
---
--- Saved for the container and its image, which fix the answer: a restart
--- asks nothing. nil when the image has no `go` to ask.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return string?
local function modcache(cfg, app, root)
  local saved = run.recall(root, app, 'gomodcache')
  if saved then
    return saved
  end
  local resolved = languages.introspect(cfg, app, root, M.name)
  local dir = resolved and resolved.info.gomodcache
  if not dir then
    return nil
  end
  run.remember(root, app, 'gomodcache', dir)
  return dir
end

--- What `go mod download` says when a module is not in its cache and the
--- proxy is off.
local OFFLINE = 'module lookup disabled by GOPROXY=off'

--- Module answers this session could not get, so a reconnect does not ask
--- again. With `languages.forget`.
local undecided = {}

--- Where the modules probe finds its copies of `go.mod` and `go.sum`.
local COPIES = '/opt/rift-go-modules'

--- Write `body` to `file`, writable by whatever uid the probe runs as.
---@param file string
---@param body string
---@return boolean
local function write_copy(file, body)
  local fd = io.open(file, 'wb')
  if not fd then
    return false
  end
  fd:write(body)
  fd:close()
  vim.uv.fs_chmod(file, 438) -- 0666
  return true
end

--- Whether the modules `go.mod` needs are where every tooling container
--- finds them: `ok`, `missing`, or nil when rift cannot tell.
---
--- gopls's `go list` downloads what the image's module cache lacks into the
--- throwaway container, and it is gone when the container exits: slow on
--- every start, and no workspace at all offline. The app pays once and keeps
--- them in its writable layer; rift's containers start from the image.
---
--- Cheapest first. A `vendor/` directory is what gopls reads instead. A
--- module cache on a volume or bind persists whatever the first start
--- fetched. Otherwise one probe, `go mod download` with the proxy off, saved
--- for the image and `go.mod` + `go.sum`: it fails naming the first module
--- the cache lacks. `GOTOOLCHAIN=local`, so a `toolchain` line never
--- downloads a Go into the probe; the image's own `go` either answers or
--- fails some other way.
---
--- It reads copies of `go.mod` and `go.sum` in rift's cache (`-modfile`),
--- never the project's own: `go mod download` adds lines to the `go.sum`
--- beside the module file it reads, and to `go.work.sum` in a workspace
--- (`GOWORK=off`). The project's `go.mod` still marks the module root, so a
--- relative `replace` resolves as it does for gopls.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return string?
local function modules(cfg, app, root)
  local fd = io.open(root .. '/go.mod', 'r')
  if not fd then
    return nil
  end
  local gomod = fd:read('*a') or ''
  fd:close()

  if vim.fn.filereadable(root .. '/vendor/modules.txt') == 1 then
    return 'ok'
  end
  local cache = modcache(cfg, app, root)
  if cache and languages.on_a_mount(app, cache) then
    return 'ok'
  end

  local gosum = ''
  fd = io.open(root .. '/go.sum', 'r')
  if fd then
    gosum = fd:read('*a') or ''
    fd:close()
  end
  local key = 'modules:' .. vim.fn.sha256(gomod .. '\0' .. gosum):sub(1, 16)
  local saved = run.recall(root, app, key)
  if saved == 'ok' or saved == 'missing' then
    return saved
  end
  local memo = tostring(app.image) .. '\0' .. key
  if undecided[memo] then
    return nil
  end

  local copies = provision.project_dir('gocache', root, 'modules')
  if not write_copy(copies .. '/go.mod', gomod) or not write_copy(copies .. '/go.sum', gosum) then
    return nil
  end

  local _, err, code = run.probe(cfg, app, root, 'go', { 'mod', 'download' }, {
    env = {
      GOPROXY = 'off',
      GOFLAGS = '-mod=mod -modfile=' .. COPIES .. '/go.mod',
      GOTOOLCHAIN = 'local',
      GOWORK = 'off',
    },
    name = run.name(root, 'probe-go-mod-download'),
    extra_mounts = { { source = copies, dst = COPIES } },
  })

  local answer
  if code == 0 then
    answer = 'ok'
  elseif
    run.answered(code)
    and code ~= 127
    and code ~= 126
    and tostring(err):find(OFFLINE, 1, true)
  then
    answer = 'missing'
  end

  log.debug(string.format('rift: modules in %s: %s', app.image, answer or tostring(err)))
  if not answer then
    undecided[memo] = true
    return nil
  end
  run.remember(root, app, key, answer)
  return answer
end

--- What to tell a project whose modules gopls downloads on every start
--- (`modules`). No rift-managed module cache: it would be more footprint,
--- and on macOS read through the file share.
---@param _resolved rift.Resolved
---@param app table from `container.inspect`
---@param root string host project path
---@param cfg table
---@return { message: string, advice: string[] }[]
function M.warnings(_resolved, app, root, cfg)
  if modules(cfg, app, root) ~= 'missing' then
    return {}
  end

  local cache = modcache(cfg, app, root) or '$GOMODCACHE'
  return {
    {
      message = string.format(
        "gopls downloads this project's modules on every start: go.mod names modules image %s "
          .. 'does not have, and %s is not on a volume, so each tooling container fetches them '
          .. 'again (and cannot load the workspace offline)',
        app.image_ref or app.image,
        cache
      ),
      advice = {
        string.format('put %s on a named volume in the app; it survives rebuilds', cache),
        'or download them in the app (`go mod download`) and run :RiftSnapshot',
      },
    },
  }
end

--- Forget this session's undecided answers.
function M.forget()
  undecided = {}
end

return M
