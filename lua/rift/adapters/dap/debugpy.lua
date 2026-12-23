--- debugpy: Python. Speaks DAP over stdio, runs on the image's own Python.
local provision = require('rift.provision')

local M = {}

M.name = 'debugpy'
M.types = { 'python', 'debugpy' }
M.wire_type = 'debugpy'
M.language = 'python'
M.provision = { kind = 'python_package', package = 'debugpy', bin = 'debugpy' }

--- Where an attached process listens, in the app's network namespace.
local ATTACH_PORT = 5678

---@param info table
---@return integer minor of a Python 3
local function minor(info)
  return tonumber((info.version or ''):match('^3%.(%d+)')) or 0
end

function M.check(ctx)
  if not ctx.info.interpreter then
    return 'there is no Python in this image'
  end
  if ctx.config.request == 'attach' and ctx.config.processId and minor(ctx.info) < 14 then
    return string.format(
      'attaching to a running process needs Python 3.14, this image has %s; start the app with '
        .. '`python -m debugpy --listen 5678 …` and attach with `connect = { port = 5678 }`',
      ctx.info.version or 'an older one'
    )
  end
  return nil
end

function M.command(ctx)
  local python = ctx.info.interpreter
  local config = ctx.config

  if config.request == 'attach' and config.processId then
    -- Python 3.14's `sys.remote_exec` runs our script inside the app, which
    -- imports debugpy out of this container and serves DAP itself.
    return {
      entrypoint = python,
      args = {
        provision.RIFT_STATE .. '/dap/attach.py',
        tostring(config.processId),
        vim.fs.dirname(ctx.server_bin),
        tostring(ATTACH_PORT),
        ctx.relay,
      },
      share_pid = 'plain',
    }
  end

  if config.request == 'attach' then
    local connect = config.connect or { host = config.host, port = config.port }
    return {
      entrypoint = ctx.relay,
      args = { 'connect', (connect.host or '127.0.0.1') .. ':' .. tostring(connect.port) },
    }
  end

  -- By path rather than `-m`, so the app's `PYTHONPATH` stays its own.
  return {
    entrypoint = python,
    args = { ctx.server_bin .. '/adapter' },
    -- Or a debug run leaves `__pycache__` in the checkout.
    env = { PYTHONDONTWRITEBYTECODE = '1' },
  }
end

--- `value` with a leading host project path swapped for the app's own.
---@param ctx rift.dap.Ctx
---@param value any
---@return any
local function rebase(ctx, value)
  if type(value) ~= 'string' then
    return value
  end
  if value == ctx.root or vim.startswith(value, ctx.root .. '/') then
    return ctx.remote_root .. value:sub(#ctx.root + 1)
  end
  return value
end

--- Whether a launch runs at the path the app has the project at.
---
--- An editable install or a `PYTHONPATH` in the image names that path, so
--- Python started at the host path would still import the project from there,
--- and a breakpoint at the host path would never be hit. Source that is only
--- copied into the image is stale there, so that one runs at the host path.
---@param ctx rift.dap.Ctx
---@return boolean
local function at_app_path(ctx)
  return ctx.project_mount ~= nil and ctx.remote_root ~= ctx.root
end

function M.prepare(ctx, config)
  -- An interpreter named in a host configuration is a host path.
  config.pythonPath = nil
  config.python = config.request == 'launch' and { ctx.info.interpreter } or nil
  if config.request == 'launch' and at_app_path(ctx) then
    config.program = rebase(ctx, config.program)
    config.cwd = rebase(ctx, config.cwd)
    if type(config.args) == 'table' then
      config.args = vim.tbl_map(function(arg)
        return rebase(ctx, arg)
      end, config.args)
    end
    config.pathMappings = config.pathMappings
      or { { localRoot = ctx.root, remoteRoot = ctx.remote_root } }
  end
  if config.request == 'attach' then
    if not config.pathMappings then
      config.pathMappings = { { localRoot = ctx.root, remoteRoot = ctx.remote_root } }
      -- A virtual environment beside the source exists in the image only:
      -- its files keep their container path, and rift's shim fetches them.
      local prefix = ctx.info.prefix
      if prefix and vim.startswith(prefix, ctx.remote_root .. '/') then
        table.insert(config.pathMappings, 1, { localRoot = prefix, remoteRoot = prefix })
      end
    end
    config.processId, config.connect, config.host, config.port = nil, nil, nil, nil
  end
end

--- The script behind attach by pid. It stays alive (as the relay) for the
--- whole session: the app reads debugpy through `/proc/<pid>/root`.
M.ATTACH = [[
import os, socket, sys, tempfile, time

pid, package, port, relay = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), sys.argv[4]

def listening():
    want = "0100007F:%04X" % port
    with open("/proc/net/tcp") as f:
        return any(l.split()[1] == want and l.split()[3] == "0A" for l in f.readlines()[1:])

if not listening():
    root = "/proc/%d/root" % os.getpid()
    script = "%s/attach-%d.py" % (os.path.dirname(os.path.abspath(__file__)), os.getpid())
    with open(script, "w") as f:
        f.write("import sys\nsys.path.insert(0, %r)\ntry:\n    import debugpy\n"
                "    debugpy.listen(('127.0.0.1', %d), in_process_debug_adapter=True)\n"
                "finally:\n    sys.path.remove(%r)\n" % (root + package, port, root + package))
    os.chmod(script, 0o644)
    sys.remote_exec(pid, root + script)
    end = time.monotonic() + 15
    while not listening():
        if time.monotonic() > end:
            sys.exit("the process did not run the attach script in 15 s; it may be idle in C code")
        time.sleep(0.05)
    os.unlink(script)
os.execv(relay, [relay, "connect", "127.0.0.1:%d" % port])
]]

return M
