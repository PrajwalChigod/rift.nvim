--- Keep rift's config for a server when something writes to it after rift
--- connected.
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
--- Scoped to the servers rift has attached, for as long as they stay
--- attached; every other write goes straight through. This reaches into
--- Neovim's internals, so it installs only when they look the way it expects
--- and otherwise does nothing: `:RiftConnect` still repairs what it could not
--- prevent, and `:checkhealth rift.lsp` says the guard is missing.
local log = require('rift.log')

local M = {}

--- name → the config rift registered for it: `lsp.attach`'s whole table,
--- so reapplying it gives the same result as rift's write coming last.
local overlays = {}

--- name → how many later writes carried a `cmd` other than rift's.
local overridden = {}

--- The metatable whose `__newindex` rift wrapped, and the handler it
--- replaced. Both nil while not installed.
---@type table?
local metatable
---@type function?
local original

--- Set while rift writes its own config, which re-enters the wrapper.
local applying = false

---@param cmd any
---@return string
local function describe_cmd(cmd)
  if type(cmd) == 'table' then
    return table.concat(vim.tbl_map(tostring, cmd), ' ')
  end
  return tostring(cmd)
end

--- Write `overlay` for `name` through the public call form, so Neovim merges
--- it and invalidates its own caches. rift never touches `_configs`.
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

---@param self table
---@param name string
---@param cfg table
local function wrapper(self, name, cfg)
  -- Neovim's own handler first, unchanged: it validates, and an invalid
  -- write should fail exactly as it would without rift.
  ---@diagnostic disable-next-line: need-check-nil
  original(self, name, cfg)

  local overlay = overlays[name]
  if applying or not overlay then
    return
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
          describe_cmd(cfg.cmd)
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
  end
end

--- Register rift's config for `name` and keep it over later writes.
---
--- This *is* rift's write, not a note beside it: a reconnect registers a new
--- `cmd` for a server that is already guarded, and a wrapper still holding
--- the old overlay would put the old one straight back.
---@param name string
---@param conf table as `lsp.attach` built it
function M.apply(name, conf)
  overlays[name] = vim.deepcopy(conf)
  overridden[name] = overridden[name] or 0
  install()

  local ok, err = write(name, conf)
  if not ok then
    M.clear(name)
    error(err, 0)
  end
end

--- Stop guarding `name`. Uninstalls once nothing is guarded.
---@param name string
function M.clear(name)
  overlays[name] = nil
  overridden[name] = nil
  if next(overlays) == nil then
    uninstall()
  end
end

--- Stop guarding everything.
function M.reset()
  for name in pairs(overlays) do
    M.clear(name)
  end
end

--- Whether rift is guarding `name`.
---@param name string
---@return boolean
function M.guards(name)
  return overlays[name] ~= nil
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
