--- rift.nvim: LSP/DAP/NeoTest access to Docker-only project dependencies.
local log = require('rift.log')

local M = {}

local defaults = {
  log_level = 'info',
}

M.options = vim.deepcopy(defaults)

--- Configure rift. Merges opts over the defaults.
---@param opts table?
function M.setup(opts)
  if vim.fn.has('nvim-0.12') == 0 then
    log.error('rift.nvim requires Neovim 0.12+')
    return
  end

  M.options = vim.tbl_deep_extend('force', vim.deepcopy(defaults), opts or {})
end

return M
