--- debugpy: Python. Speaks DAP over stdio and runs on the image's own
--- interpreter, from rift's copy: nothing is installed in the image.
local M = {}

M.name = 'debugpy'
M.types = { 'python', 'debugpy' }
M.wire_type = 'debugpy'
M.language = 'python'
M.provision = { kind = 'python_package', package = 'debugpy', bin = 'debugpy' }

function M.check(ctx)
  if ctx.config.request ~= 'launch' then
    return 'attaching to a running Python program is not supported yet; use `request = "launch"`'
  end
  if not ctx.info.interpreter then
    return 'there is no Python in this image'
  end
  return nil
end

function M.command(ctx)
  return {
    entrypoint = ctx.info.interpreter,
    -- By path rather than `-m`, so the app's `PYTHONPATH` stays its own.
    args = { ctx.server_bin .. '/adapter' },
    -- Or a debug run leaves `__pycache__` in the checkout.
    env = { PYTHONDONTWRITEBYTECODE = '1' },
  }
end

--- `value` with every host project path in it swapped for the app's own. A
--- `:`-separated list, like `PYTHONPATH`, is taken apart.
---@param ctx rift.dap.Ctx
---@param value any
---@return any
local function rebase(ctx, value)
  if type(value) ~= 'string' then
    return value
  end
  local parts = vim.split(value, ':', { plain = true })
  for i, part in ipairs(parts) do
    if part == ctx.root or vim.startswith(part, ctx.root .. '/') then
      parts[i] = ctx.remote_root .. part:sub(#ctx.root + 1)
    end
  end
  return table.concat(parts, ':')
end

--- Whether the program runs at the path the app has the project at.
---
--- An editable install or a `PYTHONPATH` in the image names that path, so
--- Python started at the host path would still import the project from
--- there, and a breakpoint set at the host path would never be hit. A
--- project that is only copied into the image is stale there, so that one
--- runs at the host path, where the developer's files are.
---@param ctx rift.dap.Ctx
---@return boolean
local function at_app_path(ctx)
  return ctx.project_mount ~= nil and ctx.remote_root ~= ctx.root
end

function M.prepare(ctx, config)
  -- An interpreter named in the configuration is the host's.
  config.pythonPath = nil
  config.python = { ctx.info.interpreter }
  -- A child process connects back over TCP, which takes `rift-relay`
  -- (RIFT-22). Left on, a child would wait for a client that never comes.
  config.subProcess = false

  if not at_app_path(ctx) then
    return
  end
  config.program = rebase(ctx, config.program)
  config.cwd = rebase(ctx, config.cwd)
  for _, key in ipairs({ 'args', 'env' }) do
    if type(config[key]) == 'table' then
      config[key] = vim.tbl_map(function(value)
        return rebase(ctx, value)
      end, config[key])
    end
  end
  config.pathMappings = config.pathMappings
    or { { localRoot = ctx.root, remoteRoot = ctx.remote_root } }
end

return M
