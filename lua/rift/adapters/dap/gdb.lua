--- gdb's own DAP interpreter: C, C++, Rust in an image that has gdb >= 14.1.
--- The way in for musl images, where codelldb cannot run.
local M = {}

M.name = 'gdb'
M.types = { 'gdb' }
M.wire_type = 'gdb'
M.provision = nil

function M.command(ctx)
  local args = { '-q', '-i', 'dap' }
  if ctx.remote_root ~= ctx.root then
    vim.list_extend(args, {
      '-iex',
      string.format('set substitute-path %s %s', ctx.remote_root, ctx.root),
    })
  end
  local attach = ctx.config.request == 'attach'
  return { entrypoint = 'gdb', args = args, share_pid = attach, user = attach and '0:0' or nil }
end

function M.prepare(_ctx, config)
  config.pid = config.pid or config.processId
  config.processId = nil
end

return M
