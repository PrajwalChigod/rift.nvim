--- Logging: notify + append-only logfile.
local M = {}

local levels = {
  ERROR = vim.log.levels.ERROR,
  WARN = vim.log.levels.WARN,
  INFO = vim.log.levels.INFO,
  DEBUG = vim.log.levels.DEBUG,
}

--- Path to the rift logfile.
---@return string
function M.path()
  return vim.fn.stdpath('log') .. '/rift.log'
end

local function write(level, msg)
  local line = string.format('%s [%s] %s\n', os.date('!%Y-%m-%dT%H:%M:%SZ'), level, msg)
  local fd = io.open(M.path(), 'a')
  if not fd then
    return
  end
  fd:write(line)
  fd:close()
end

local order = { debug = 0, info = 1, warn = 2, error = 3 }

--- The lowest level that is also notified. `setup()` sets it from
--- `opts.log_level`; this module never reads `rift.options` itself, so it
--- has no dependency on the module that depends on it.
local level = 'info'

--- Set the notification threshold: `'debug'`, `'info'`, `'warn'` or
--- `'error'`. An unknown name keeps the current one.
---@param name string
function M.set_level(name)
  if order[name] then
    level = name
  end
end

--- The current notification threshold.
---@return string
function M.level()
  return level
end

--- Log an error: notify + file.
---@param msg string
function M.error(msg)
  write('ERROR', msg)
  vim.notify(msg, levels.ERROR)
end

--- Log a warning: notify + file.
---@param msg string
function M.warn(msg)
  write('WARN', msg)
  vim.notify(msg, levels.WARN)
end

--- Log info: file always, notify only when configured log_level is 'info' or lower.
---@param msg string
function M.info(msg)
  write('INFO', msg)
  if order[level] <= order.info then
    vim.notify(msg, levels.INFO)
  end
end

--- Log debug: file only.
---@param msg string
function M.debug(msg)
  write('DEBUG', msg)
end

return M
