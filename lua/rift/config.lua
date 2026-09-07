--- `.rift.json` read/write: the per-developer, per-project binding.
local log = require('rift.log')

local M = {}

local FILENAME = '.rift.json'

local defaults = {
  version = 1,
  docker = { bin = 'docker', args = {} },
  run = { extra_args = {} },
}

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

--- Project root: the nearest ancestor with `.rift.json`, `.git`,
--- `docker-compose.yml` or `compose.yaml`, falling back to cwd.
---@return string
function M.root()
  return vim.fs.root(0, { FILENAME, '.git', 'docker-compose.yml', 'compose.yaml' })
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

  local result = vim.system({ 'git', 'check-ignore', '-q', FILENAME }, { cwd = root }):wait()
  if result.code == 0 then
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

return M
