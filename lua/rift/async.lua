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

--- `table.pack`, which LuaJIT does not have: the values plus their count,
--- so a trailing nil survives.
---@return table
local function pack(...)
  return { n = select('#', ...), ... }
end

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

--- Run every function in `fns` as a task of its own and wait for all of
--- them, so their docker calls overlap instead of queueing behind each
--- other. The daemon runs them side by side: three probe containers took
--- 524-631 ms one after another and 292-311 ms at once.
---
--- Returns each function's results, packed (`{ n = count, ... }`), in the order
--- given. An error in one is raised here once all of them have ended, so no
--- task is left running behind a caller that has given up on it.
---
--- Outside a task the functions run one after another, blocking, as the
--- rest of this module does.
---@param fns (fun(): ...)[]
---@return table[] results
function M.join(fns)
  local results = {}
  if not M.in_task() then
    for i, fn in ipairs(fns) do
      results[i] = pack(fn())
    end
    return results
  end

  local parent = coroutine.running()
  local left, failure, waiting = #fns, nil, false
  for i, fn in ipairs(fns) do
    M.run(function()
      results[i] = pack(fn())
    end, function(ok, err)
      if not ok and not failure then
        failure = err
      end
      left = left - 1
      -- A task that never yielded ends inside `run`, before the parent has
      -- yielded: only resume a parent that is waiting.
      if left == 0 and waiting then
        vim.schedule(function()
          resume(parent)
        end)
      end
    end)
  end

  if left > 0 then
    waiting = true
    coroutine.yield()
  end
  if failure then
    error(failure, 0)
  end
  return results
end

--- Tasks waiting for a key `exclusive` holds, by key. A key is present
--- while some task holds it.
---@type table<string, thread[]>
local held = {}

--- Run `fn` while no other task runs `exclusive` under the same `key`: a
--- second task asking meanwhile waits for the first to finish, then runs.
---
--- For work two tasks would otherwise do at the same time and get wrong,
--- or do twice. Two servers on rift's Node unpacking it into the same
--- staging directory; two attaches asking the same image the same question,
--- where the second should find the first one's memoised answer instead of
--- starting a container of its own.
---
--- Not re-entrant: a task that calls this under a key it already holds
--- waits for itself forever. Outside a task there is nothing to wait with,
--- so `fn` simply runs, as it did before there were tasks.
---@param key string
---@param fn fun(): ...
---@return ... what `fn` returns
function M.exclusive(key, fn)
  if not M.in_task() then
    return fn()
  end

  if held[key] then
    table.insert(held[key], coroutine.running())
    -- Resumed by the holder once it is done, with the key handed over.
    coroutine.yield()
  else
    held[key] = {}
  end

  local out = pack(pcall(fn))

  local next_task = table.remove(held[key], 1)
  if next_task then
    vim.schedule(function()
      resume(next_task)
    end)
  else
    held[key] = nil
  end

  if not out[1] then
    error(out[2], 0)
  end
  return unpack(out, 2, out.n)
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
