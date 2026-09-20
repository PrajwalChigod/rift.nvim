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

--- Size above which `rotate` moves the logfile aside.
M.MAX_BYTES = 5 * 1024 * 1024

local rotated = false

--- Keep `rift.log` from growing without bound: over `MAX_BYTES`, move it to
--- `rift.log.1`, replacing an older one. One generation is enough; the file
--- is for yesterday's bug report, not history. `setup()` calls this, and
--- `write` does once per session for a Neovim that never calls `setup`.
function M.rotate()
  rotated = true
  local stat = vim.uv.fs_stat(M.path())
  if stat and stat.size > M.MAX_BYTES then
    vim.uv.fs_rename(M.path(), M.path() .. '.1')
  end
end

local function write(level, msg)
  if not rotated then
    M.rotate()
  end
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

--- Messages batched while a session operation runs, or nil when nothing is
--- batching them. One `:RiftConnect` can have several things to say, and
--- a notifier that pops each `vim.notify` separately (noice, nvim-notify)
--- turns that into a stack of popups.
---@type { level: integer, msg: string }[]?
local batched = nil

--- Start batching notifications until `flush`. Nesting is not supported:
--- session operations run one at a time, and that is the only caller.
function M.batch()
  batched = batched or {}
end

--- Stop batching and show everything batched as a single notification, at
--- the most severe level among them.
function M.flush()
  local messages = batched
  batched = nil
  if not messages or #messages == 0 then
    return
  end

  if #messages == 1 then
    vim.notify(messages[1].msg, messages[1].level)
    return
  end

  local worst = levels.DEBUG
  local lines = { 'rift:' }
  for _, m in ipairs(messages) do
    worst = math.max(worst, m.level)
    lines[#lines + 1] = '- ' .. (m.msg:gsub('^rift: ', ''))
  end
  vim.notify(table.concat(lines, '\n'), worst)
end

local function notify(msg, lvl)
  if batched then
    batched[#batched + 1] = { level = lvl, msg = msg }
  else
    vim.notify(msg, lvl)
  end
end

--- Log an error: notify + file.
---@param msg string
function M.error(msg)
  write('ERROR', msg)
  notify(msg, levels.ERROR)
end

--- Log a warning: notify + file.
---@param msg string
function M.warn(msg)
  write('WARN', msg)
  notify(msg, levels.WARN)
end

--- Log info: file always, notify only when configured log_level is 'info' or lower.
---@param msg string
function M.info(msg)
  write('INFO', msg)
  if order[level] <= order.info then
    notify(msg, levels.INFO)
  end
end

--- Log progress before a long wait (a download, a build): like `info`, but
--- shown at once even while batching, or the editor says nothing for minutes.
---@param msg string
function M.progress(msg)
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
