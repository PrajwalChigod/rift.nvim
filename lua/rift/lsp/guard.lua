--- Keep rift's config for a server when something writes to it after rift
--- connected -- and, before rift has connected, keep the servers it may run
--- from starting at all.
---
--- Neovim resolves the last explicit `vim.lsp.config` write over the ones
--- before it, and both write forms -- `vim.lsp.config[name] = {...}` and
--- `vim.lsp.config(name, {...})` -- end in the table's `__newindex`. A user
--- config that registers its servers on their first `FileType` therefore
--- replaces rift's `cmd` when Neovim was started without a file, and the
--- `vim.lsp.enable` in that same callback starts the host server before any
--- other autocmd gets to run. Wrapping `__newindex` is the one place to put
--- rift's fields back at the moment of the write, before anything can
--- resolve or start the server.
---
--- Scoped to the servers rift has attached or is holding, for as long as it
--- does; every other write goes straight through. This reaches into
--- Neovim's internals, so it installs only when they look the way it expects
--- and otherwise does nothing: `:RiftConnect` still repairs what it could not
--- prevent, and `:checkhealth rift.lsp` says the guard is missing.
local docker = require('rift.docker')
local log = require('rift.log')

local M = {}

--- name → the config rift registered for it: `lsp.attach`'s whole table,
--- so reapplying it gives the same result as rift's write coming last.
local overlays = {}

--- name → how many later writes carried a `cmd` other than rift's.
local overridden = {}

--- name → `{ snapshot = table? }` while guarded: the raw entry the user's own
--- writes left, to give back once rift stops managing the server. Without
--- it rift's `cmd` stays registered after a disconnect, and the next buffer
--- the user's config enables the server for starts another tooling
--- container. Absent when Neovim's internals are not shaped as expected.
local owned = {}

--- name → `{ snapshot = table? }` while held: the raw entry the user's own
--- writes left, to give back on release. `nil` when there was none.
local holds = {}

--- name → true for a held server that already had a client when the hold
--- began: rift was set up too late to keep it from starting.
local late = {}

--- The metatable whose `__newindex` rift wrapped, and the handler it
--- replaced. Both nil while not installed.
---@type table?
local metatable
---@type function?
local original

--- Set while rift writes its own config, which re-enters the wrapper.
local applying = false

--- name → whether the user's config has the server enabled, as far as rift
--- saw: enabled before rift took it over, or through any `vim.lsp.enable`
--- call that was not rift's while the guard was installed. rift's own
--- detach disables the server, which takes the user's enable with it, so
--- this is what `handed_back` gives back. Kept across a restart's detach
--- and attach, which is rift's doing, not the user's.
local user_enabled = {}

--- The `vim.lsp.enable` rift wrapped, and the wrapper it put in its place,
--- while installed.
---@type function?
local original_enable
---@type function?
local enable_wrapper

--- Set while rift calls `vim.lsp.enable` itself.
local enabling = false

--- Told which servers the user's config enabled after rift had connected: see
--- `M.on_enable`. `enable_pending` is the burst collected so far, in call
--- order, and `flush_scheduled` whether its report is already queued.
---@type (fun(names: string[]))?
local enable_callback
---@type string[]
local enable_pending = {}
local flush_scheduled = false

--- The `root_dir` a held server carries. It never calls `on_dir`, which is
--- how `:h vim.lsp.enable` says to decide activation dynamically: Neovim's
--- enable callback waits for it, starts nothing and logs nothing.
local function hold_root(_, _) end

--- The raw entries Neovim resolves explicit writes from, or nil when its
--- internals are not shaped as expected. Only a hold needs them: merging
--- cannot unset a key, so giving the user's config back means assigning the
--- entry they wrote, and nothing else holds it.
---@return table?
local function configs()
  if type(vim.lsp.config) ~= 'table' then
    return nil
  end
  local raw = rawget(vim.lsp.config, '_configs')
  return type(raw) == 'table' and raw or nil
end

--- Write `overlay` for `name` through the public call form, so Neovim merges
--- it and invalidates its own caches.
---@param name string
---@param overlay table
---@return boolean ok
---@return any err
local function write(name, overlay)
  applying = true
  local ok, err = pcall(vim.lsp.config, name, overlay)
  applying = false
  return ok, err
end

--- What the user's own writes left for `name`, without the hold.
---
--- A call-form write during a hold merges into an entry that already carries
--- `hold_root`, so the function comes along unless the write brought a
--- `root_dir` of its own. The hold is not the user's; what they had before
--- it is.
---@param name string
---@param previous table? the snapshot this one replaces
---@return table?
local function capture(name, previous)
  local raw = (configs() or {})[name]
  if raw == nil then
    return nil
  end
  local snapshot = vim.deepcopy(raw)
  if rawequal(snapshot.root_dir, hold_root) then
    snapshot.root_dir = previous and previous.root_dir
  end
  return snapshot
end

--- Give `name` back exactly the raw entry it had: assigned, not merged, so
--- the hold's `root_dir` goes with it. An entry that did not exist is
--- removed again once the assignment has invalidated Neovim's cache, so a
--- server nobody configured resolves to nothing, as it did.
---@param name string
---@param snapshot table?
---@return boolean ok
---@return any err
local function restore(name, snapshot)
  applying = true
  local ok, err = pcall(function()
    vim.lsp.config[name] = snapshot or {}
    if snapshot == nil then
      configs()[name] = nil
    end
  end)
  applying = false
  return ok, err
end

---@param self table
---@param name string
---@param cfg table
local function wrapper(self, name, cfg)
  -- Neovim's own handler first, unchanged: it validates, and an invalid
  -- write should fail exactly as it would without rift.
  ---@diagnostic disable-next-line: need-check-nil
  original(self, name, cfg)

  if applying then
    return
  end

  local hold = holds[name]
  if hold then
    -- The user's config, as it now stands, is what the release gives back;
    -- until then the hold goes straight back on.
    hold.snapshot = capture(name, hold.snapshot)
    local ok, err = write(name, { root_dir = hold_root })
    if not ok then
      log.warn(
        string.format(
          'rift: could not keep holding `%s` after a vim.lsp.config write: %s',
          name,
          tostring(err)
        )
      )
    end
    return
  end

  local overlay = overlays[name]
  if not overlay then
    return
  end

  local own = owned[name]
  if own and type(cfg) == 'table' then
    -- The call form merges into the entry rift wrote, so a field still equal
    -- to rift's came from rift, not from this write: keep what the user had.
    local snapshot = {}
    for k, v in pairs(cfg) do
      if vim.deep_equal(v, overlay[k]) then
        snapshot[k] = own.snapshot and own.snapshot[k]
      else
        snapshot[k] = v
      end
    end
    own.snapshot = snapshot
  end

  if type(cfg) == 'table' and cfg.cmd ~= nil and not vim.deep_equal(cfg.cmd, overlay.cmd) then
    overridden[name] = (overridden[name] or 0) + 1
    -- Behaviour is preserved, so this is for the logfile, once per server;
    -- `:checkhealth rift.lsp` carries the count.
    if overridden[name] == 1 then
      log.debug(
        string.format(
          "rift: kept rift's cmd for `%s` over a later vim.lsp.config write (cmd: %s)",
          name,
          docker.describe(cfg.cmd)
        )
      )
    end
  end

  local ok, err = write(name, overlay)
  if not ok then
    log.warn(
      string.format(
        "rift: could not keep rift's config for `%s` after a later vim.lsp.config write: %s. "
          .. 'Run :RiftConnect to put it back.',
        name,
        tostring(err)
      )
    )
  end
end

--- Report the burst of enables collected so far, once it is over, so the
--- several a config makes together cost one report.
---
--- Two turns of the event loop, not one. The `FileType` that made the user's
--- config enable a server is the same one Neovim's own enable callback
--- handles for every server that is already enabled -- including the one
--- rift runs -- and that callback queues each start with `vim.schedule`,
--- from a config it copied before anything here could change it. One turn
--- would report before those starts have run, and a reaction that stops
--- rift's server would find no client to stop, then watch Neovim start it.
local function schedule_report()
  if flush_scheduled or #enable_pending == 0 then
    return
  end
  flush_scheduled = true
  vim.schedule(function()
    vim.schedule(function()
      flush_scheduled = false
      local seen, names = {}, {}
      for _, name in ipairs(enable_pending) do
        if not seen[name] then
          seen[name] = true
          names[#names + 1] = name
        end
      end
      enable_pending = {}

      local callback = enable_callback
      if callback and #names > 0 then
        local ok, err = pcall(callback, names)
        if not ok then
          log.debug(
            string.format(
              'rift: reacting to an enable of %s failed: %s',
              table.concat(names, ', '),
              tostring(err)
            )
          )
        end
      end
    end)
  end)
end

---@return boolean installed
local function install()
  if original then
    return true
  end

  local mt = getmetatable(vim.lsp.config)
  if type(mt) ~= 'table' or type(mt.__newindex) ~= 'function' then
    log.debug('rift: vim.lsp.config is not shaped as expected; its writes are not guarded')
    return false
  end

  metatable, original = mt, mt.__newindex
  mt.__newindex = wrapper

  if type(vim.lsp.enable) == 'function' then
    local enable = vim.lsp.enable
    original_enable = enable
    enable_wrapper = function(name, on)
      if not enabling then
        for _, n in ipairs(type(name) == 'table' and name or { name }) do
          local was = user_enabled[n]
          user_enabled[n] = on ~= false
          -- Only a flip: a FileType callback calls enable on every buffer.
          -- Not for a server rift still holds: the startup connect has not
          -- decided yet and will see it.
          if on ~= false and not was and enable_callback and not holds[n] then
            enable_pending[#enable_pending + 1] = n
          end
        end
        schedule_report()
      end
      return enable(name, on)
    end
    vim.lsp.enable = enable_wrapper
  end
  return true
end

local function uninstall()
  if not original then
    return
  end

  -- Restore only while the handler is still rift's. If something wrapped it
  -- after rift did, restoring would cut that out; with no overlays left the
  -- wrapper only passes writes through, so it stays in the chain.
  ---@diagnostic disable-next-line: need-check-nil
  if metatable.__newindex == wrapper then
    ---@diagnostic disable-next-line: need-check-nil
    metatable.__newindex = original
    metatable, original = nil, nil
    -- Put `vim.lsp.enable` back too. If something replaced it after rift,
    -- leave that alone: rift's wrapper only records and passes calls on.
    if original_enable and vim.lsp.enable == enable_wrapper then
      vim.lsp.enable = original_enable
    end
    original_enable, enable_wrapper = nil, nil
  end
end

--- Uninstall once there is nothing left to guard or hold.
local function uninstall_if_idle()
  if next(overlays) == nil and next(holds) == nil then
    uninstall()
  end
end

--- Register rift's config for `name` and keep it over later writes.
---
--- This *is* rift's write, not a note beside it: a reconnect registers a new
--- `cmd` for a server that is already guarded, and a wrapper still holding
--- the old overlay would put the old one straight back.
---
--- A held server is given its user config back first, so rift's write lands
--- on exactly what it would have without the hold -- including for an
--- adapter that sets no `root_dir`, which would otherwise keep the held one
--- and never start.
---@param name string
---@param conf table as `lsp.attach` built it
function M.apply(name, conf)
  local hold = holds[name]
  if hold then
    holds[name] = nil
    restore(name, hold.snapshot)
  end

  -- Only before rift's first write: a reconnect's entry already carries
  -- rift's config, which is not the user's to get back.
  if not overlays[name] and configs() then
    owned[name] = { snapshot = hold and hold.snapshot or capture(name, nil) }
  end
  if user_enabled[name] == nil and type(vim.lsp.is_enabled) == 'function' then
    user_enabled[name] = vim.lsp.is_enabled(name)
  end

  overlays[name] = vim.deepcopy(conf)
  overridden[name] = overridden[name] or 0
  install()

  local ok, err = write(name, conf)
  if not ok then
    M.clear(name)
    error(err, 0)
  end
end

--- Stop guarding `name` and give it back the user's config. Starts nothing
--- by itself. Uninstalls once nothing is guarded or held.
---@param name string
function M.clear(name)
  local own = owned[name]
  overlays[name] = nil
  overridden[name] = nil
  owned[name] = nil
  if own then
    local ok, err = restore(name, own.snapshot)
    if not ok then
      log.warn(string.format('rift: could not give `%s` its config back: %s', name, tostring(err)))
    end
  end
  uninstall_if_idle()
end

--- Hold `names` until rift decides whether to run them.
---
--- Each keeps the user's config, with a `root_dir` that never resolves:
--- their config can still enable it, and nothing starts. Holds nothing on a
--- Neovim whose internals are not what this expects, which leaves startup
--- as it was without the hold.
---@param names string[]
---@return string[] held the names now held
function M.hold(names)
  if #names == 0 or not configs() or not install() then
    return {}
  end

  local held = {}
  for _, name in ipairs(names) do
    if not holds[name] and not overlays[name] then
      holds[name] = { snapshot = capture(name, nil) }
      local ok, err = write(name, { root_dir = hold_root })
      if ok then
        held[#held + 1] = name
        for _, client in ipairs(vim.lsp.get_clients({ name = name, _uninitialized = true })) do
          if not client:is_stopped() then
            late[name] = true
          end
        end
      else
        holds[name] = nil
        log.debug(string.format('rift: could not hold `%s`: %s', name, tostring(err)))
      end
    end
  end

  uninstall_if_idle()
  return held
end

--- Give `name` back the user's config. Starts nothing by itself.
---@param name string
---@return boolean released whether it was held
function M.release(name)
  local hold = holds[name]
  if not hold then
    return false
  end

  holds[name] = nil
  local ok, err = restore(name, hold.snapshot)
  if not ok then
    log.warn(string.format('rift: could not release `%s`: %s', name, tostring(err)))
  end
  uninstall_if_idle()
  return true
end

--- Release everything still held, and let Neovim start what the user's
--- config enables for the buffers already open -- through its own enable
--- callback only, as `vim.lsp.enable` itself does, so no other `FileType`
--- handler runs again.
---@return string[] released, sorted
function M.release_all()
  local names = vim.tbl_keys(holds)
  table.sort(names)
  for _, name in ipairs(names) do
    M.release(name)
  end

  if #names > 0 then
    local ok, autocmds = pcall(vim.api.nvim_get_autocmds, {
      group = 'nvim.lsp.enable',
      event = 'FileType',
    })
    if ok and #autocmds > 0 then
      pcall(vim.cmd, 'doautoall <nomodeline> nvim.lsp.enable FileType')
    end
  end

  return names
end

--- Enable or disable `name` on rift's behalf: not recorded as the user's.
---@param name string
---@param on boolean?
function M.enable(name, on)
  enabling = true
  local ok, err = pcall(vim.lsp.enable, name, on)
  enabling = false
  if not ok then
    error(err, 0)
  end
end

--- Whether the user's config has `name` enabled, as far as rift saw. Unlike
--- `vim.lsp.is_enabled` it does not count rift's own enable of a server it
--- attached. `nil` when rift has not seen the server at all.
---@param name string
---@return boolean?
function M.user_enabled(name)
  return user_enabled[name]
end

--- Be told when the user's config enables a server -- through any
--- `vim.lsp.enable` that is not rift's -- that it had not enabled before.
--- Called with the names, once per burst, after the call that enabled them
--- has returned. Never for a server still held, a disable, or an enable
--- of one the user already had enabled.
---
--- This is what lets a config that enables its servers on their first
--- `FileType`, long after the startup connect, still be heard. `nil`
--- removes it. Only one: `session` owns it.
---@param fn (fun(names: string[]))?
function M.on_enable(fn)
  enable_callback = fn
  enable_pending = {}
end

--- Give `names` back to the user's config: enable again each one it had
--- enabled, which starts its server on the buffers already open. Call only
--- once rift has stopped managing them for good, and after `clear`, so the
--- config Neovim resolves is the user's.
---@param names string[]
---@return string[] enabled the ones enabled again
function M.hand_back(names)
  local enabled = {}
  for _, name in ipairs(names) do
    if user_enabled[name] and not overlays[name] then
      user_enabled[name] = nil
      -- Giving it back is not the user enabling it again.
      enabling = true
      local ok, err = pcall(vim.lsp.enable, name)
      enabling = false
      if ok then
        enabled[#enabled + 1] = name
      else
        log.warn(string.format('rift: could not enable `%s` again: %s', name, tostring(err)))
      end
    end
  end
  return enabled
end

--- Stop guarding and holding everything, starting nothing.
function M.reset()
  for name in pairs(holds) do
    M.release(name)
  end
  for name in pairs(overlays) do
    M.clear(name)
  end
  late = {}
  user_enabled = {}
  enable_callback, enable_pending = nil, {}
end

--- Whether rift is guarding `name`.
---@param name string
---@return boolean
function M.guards(name)
  return overlays[name] ~= nil
end

--- Whether `name` is held, or with no name, every held server.
---@param name string?
---@return boolean|string[]
function M.holding(name)
  if name then
    return holds[name] ~= nil
  end
  local names = vim.tbl_keys(holds)
  table.sort(names)
  return names
end

--- Servers that already had a client when rift began holding them.
---@return string[] sorted
function M.late()
  local names = vim.tbl_keys(late)
  table.sort(names)
  return names
end

--- How many writes since `name` was attached carried a `cmd` that was not
--- rift's, and were overridden.
---@param name string
---@return integer
function M.overridden(name)
  return overridden[name] or 0
end

--- `installed`: writes to guarded servers keep rift's config.
--- `unavailable`: there is something to guard, but Neovim's internals are not
--- what the guard expects.
--- `idle`: nothing attached, nothing to guard.
---@return 'installed'|'unavailable'|'idle'
function M.status()
  if original then
    return 'installed'
  end
  if next(overlays) ~= nil then
    return 'unavailable'
  end
  return 'idle'
end

return M
