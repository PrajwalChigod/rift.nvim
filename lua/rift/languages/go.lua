--- Go.
---
--- Starting a server asks the image nothing (`resolve`): gopls finds the
--- toolchain on the image's `PATH` itself.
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
local log = require('rift.log')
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

--- `env` stays empty: the toolchain is the image's own and `GOFLAGS`,
--- `GOPATH` and friends already arrive through the app's env file.
---@param _cfg table
---@param _app table from `container.inspect`
---@param root string host project path
---@return table resolved partial: `env` and `info`
function M.resolve(_cfg, _app, root)
  return { env = {}, workdir = root, info = {} }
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
