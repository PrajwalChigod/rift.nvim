--- codelldb: Rust, C, C++, Zig. Speaks stdio since 1.11. glibc only.
local provision = require('rift.provision')

local M = {}

M.name = 'codelldb'
M.types = { 'codelldb', 'lldb' }
M.wire_type = 'lldb'
M.version = 'v1.12.3'
M.provision = {
  kind = 'release_dir',
  repo = 'vadimcn/codelldb',
  dir = 'codelldb',
  subdir = 'adapter',
  bin = 'codelldb',
  asset = function(p)
    return string.format('codelldb-linux-%s.vsix', p.arch_npm)
  end,
  -- luacheck: push ignore 631
  checksum = {
    ['codelldb-linux-x64.vsix'] = '1cd7f386598022b51a5b93b9ffa23e812b23f519cfe1833384ec4bef4bfd1be1',
    ['codelldb-linux-arm64.vsix'] = '0887f67d440554617894266f80706b700907c36b95e6e49d23b95a0e05318101',
  },
  -- luacheck: pop
}

function M.check(ctx)
  if provision.libc(ctx.cfg, ctx.app, ctx.root) == 'musl' then
    return 'codelldb needs glibc and this image has musl; install gdb 14.1 or newer in it and '
      .. 'use `type = "gdb"`'
  end
  return nil
end

function M.command(ctx)
  local attach = ctx.config.request == 'attach'
  return {
    entrypoint = ctx.server_bin,
    args = {},
    share_pid = attach,
    user = attach and '0:0' or nil,
  }
end

function M.prepare(ctx, config)
  config.pid = config.pid or config.processId
  config.processId = nil
  -- The binary names its sources where the app built it.
  if ctx.remote_root ~= ctx.root then
    config.sourceMap = config.sourceMap or { [ctx.remote_root] = ctx.root }
  end
  -- Docker's default seccomp profile refuses the call that would do it.
  config.initCommands =
    vim.list_extend({ 'settings set target.disable-aslr false' }, config.initCommands or {})
  if config.request == 'launch' and not config.terminal and not config.console then
    config.terminal = 'console'
  end
end

return M
