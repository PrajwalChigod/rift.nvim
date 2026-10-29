--- Keep Neovim from reporting a stop rift asked for as a failure.
---
--- Neovim warns "Client X quit with exit code N" for any client whose process
--- ends with a non-zero status. rift's clients are `docker run` processes, so
--- N is the container's status, and a server can answer a perfectly clean
--- `shutdown` and `exit` with a non-zero one: typescript-go logs "error
--- handling method 'exit': EOF" and exits 1, and a server that is killed
--- instead of asked exits 137 or 143. `:RiftDisconnect`, `:RiftUpdate`,
--- `:RiftCleanup` and every switch of servers then read like a crash, with
--- advice ("check the log") that is meant for real ones.
---
--- The exit status is the server's and the sequence that ends it is Neovim's,
--- so there is nothing to change at the source. Neither the message nor the
--- level can be set per client either; it is a `vim.notify` from the client's
--- exit handler. The one place left is the notification itself, and this
--- narrows it as far as it goes: only for a client rift has just stopped, one
--- message per client stopped, for a short window, and only for exactly the
--- sentence Neovim writes. If Neovim ever rewords it the filter stops
--- matching and the warning comes back, which is the safe direction.
local log = require('rift.log')

local M = {}

--- How long a stop stays expected, in milliseconds. Long enough for a server
--- that takes its time to exit and for Neovim's own two event-loop turns
--- before it reports it; short enough that a crash of whatever replaces the
--- server is not hidden by the stop of the one before it. A function so
--- tests can shorten it.
---@return integer milliseconds
function M.window()
  return 10000
end

--- name → `{ count, deadline }`: exits still expected for clients of that
--- name, and when to stop expecting them.
---@type table<string, { count: integer, deadline: number }>
local expected = {}

--- The `vim.notify` this module replaced, and its replacement, while
--- installed.
---@type function?
local original
---@type function?
local wrapper

---@return number milliseconds on a clock that is not cached
local function now()
  return vim.uv.hrtime() / 1e6
end

--- Whether `msg` is the exit of a client rift stopped, spending one of the
--- exits expected for it if so.
---@param msg any
---@return boolean hidden
local function hide(msg)
  if type(msg) ~= 'string' then
    return false
  end
  local name, code = msg:match('^Client (.-) quit with exit code (%-?%d+) and signal %-?%d+')
  local e = name and expected[name]
  if not (e and e.count > 0 and now() <= e.deadline) then
    return false
  end

  e.count = e.count - 1
  log.debug(
    string.format('rift: %s exited with status %s after rift stopped it; not reported', name, code)
  )
  return true
end

--- Put `vim.notify` back, if nothing replaced it after this module did:
--- restoring then would cut that out. Each wrapper keeps the function it
--- wraps, so one that stays in someone else's chain passes everything on
--- to it, and never back to them.
local function uninstall()
  if wrapper and vim.notify == wrapper then
    vim.notify = original
  end
  original, wrapper = nil, nil
end

--- Forget exits that are no longer expected, and uninstall when none are.
local function prune()
  local t = now()
  for name, e in pairs(expected) do
    if e.count <= 0 or t > e.deadline then
      expected[name] = nil
    end
  end
  if next(expected) == nil then
    uninstall()
  end
end

local function install()
  local wrapped = vim.notify
  original = wrapped
  wrapper = function(msg, level, opts)
    if hide(msg) then
      prune()
      return
    end
    return wrapped(msg, level, opts)
  end
  vim.notify = wrapper
end

--- Expect `count` clients called `name` to exit, because rift is stopping
--- them. Call it where the stop is made: `lsp.detach`, which `:RiftDisconnect`
--- and every switch of servers go through, and the replacement of a stale
--- client.
---@param name string?
---@param count integer? default 1
function M.expect(name, count)
  count = count or 1
  if type(name) ~= 'string' or name == '' or count <= 0 then
    return
  end

  local e = expected[name]
  if e and now() <= e.deadline then
    e.count = e.count + count
    e.deadline = now() + M.window()
  else
    expected[name] = { count = count, deadline = now() + M.window() }
  end

  if not wrapper then
    install()
  end

  -- An exit that never comes (the server was already gone) must not leave
  -- `vim.notify` wrapped for ever.
  vim.defer_fn(prune, M.window() + 500)
end

--- Whether an exit of `name` is still expected, inside the window.
---
--- For a caller that learns of a deliberate stop only when the client exits
--- (the user's `:lsp stop`, which rift did not make): rift's own stops have
--- already called `expect`, and a second expectation for the same exit
--- would be left over to hide the next real crash.
---@param name string
---@return boolean
function M.expecting(name)
  local e = expected[name]
  return e ~= nil and e.count > 0 and now() <= e.deadline
end

--- Forget every expected exit and put `vim.notify` back.
function M.reset()
  expected = {}
  uninstall()
end

return M
