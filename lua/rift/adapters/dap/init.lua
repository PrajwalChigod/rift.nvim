--- Debug adapter registry: one module per adapter.
---
--- An adapter says how it is delivered, how its process is started in a
--- tooling container, and which values of a launch configuration mean
--- something else there. It never sees nvim-dap: `rift.dap` does.
local M = {}

---@class rift.dap.Ctx
---@field cfg table
---@field app table from `container.inspect`
---@field root string host project path, the same path in the container
---@field config table the configuration, as nvim-dap will send it
---@field server_bin string in-container path of the adapter
---@field relay string in-container path of `rift-relay`
---@field info table what the image's toolchain says (`languages.introspect`)
---@field state string in-container writable directory of this session
---@field remote_root string where the app has the project
---@field project_mount table? the app's bind mount that holds the project

---@class rift.dap.Command
---@field entrypoint string
---@field args string[]
---@field env table<string, string>?
---@field share_pid (boolean|'plain')? join the app's pid namespace, for attach
---@field user string? run as this user instead of the app's

---@class rift.dap.Adapter
---@field name string
---@field types string[] nvim-dap `type`s it stands in for
---@field wire_type string `type` the adapter expects in the request
---@field language string? language module to introspect
---@field provision table
---@field version string? the version rift was tested with
---@field check? fun(ctx: rift.dap.Ctx): string? why this image cannot be debugged
---@field command fun(ctx: rift.dap.Ctx): rift.dap.Command?, string?
---@field mounts? fun(ctx: rift.dap.Ctx): table[] extra mounts for `run.argv`
---@field prepare fun(ctx: rift.dap.Ctx, config: table)

M.names = { 'debugpy', 'delve', 'js_debug', 'codelldb', 'gdb' }

---@param name string
---@return rift.dap.Adapter
function M.get(name)
  return require('rift.adapters.dap.' .. name)
end

--- The adapter that stands in for nvim-dap's `type`, or nil when rift
--- leaves that type alone.
---@param kind any
---@return rift.dap.Adapter?
function M.for_type(kind)
  for _, name in ipairs(M.names) do
    local adapter = M.get(name)
    if vim.tbl_contains(adapter.types, kind) then
      return adapter
    end
  end
  return nil
end

--- `rift-relay`, delivered like an adapter but never attached as one.
M.relay = {
  name = 'rift-relay',
  provision = {
    kind = 'go_source',
    source = 'rift-relay',
    bin = 'rift-relay',
    builder_image = 'golang:1.25-alpine',
  },
}

return M
