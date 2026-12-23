--- js-debug: Node. The server speaks TCP only and debugs every process in a
--- child session of its own, which connects to the same server again.
local docker = require('rift.docker')
local log = require('rift.log')
local run = require('rift.run')

local M = {}

M.name = 'js_debug'
M.types = { 'pwa-node', 'node' }
M.wire_type = 'pwa-node'
M.language = 'javascript'
M.version = 'v1.151.0'
M.provision = {
  kind = 'release_dir',
  repo = 'microsoft/vscode-js-debug',
  dir = 'js-debug',
  subdir = 'src',
  bin = 'dapDebugServer.js',
  asset = function(p)
    return string.format('js-debug-dap-%s.tar.gz', p.tag)
  end,
  strip = 1,
  -- luacheck: push ignore 631
  checksum = {
    ['js-debug-dap-v1.151.0.tar.gz'] = 'e106f4b93e28240a6d02587709c9b243b866f0fa4a2db3fc44d6e7f69bef27d4',
  },
  -- luacheck: pop
}

--- Node's inspector, opened by SIGUSR1.
local INSPECTOR_PORT = 9229

--- What an image that copied its source in built beside it, and the host
--- checkout does not have.
local BUILT = { 'node_modules', 'dist', 'build' }

--- Docker mounts part of an image (28 or newer) only from the containerd
--- image store; with the classic one the container would not start.
---@param cfg table
---@return boolean
local function can_mount_images(cfg)
  local stdout, code = docker.run(cfg, { 'info', '--format', '{{json .DriverStatus}}' })
  return code == 0 and stdout:find('io.containerd.snapshotter', 1, true) ~= nil
end

--- Mount those directories of the image at the host path, where Node looks
--- for packages and js-debug for source maps.
---@param ctx rift.dap.Ctx
---@return table[]
function M.mounts(ctx)
  if ctx.remote_root == ctx.root or ctx.project_mount then
    return {}
  end
  local wanted = vim.tbl_filter(function(dir)
    local host = ctx.root .. '/' .. dir
    return vim.fn.isdirectory(host) == 0 or next(vim.fn.readdir(host)) == nil
  end, BUILT)
  if #wanted == 0 then
    return {}
  end
  if not can_mount_images(ctx.cfg) then
    log.warn(
      "rift: the image's node_modules cannot be shown to the debugger: Docker does not use the "
        .. 'containerd image store. Turn it on, or bind-mount the project.'
    )
    return {}
  end

  local key = 'image-dirs:' .. table.concat(wanted, ',')
  local answer = run.recall(ctx.root, ctx.app, key)
  if not answer then
    local paths = vim.tbl_map(function(dir)
      return ctx.remote_root .. '/' .. dir
    end, wanted)
    local stdout = run.probe(ctx.cfg, ctx.app, ctx.root, 'node', {
      '-p',
      'JSON.stringify(process.argv.slice(1).filter(require("fs").existsSync))',
      unpack(paths),
    })
    answer = vim.trim(stdout or '')
    if answer == '' then
      return {}
    end
    run.remember(ctx.root, ctx.app, key, answer)
  end
  return vim.tbl_map(function(p)
    return { image_path = p, dst = ctx.root .. p:sub(#ctx.remote_root + 1) }
  end, vim.json.decode(answer))
end

function M.command(ctx)
  local config = ctx.config
  local args = { 'exec', '--port-file', ctx.state .. '/port' }
  local by_pid = config.request == 'attach' and config.processId
  if by_pid then
    vim.list_extend(args, { '--signal-first', tostring(config.processId) .. ':USR1' })
  end
  vim.list_extend(args, { '--', 'node', ctx.server_bin, '0', '127.0.0.1' })
  return { entrypoint = ctx.relay, args = args, share_pid = by_pid and true or nil }
end

function M.prepare(ctx, config)
  if config.request == 'attach' then
    if config.processId then
      config.processId = nil
      config.port = INSPECTOR_PORT
    end
    config.address = config.address or config.host or '127.0.0.1'
    config.host = nil
    config.localRoot = config.localRoot or ctx.root
    config.remoteRoot = config.remoteRoot or ctx.remote_root
    return
  end
  if config.runtimeExecutable and vim.startswith(config.runtimeExecutable, '/') then
    config.runtimeExecutable = nil
  end
  if config.console ~= 'integratedTerminal' then
    config.console = 'internalConsole'
    config.outputCapture = config.outputCapture or 'std'
  end
end

return M
