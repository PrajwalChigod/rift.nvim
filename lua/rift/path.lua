--- Host ↔ app-container path mapping over the app's bind-mount table.
--- Pure functions: no protocol concepts, no daemon calls. Phase 1 uses it
--- for the `BufNewFile` redirect case; Phase 2 for debugger path mappings;
--- Phase 3 for test-command rewriting.
local M = {}

---@class rift.path.Mount
---@field source string normalised host path
---@field destination string normalised container path
---@field rw boolean?

---@class rift.path.Alias
---@field destination string normalised path in the container the map is for
---@field alias string normalised path the same content has in the app container

---@class rift.path.Map
---@field private _mounts rift.path.Mount[]
---@field private _aliases rift.path.Alias[]
local Map = {}
Map.__index = Map

--- Normalise a path: resolve `.`/`..` and `~`, collapse separators, strip
--- trailing slashes (but keep a bare `/`).
---@param p string
---@return string
local function normalize(p)
  local n = vim.fs.normalize(p)
  n = n:gsub('/+$', '')
  if n == '' then
    n = '/'
  end
  return n
end

--- Whether `p` equals `prefix` or lies under it on a path-component
--- boundary: `/app2/x` is not under `/app`.
---@param p string normalised
---@param prefix string normalised
---@return boolean
local function under(p, prefix)
  if p == prefix then
    return true
  end
  if prefix == '/' then
    return vim.startswith(p, '/')
  end
  return vim.startswith(p, prefix .. '/')
end

--- Re-root `p` from `from` onto `to`. Assumes `under(p, from)`.
---@param p string
---@param from string
---@param to string
---@return string
local function rebase(p, from, to)
  local rest
  if p == from then
    rest = ''
  elseif from == '/' then
    rest = p
  else
    rest = p:sub(#from + 1)
  end
  if to == '/' then
    return rest == '' and '/' or rest
  end
  return to .. rest
end

--- Whether `p` lies at or under `prefix`, comparing on path components so
--- `/app2/x` is not under `/app`. Both sides are normalised first.
---@param p string
---@param prefix string
---@return boolean
function M.under(p, prefix)
  return under(normalize(p), normalize(prefix))
end

--- Build a map from the app container's mount table (as produced by
--- `container.inspect`). Only bind mounts take part; volumes have no host
--- path and are skipped. The result is immutable; rebuild it on each connect.
---
--- A map of a *tooling* container's mounts may also carry
--- `{ type = 'alias', destination, alias }` entries: content with no host
--- path, which the app container has at `alias`. A named volume mounted a
--- second time at the project's path is one. Only `to_app_alias` reads them.
---@param mounts table[]? entries with `type`, `source`, `destination`, and `alias` for an alias
---@return rift.path.Map
function M.new(mounts)
  local binds, aliases = {}, {}
  for _, m in ipairs(mounts or {}) do
    if m.type == 'bind' and type(m.source) == 'string' and type(m.destination) == 'string' then
      binds[#binds + 1] = {
        source = normalize(m.source),
        destination = normalize(m.destination),
        rw = m.rw,
      }
    elseif m.type == 'alias' and type(m.destination) == 'string' and type(m.alias) == 'string' then
      aliases[#aliases + 1] = {
        destination = normalize(m.destination),
        alias = normalize(m.alias),
      }
    end
  end
  return setmetatable({ _mounts = binds, _aliases = aliases }, Map)
end

--- The mount whose `side` path is the longest prefix of `p`, or nil.
---@param p string
---@param side '"host"'|'"container"'
---@return rift.path.Mount?
function Map:in_mount(p, side)
  local key
  if side == 'host' then
    key = 'source'
  elseif side == 'container' then
    key = 'destination'
  else
    error('rift.path: side must be "host" or "container", got ' .. tostring(side))
  end

  local target = normalize(p)
  local best
  for _, m in ipairs(self._mounts) do
    local prefix = m[key]
    if under(target, prefix) and (best == nil or #prefix > #best[key]) then
      best = m
    end
  end
  return best
end

--- Host path → container path, or nil when no bind mount covers it.
---@param host_path string
---@return string?
function Map:to_container(host_path)
  local m = self:in_mount(host_path, 'host')
  if not m then
    return nil
  end
  return rebase(normalize(host_path), m.source, m.destination)
end

--- Container path → host path, or nil when no bind mount covers it.
---@param container_path string
---@return string?
function Map:to_host(container_path)
  local m = self:in_mount(container_path, 'container')
  if not m then
    return nil
  end
  return rebase(normalize(container_path), m.destination, m.source)
end

--- Container path → the path the same content has in the app container,
--- through the longest alias mount covering it, or nil when none does.
---@param container_path string
---@return string?
function Map:to_app_alias(container_path)
  local target = normalize(container_path)
  local best
  for _, a in ipairs(self._aliases) do
    if under(target, a.destination) and (best == nil or #a.destination > #best.destination) then
      best = a
    end
  end
  if not best then
    return nil
  end
  return rebase(target, best.destination, best.alias)
end

--- The bind mounts this map was built from, normalised. Read-only.
---@return rift.path.Mount[]
function Map:mounts()
  return vim.deepcopy(self._mounts)
end

return M
