--- C++: the C module with the language name changed. clangd serves both
--- from a single adapter and takes its flags from `compile_commands.json`
--- either way, so the only difference is which `languages.<lang>.build_dir`
--- is read first.
local c = require('rift.languages.c')

local M = vim.tbl_extend('force', {}, c)

M.name = 'cpp'

--- Passes the language explicitly. Copying `c`'s functions does not rebind
--- what they close over, so inheriting `resolve` unchanged would read
--- `languages.c` here too.
---@param cfg table
---@param _app table
---@param root string
---@return table
function M.resolve(cfg, _app, root)
  return c.resolve_for(M.name, cfg, root)
end

return M
