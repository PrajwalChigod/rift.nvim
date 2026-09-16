--- Run rift's long operations -- every docker call a connect makes, a
--- download, a gopls build -- without blocking the editor.
---
--- A task is a coroutine rift started with `run`. Inside one, `system`,
--- `sleep` and `wait` yield to the event loop and resume on the main loop
--- when they are done. Anywhere else they block exactly as they always did,
--- which is what the `BufNewFile` shim (it must fill the buffer before
--- `bufload` returns), `:checkhealth`, command-line completion and the unit
--- tests rely on. Code above this module does not know which of the two it
--- is getting.
local log = require('rift.log')

local M = {}

--- The coroutines rift started, each with what to call once it ends. A
--- coroutine rift did not start -- a test runner's, a plugin's -- is not a
--- task, and never yields from here.
---@type table<thread, { done: fun(ok: boolean, err: string?) }>
local tasks = {}

--- Whether the running code is inside a rift task, and so may yield.
---@return boolean
function M.in_task()
  local co = coroutine.running()
  return co ~= nil and tasks[co] ~= nil
end

---@param co thread
---@param ... any passed back from the `yield` it is waiting in
local function resume(co, ...)
  local task = tasks[co]
  local ok, err = coroutine.resume(co, ...)
  if not ok then
    tasks[co] = nil
    task.done(false, debug.traceback(co, tostring(err)))
  elseif coroutine.status(co) == 'dead' then
    tasks[co] = nil
    task.done(true, nil)
  end
end

--- Start `fn` as a task. It runs synchronously up to its first yield, so a
--- task that never waits on anything finishes before `run` returns.
---
--- `done(ok, err)` is called once it ends; `err` carries a traceback. With
--- no `done`, an error is logged -- a task has no caller left to throw to.
---@param fn fun()
---@param done fun(ok: boolean, err: string?)?
function M.run(fn, done)
  local co = coroutine.create(fn)
  tasks[co] = {
    done = done or function(ok, err)
      if not ok then
        log.error('rift: ' .. tostring(err))
      end
    end,
  }
  resume(co)
end

--- Run a command: `vim.system`, yielding inside a task.
---
--- Never throws. A command that cannot be spawned at all (a missing binary)
--- comes back as `nil, err`, in both modes, so callers keep one error path.
---@param argv string[]
---@param opts vim.SystemOpts?
---@return vim.SystemCompleted? result
---@return string? err
function M.system(argv, opts)
  if not M.in_task() then
    local ok, obj = pcall(vim.system, argv, opts)
    if not ok then
      return nil, tostring(obj)
    end
    return obj:wait(), nil
  end

  local co = coroutine.running()
  local ok, err = pcall(vim.system, argv, opts, function(result)
    -- `on_exit` runs in a fast callback; the task must resume where it may
    -- call the rest of the API.
    vim.schedule(function()
      resume(co, result)
    end)
  end)
  if not ok then
    return nil, tostring(err)
  end
  return coroutine.yield(), nil
end

--- Sleep `ms`: yielding inside a task, `vim.wait` outside.
---@param ms integer
function M.sleep(ms)
  if not M.in_task() then
    vim.wait(ms)
    return
  end

  local co = coroutine.running()
  vim.defer_fn(function()
    resume(co)
  end, ms)
  coroutine.yield()
end

--- `vim.wait`, yielding between polls inside a task. `condition` may itself
--- yield (a docker call): it runs in the task.
---@param timeout integer ms
---@param condition fun(): boolean
---@param interval integer? ms between polls, default 200
---@return boolean met
function M.wait(timeout, condition, interval)
  if not M.in_task() then
    return vim.wait(timeout, condition, interval)
  end

  local deadline = vim.uv.hrtime() + timeout * 1e6
  while true do
    if condition() then
      return true
    end
    if vim.uv.hrtime() >= deadline then
      return false
    end
    M.sleep(interval or 200)
  end
end

return M
