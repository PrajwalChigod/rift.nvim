--- `.rift.json` read/write: the per-developer, per-project binding.
local async = require('rift.async')
local log = require('rift.log')

local M = {}

local FILENAME = '.rift.json'

--- The `.rift.json` schema this build reads and writes. A file from a newer
--- rift is refused rather than misread; a file from an older one is
--- migrated in memory by `migrate` and rewritten in the current shape on
--- the next write.
M.SCHEMA_VERSION = 1

local defaults = {
  version = M.SCHEMA_VERSION,
  docker = { bin = 'docker', args = {} },
  run = { extra_args = {} },
}

--- Bring a decoded table up to the current shape, in place. Returns what
--- was changed, in words, for the log -- or nil when nothing was.
---
--- `adapters.lsp` once held language keys and `overrides` side by side
--- (`"python": "ty"` beside `"overrides": {...}`). Servers now live under
--- `adapters.lsp.servers`, so the two namespaces cannot collide and Phase 2's
--- `adapters.dap` copies a shape that has room for both.
---@param tbl table
---@return string? changed
local function migrate(tbl)
  local lsp = vim.tbl_get(tbl, 'adapters', 'lsp')
  if type(lsp) ~= 'table' or lsp.servers ~= nil then
    return nil
  end

  local servers, moved = {}, {}
  for key, value in pairs(lsp) do
    if key ~= 'overrides' then
      servers[key] = value
      moved[#moved + 1] = key
    end
  end
  if #moved == 0 then
    return nil
  end

  for _, key in ipairs(moved) do
    lsp[key] = nil
  end
  lsp.servers = servers
  table.sort(moved)
  return 'moved adapters.lsp.{' .. table.concat(moved, ',') .. '} under adapters.lsp.servers'
end

--- Files whose migration has been reported this session.
local migrated = {}

--- Fill in missing keys from `defaults` without touching keys the caller set.
---@param tbl table
---@return table
local function with_defaults(tbl)
  return vim.tbl_deep_extend('keep', tbl, vim.deepcopy(defaults))
end

--- Sort a table's keys for deterministic, human-diffable output.
---@param tbl table
---@return table
local function sorted_keys(tbl)
  local keys = {}
  for k in pairs(tbl) do
    keys[#keys + 1] = k
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  return keys
end

--- Pretty-print a Lua value as indented, sorted-key JSON.
--- `vim.json.encode` only produces single-line output, so this walks the
--- value itself. Empty tables follow `vim.islist`: a plain `{}` and a
--- JSON-decoded `[]` both read as a list (see `:h vim.islist`), a
--- JSON-decoded `{}` does not, so both agree on `[]` vs `{}`.
---@param value any
---@param depth integer
---@return string
local function encode(value, depth)
  if type(value) ~= 'table' then
    return vim.json.encode(value)
  end

  local indent = string.rep('  ', depth)
  local child_indent = string.rep('  ', depth + 1)

  if next(value) == nil then
    return vim.islist(value) and '[]' or '{}'
  end

  if vim.islist(value) then
    local parts = {}
    for _, item in ipairs(value) do
      parts[#parts + 1] = child_indent .. encode(item, depth + 1)
    end
    return '[\n' .. table.concat(parts, ',\n') .. '\n' .. indent .. ']'
  end

  local parts = {}
  for _, k in ipairs(sorted_keys(value)) do
    parts[#parts + 1] = child_indent
      .. vim.json.encode(tostring(k))
      .. ': '
      .. encode(value[k], depth + 1)
  end
  return '{\n' .. table.concat(parts, ',\n') .. '\n' .. indent .. '}'
end

--- `value` as sorted-key JSON: the same table always encodes the same way,
--- so the result can be hashed and compared.
---@param value any
---@return string
function M.encode_sorted(value)
  return encode(value, 0)
end

--- Every file name `docker compose` looks for, in its own order.
M.COMPOSE_FILES = { 'docker-compose.yml', 'docker-compose.yaml', 'compose.yml', 'compose.yaml' }

--- Project root: the nearest ancestor with `.rift.json`; failing that, the
--- nearest with `.git` or a compose file, whichever is closer, so a
--- monorepo with compose in `backend/` roots there; failing both, cwd.
---@return string
function M.root()
  return vim.fs.root(0, { FILENAME, vim.list_extend({ '.git' }, M.COMPOSE_FILES) })
    or vim.fn.getcwd()
end

--- Path to `root`'s `.rift.json`, whether or not it exists.
---@param root string
---@return string
function M.path(root)
  return root .. '/' .. FILENAME
end

--- Load and decode `root`'s `.rift.json`, defaults applied.
--- Returns `{ version = 1 }` (plus defaults) if the file is absent.
--- Returns `nil` on parse failure, after logging the error — callers must
--- treat `nil` as "do not proceed".
---@param root string
---@return table?
function M.load(root)
  local file = M.path(root)
  if vim.fn.filereadable(file) == 0 then
    return with_defaults({ version = 1 })
  end

  local content = table.concat(vim.fn.readfile(file), '\n')
  local ok, decoded = pcall(vim.json.decode, content)
  if not ok then
    log.error(string.format('rift: failed to parse %s: %s', file, decoded))
    return nil
  end
  if type(decoded) ~= 'table' or vim.islist(decoded) then
    log.error(string.format('rift: %s is not a JSON object', file))
    return nil
  end

  -- A newer schema is refused, not guessed at: a key this build does not
  -- know how to read could mean anything, and "do not proceed" is the one
  -- answer that cannot start the wrong container.
  if type(decoded.version) == 'number' and decoded.version > M.SCHEMA_VERSION then
    log.error(
      string.format(
        'rift: %s is schema version %d, but this rift reads version %d; upgrade rift.nvim',
        file,
        decoded.version,
        M.SCHEMA_VERSION
      )
    )
    return nil
  end

  local changed = migrate(decoded)
  if changed and not migrated[file] then
    -- Once per file per session: `load` runs on every connect, and the file
    -- keeps its old shape until something writes it back.
    migrated[file] = true
    log.info(
      string.format('rift: migrated %s in memory (%s); rewritten on next save', file, changed)
    )
  end
  decoded.version = M.SCHEMA_VERSION

  return with_defaults(decoded)
end

--- Encode `tbl` as pretty JSON and write it to `root`'s `.rift.json`
--- atomically (temp file + rename).
---@param root string
---@param tbl table
---@return boolean ok
function M.save(root, tbl)
  local file = M.path(root)
  local tmp = string.format('%s.tmp.%d', file, vim.fn.getpid())

  -- What is written is always the current shape: `load` migrated it.
  tbl.version = M.SCHEMA_VERSION

  local fd = io.open(tmp, 'w')
  if not fd then
    log.error('rift: failed to open ' .. tmp .. ' for writing')
    return false
  end
  fd:write(encode(tbl, 0) .. '\n')
  fd:close()

  local ok, err = os.rename(tmp, file)
  if not ok then
    log.error(string.format('rift: failed to write %s: %s', file, err))
    os.remove(tmp)
    return false
  end

  return true
end

--- Parse-modify-write: load `root`'s config, call `fn(tbl)` to mutate it in
--- place, then save. Preserves keys `fn` does not touch. Returns `nil`
--- (without writing) if the load fails.
---@param root string
---@param fn fun(tbl: table)
---@return table?
function M.update(root, fn)
  local tbl = M.load(root)
  if tbl == nil then
    return nil
  end

  fn(tbl)

  if not M.save(root, tbl) then
    return nil
  end

  return tbl
end

--- If `.rift.json` isn't already git-ignored, append it to
--- `.git/info/exclude` (never `.gitignore`, which is shared).
---@param root string
function M.ensure_excluded(root)
  local exclude_file = root .. '/.git/info/exclude'
  if vim.fn.filereadable(exclude_file) == 0 then
    return
  end

  local result = async.system({ 'git', 'check-ignore', '-q', FILENAME }, { cwd = root })
  if not result or result.code == 0 then
    return
  end

  local fd = io.open(exclude_file, 'a')
  if not fd then
    log.error('rift: failed to open ' .. exclude_file)
    return
  end
  fd:write(FILENAME .. '\n')
  fd:close()
  log.info('rift: added ' .. FILENAME .. ' to .git/info/exclude')
end

--- Delete `root`'s `.rift.json`.
---@param root string
---@return boolean removed false when there was no file to remove
function M.remove(root)
  return os.remove(M.path(root)) ~= nil
end

--- Take the `.rift.json` line back out of `.git/info/exclude`: the one
--- `ensure_excluded` adds. Every other line stays as it is.
---@param root string
---@return boolean removed
function M.unexclude(root)
  local exclude_file = root .. '/.git/info/exclude'
  if vim.fn.filereadable(exclude_file) == 0 then
    return false
  end

  local lines = vim.fn.readfile(exclude_file)
  local kept = vim.tbl_filter(function(line)
    return line ~= FILENAME
  end, lines)
  if #kept == #lines then
    return false
  end

  if vim.fn.writefile(kept, exclude_file) ~= 0 then
    log.error('rift: failed to write ' .. exclude_file)
    return false
  end
  return true
end

return M
