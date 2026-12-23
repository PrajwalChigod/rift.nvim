--- rift.nvim: LSP/DAP/NeoTest access to Docker-only project dependencies.
local log = require('rift.log')

local M = {}

--- The plugin version, for `:checkhealth rift` and bug reports. Always the
--- latest release: a change bumps this and `CHANGELOG.md` in its own PR, and
--- the release tags that commit, so `main` is always the last released code.
M.version = '0.2.0'

local defaults = {
  log_level = 'info',
  --- Connect on startup when the project is already bound.
  auto_connect = true,
  --- Milliseconds to hold back the servers rift may run while it connects
  --- at startup, before releasing them to the user's own config. 0 holds
  --- until connecting finishes, however long that takes. Long enough for
  --- any warm connect many times over; a first-time install (a gopls
  --- build) outlasts it, and the user's server runs until rift takes over.
  hold_timeout = 30000,
  --- Keep std's source for rust-analyzer and cargo's build folder on
  --- Docker volumes, which a VM engine reads at native speed. Mirrored into
  --- `.rift.json`; rift warns when the two differ.
  volumes = true,
}

M.options = vim.deepcopy(defaults)

--- The armed hold timeout, while there is one.
---@type uv.uv_timer_t?
local hold_timer

local function cancel_hold_timer()
  if hold_timer then
    hold_timer:stop()
    if not hold_timer:is_closing() then
      hold_timer:close()
    end
    hold_timer = nil
  end
end

--- The bound project Neovim started in, or nil.
---
--- The `filereadable` check comes first so a Neovim started anywhere else
--- makes no docker call at all -- the plugin has to cost nothing in projects
--- that do not use it.
---@return string? root
---@return table? cfg
local function bound_project()
  local config = require('rift.config')
  local root = config.root()

  if vim.fn.filereadable(config.path(root)) == 0 then
    return nil, nil
  end

  local cfg = config.load(root)
  if not cfg or not cfg.container then
    return nil, nil
  end

  return root, cfg
end

--- Hold back every server rift may run for this project until the startup
--- connect decides.
---
--- Without it, a server the user's config enables on the `FileType` of the
--- file Neovim was started with runs from the host until rift connects --
--- for `rust-analyzer`, that is the project's build scripts running on the
--- host. Costs no docker call: the names come from marker files and the
--- adapter registry.
---@param cfg table
---@param root string
local function hold(cfg, root)
  local guard = require('rift.lsp.guard')
  local held = guard.hold(require('rift.session').manageable_servers(cfg, root))
  if #held == 0 then
    return
  end
  log.debug('rift: holding ' .. table.concat(held, ', ') .. ' until connected')

  cancel_hold_timer()
  local timeout = tonumber(M.options.hold_timeout) or 0
  if timeout <= 0 then
    return
  end

  hold_timer = vim.uv.new_timer()
  ---@diagnostic disable-next-line: need-check-nil
  hold_timer:start(
    timeout,
    0,
    vim.schedule_wrap(function()
      cancel_hold_timer()
      -- Name only what the user's config enables: the hold covers every
      -- server rift might run, and most of those the user never asked for.
      local started = vim.tbl_filter(function(name)
        return vim.lsp.is_enabled(name)
      end, guard.release_all())
      if #started > 0 then
        log.warn(
          string.format(
            'rift: not connected after %gs; starting your own %s meanwhile. '
              .. 'rift replaces them when it connects.',
            timeout / 1000,
            table.concat(started, ', ')
          )
        )
      end
    end)
  )
end

--- The startup connect, in the background, then release whatever rift did
--- not attach -- on every path, errors included, so a connect that fails
--- leaves the user's own servers working as they would without rift.
---
--- The release is the task's completion rather than a `pcall` around the
--- connect: the connect yields while docker runs, and a `pcall` is not a
--- place to yield from on every Lua Neovim may be built with.
---@param root string
local function connect(root)
  local session = require('rift.session')
  session.enqueue('connect:' .. root, function()
    session.connect(root)
  end, {
    done = function(ok, err)
      cancel_hold_timer()
      require('rift.lsp.guard').release_all()
      if not ok then
        log.error('rift: connecting failed: ' .. tostring(err))
      end
    end,
  })
end

--- Configure rift. Merges opts over the defaults.
---@param opts table?
function M.setup(opts)
  if vim.fn.has('nvim-0.12') == 0 then
    log.error('rift.nvim requires Neovim 0.12+')
    return
  end

  M.options = vim.tbl_deep_extend('force', vim.deepcopy(defaults), opts or {})
  log.set_level(M.options.log_level)
  log.rotate()

  if not M.options.auto_connect then
    return
  end

  local root, cfg = bound_project()
  if not root or not cfg then
    return
  end

  -- Now, not at `VimEnter`: the file Neovim was started with fires its
  -- `FileType` before that, and the hold has to be in place first.
  hold(cfg, root)

  -- Lazy loaders often call `setup()` after startup, in which case `VimEnter`
  -- has already fired and would never come again.
  if vim.v.vim_did_enter == 1 then
    connect(root)
    return
  end

  vim.api.nvim_create_autocmd('VimEnter', {
    group = vim.api.nvim_create_augroup('rift', { clear = true }),
    once = true,
    callback = function()
      connect(root)
    end,
  })
end

return M
