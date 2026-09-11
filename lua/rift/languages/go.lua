--- Go toolchain introspection.
---
--- One `go env -json` round trip against the image's own toolchain. Every
--- value is what that `go` reports, never a path rift assembled: `GOROOT`
--- and `GOMODCACHE` in particular move with the base image and with
--- `GOTOOLCHAIN`, so guessing them would be wrong exactly on the images
--- that are hardest to debug.
---
--- A missing `go` is **not** an error here. It is reported by the preflight
--- in `lsp.lua`, which knows which server wanted it and why, and can say so
--- in one message instead of two.
local languages = require('rift.languages')
local log = require('rift.log')

local M = {}

M.name = 'go'

--- What `go env` is asked for.
---
--- `GOMODCACHE` is the interesting one: dependencies live there, inside the
--- image's layers rather than on the host, so it is what the out-of-mount
--- shim fetches from when `gd` leaves the project. `GOFLAGS` is recorded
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

---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return table resolved partial: `env` and `info`
function M.resolve(cfg, app, root)
  local args = { 'env', '-json' }
  vim.list_extend(args, VARS)

  local stdout, err = languages.probe(cfg, app, root, 'go', args)

  if stdout then
    local info = parse(stdout)
    if info then
      info.go = 'go'
      -- `env` stays empty: the toolchain is the image's own and `GOFLAGS`,
      -- `GOPATH` and friends already arrive through the app's env file.
      return { env = {}, workdir = root, info = info }
    end
    log.debug('rift: `go env -json` returned unparseable output: ' .. stdout)
  else
    log.debug('rift: go probe failed: ' .. tostring(err))
  end

  return { env = {}, workdir = root, info = { go = nil } }
end

return M
