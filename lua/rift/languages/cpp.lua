--- C++ toolchain introspection.
---
--- The same module as C with one value changed. clangd serves both from a
--- single adapter and takes its flags from `compile_commands.json` either
--- way, so the only difference is which compiler rift asks the image about
--- when reporting what it contains.
local c = require('rift.languages.c')

local M = vim.tbl_extend('force', {}, c)

M.name = 'cpp'
M.compiler = 'c++'

--- Passes the language and compiler explicitly. Copying `c`'s functions
--- does not rebind what they close over, so inheriting `resolve` unchanged
--- would probe `cc` and read `languages.c` here too.
---@param cfg table
---@param app table
---@param root string
---@return table
function M.resolve(cfg, app, root)
  return c.resolve_for(M.name, M.compiler, cfg, app, root)
end

return M
