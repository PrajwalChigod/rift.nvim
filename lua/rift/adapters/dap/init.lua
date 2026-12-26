--- Debug adapter registry: one module per adapter.
---
--- An adapter says how it is delivered, how its process is started in a
--- tooling container, and which values of a debug configuration mean
--- something else there. It never sees nvim-dap: `rift.dap` does.
local M = {}

---@class rift.dap.Ctx
---@field cfg table
---@field app table from `container.inspect`
---@field root string host project path, mounted at the same path in the container
---@field remote_root string where the app itself has the project
---@field project_mount table? the app's bind mount that holds the project
---@field config table the configuration, as nvim-dap resolved it
---@field info table what the image's toolchain says (`languages.introspect`)
---@field server_bin string? in-container path of the adapter

---@class rift.dap.Command
---@field entrypoint string
---@field args string[]
---@field env table<string, string>?

---@class rift.dap.Adapter
---@field name string
---@field types string[] nvim-dap `type`s it stands in for
---@field wire_type string the `type` the debugger expects in the request
---@field language string language module to introspect
---@field provision table
---@field check fun(ctx: rift.dap.Ctx): string? why it cannot debug this, or nil
---@field command fun(ctx: rift.dap.Ctx): rift.dap.Command
---@field prepare fun(ctx: rift.dap.Ctx, config: table) rewrites `config` in place

M.names = { 'debugpy' }

---@param name string
---@return rift.dap.Adapter? nil for a name rift does not have
function M.get(name)
  if not vim.list_contains(M.names, name) then
    return nil
  end
  return require('rift.adapters.dap.' .. name)
end

--- The adapter that stands in for nvim-dap's `type`, or nil when rift leaves
--- that type alone. `adapters.dap.aliases` in `.rift.json` goes first: a name
--- adds a type, `false` gives one back to the developer's own adapter.
---@param cfg table
---@param kind any
---@return rift.dap.Adapter?
function M.for_type(cfg, kind)
  if type(kind) ~= 'string' then
    return nil
  end
  local alias = vim.tbl_get(cfg, 'adapters', 'dap', 'aliases', kind)
  if alias ~= nil then
    return alias and M.get(alias) or nil
  end
  for _, name in ipairs(M.names) do
    local adapter = M.get(name)
    if vim.list_contains(adapter.types, kind) then
      return adapter
    end
  end
  return nil
end

--- The version `.rift.json` pins for an adapter, or nil for the latest.
---@param cfg table
---@param name string
---@return string?
function M.version(cfg, name)
  return vim.tbl_get(cfg, 'adapters', 'dap', 'overrides', name, 'version')
end

return M
