--- rift.nvim: LSP/DAP/NeoTest access to Docker-only project dependencies.
local log = require('rift.log')

local M = {}

--- The plugin version, for `:checkhealth rift` and bug reports. Bumped by
--- the release; `-dev` between tags.
M.version = '0.1.0-dev'

local defaults = {
  log_level = 'info',
  --- Connect on startup when the project is already bound.
  auto_connect = true,
}

M.options = vim.deepcopy(defaults)

--- Connect if this project has a binding, and only then.
---
--- The `filereadable` check comes first so a Neovim started anywhere else
--- makes no docker call at all -- the plugin has to cost nothing in projects
--- that do not use it.
local function connect_if_bound()
  local config = require('rift.config')
  local root = config.root()

  if vim.fn.filereadable(config.path(root)) == 0 then
    return
  end

  local cfg = config.load(root)
  if not cfg or not cfg.container then
    return
  end

  vim.schedule(function()
    require('rift.session').connect(root)
  end)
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

  if not M.options.auto_connect then
    return
  end

  -- Lazy loaders often call `setup()` after startup, in which case `VimEnter`
  -- has already fired and would never come again.
  if vim.v.vim_did_enter == 1 then
    connect_if_bound()
    return
  end

  vim.api.nvim_create_autocmd('VimEnter', {
    group = vim.api.nvim_create_augroup('rift', { clear = true }),
    once = true,
    callback = connect_if_bound,
  })
end

return M
