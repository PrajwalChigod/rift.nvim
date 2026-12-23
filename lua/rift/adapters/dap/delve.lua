--- delve: Go. `dlv dap` serves TCP only, so the relay fronts it.
local M = {}

M.name = 'delve'
M.types = { 'go', 'delve' }
M.wire_type = 'go'
M.language = 'go'
M.provision = {
  kind = 'go_install',
  module = 'github.com/go-delve/delve',
  package = 'github.com/go-delve/delve/cmd/dlv',
  bin = 'dlv',
  builder_image = 'golang:1.25-alpine',
}

--- Modes that run a binary somebody already built, so need no toolchain.
local PREBUILT = { exec = true, core = true, replay = true }

function M.check(ctx)
  if ctx.config.request ~= 'launch' or PREBUILT[ctx.config.mode] or ctx.info.goroot then
    return nil
  end
  return 'there is no Go toolchain in this image, and delve builds the program with it; '
    .. "bind rift to a container of the Dockerfile's build stage"
end

function M.command(ctx)
  local config = ctx.config
  if config.request == 'attach' and not config.processId then
    return {
      entrypoint = ctx.relay,
      args = { 'connect', (config.host or '127.0.0.1') .. ':' .. tostring(config.port) },
    }
  end
  return {
    entrypoint = ctx.relay,
    args = { 'exec', '--', ctx.server_bin, 'dap', '--listen', '127.0.0.1:0' },
    share_pid = config.request == 'attach',
    user = config.request == 'attach' and '0:0' or nil,
  }
end

function M.prepare(ctx, config)
  config.dlvToolPath, config.port, config.host = nil, nil, nil
  -- Without it the program's own output goes to delve's stdout, not the REPL.
  config.outputMode = config.outputMode or 'remote'

  if config.request == 'attach' then
    config.mode = config.processId and 'local' or 'remote'
    config.substitutePath = config.substitutePath or { { from = ctx.root, to = ctx.remote_root } }
    return
  end

  config.mode = config.mode or 'debug'
  if not PREBUILT[config.mode] then
    -- delve's default is `__debug_bin<random>` beside the source.
    config.output = ctx.state .. '/__debug_bin'
  end
  if type(config.program) == 'string' and not vim.startswith(config.program, '/') then
    config.program = vim.fs.normalize(vim.fn.getcwd() .. '/' .. config.program)
  end
  if ctx.remote_root ~= ctx.root and PREBUILT[config.mode] then
    config.substitutePath = config.substitutePath or { { from = ctx.root, to = ctx.remote_root } }
  end
end

return M
