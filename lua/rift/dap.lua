--- Debugging through nvim-dap, in the bound project's container.
---
--- The developer keeps their own nvim-dap configurations and keymaps. For a
--- bound project rift answers for the adapter types it knows: it points the
--- configuration at an adapter of its own, which runs in a tooling
--- container, one per debug session. Unbound projects and types rift does
--- not know go to the developer's own adapters, untouched.
---
--- nvim-dap only ever sees an `executable` adapter: `docker run` with the
--- adapter's DAP bytes on stdio. No port is published.
local adapters = require('rift.adapters.dap')
local async = require('rift.async')
local config_file = require('rift.config')
local container = require('rift.container')
local languages = require('rift.languages')
local log = require('rift.log')
local path = require('rift.path')
local provision = require('rift.provision')
local run = require('rift.run')
local usage = require('rift.usage')

local M = {}

--- What rift's adapters are called in `dap.adapters`: `rift.debugpy`. A
--- configuration may name one itself.
local PREFIX = 'rift.'

--- The first debug start on a cold cache downloads; nvim-dap waits for the
--- adapter without a limit there, so only the container's own start has to
--- fit in here.
local INITIALIZE_TIMEOUT = 30

--- How long a session started during the startup connect waits for it.
local CONNECT_TIMEOUT = 60000

--- Where the app has the project: the destination of the bind mount that
--- holds it, or the image's working directory when the source was copied in.
---@param app table
---@param root string
---@return string
function M.remote_root(app, root)
  local mount = container.project_mount(app, root)
  if mount then
    return path.new(app.mounts):to_container(root) or mount.destination
  end
  return app.workdir ~= '' and app.workdir or root
end

--- The project a debug session started now belongs to, or nil to leave it
--- to the host: the bound one, or the one rift is connecting to at this
--- moment, which must not fall back to the host's adapter.
---@return table? cfg
---@return string? root
local function project()
  -- `rift.session` requires this module.
  local session = require('rift.session')
  local bound = session.current()
  if bound then
    return bound.cfg, bound.root
  end
  local root = config_file.root()
  if session.busy() and vim.fn.filereadable(config_file.path(root)) == 1 then
    return config_file.load(root), root
  end
  return nil
end

--- Whether `config` is about the project at `root`. The program it names
--- decides, or its working directory; when neither is a plain path yet
--- (`${file}`, a function), the current file does, or the working directory
--- from a window that shows no file, like a debugger's own.
---@param config table
---@param root string
---@return boolean
local function belongs(config, root)
  for _, key in ipairs({ 'program', 'cwd' }) do
    local value = config[key]
    if type(value) == 'string' and vim.startswith(value, '/') and not value:find('${', 1, true) then
      return path.under(value, root)
    end
  end
  if vim.b.rift_remote then
    return true
  end
  local file = vim.bo.buftype == '' and vim.api.nvim_buf_get_name(0) or ''
  return path.under(file ~= '' and file or vim.fn.getcwd(), root)
end

--- `config`, pointed at rift's adapter when it is about the bound project
--- and rift has one for its type. The caller's table is never written to:
--- nvim-dap keeps it for `run_last`.
---@param config table
---@return table
function M.retarget(config)
  local cfg, root = project()
  local adapter = cfg and adapters.for_type(cfg, config.type)
  if not adapter or not belongs(config, root) then
    return config
  end
  local copy = setmetatable(vim.tbl_extend('force', {}, config), getmetatable(config))
  copy.type = PREFIX .. adapter.name
  -- nvim-dap's `pick_process` would list the host's processes.
  if type(copy.processId) == 'function' then
    copy.processId = nil
  end
  return copy
end

--- Start what one debug session needs: the adapter in the cache, and the
--- `docker run` nvim-dap spawns it with.
---@param adapter rift.dap.Adapter
---@param config table
---@return table? nvim-dap adapter
---@return string? err
local function build(adapter, config)
  local session = require('rift.session')
  async.wait(CONNECT_TIMEOUT, function()
    return session.current() ~= nil or not session.busy()
  end, 100)
  local bound = session.current()
  if not bound then
    return nil, 'the project is not connected; run :RiftConnect, or :RiftInit in a new project'
  end
  local cfg, app, root = bound.cfg, bound.app, bound.root

  local resolved, lerr = languages.introspect(cfg, app, root, adapter.language)
  if not resolved then
    return nil, lerr
  end
  local ctx = {
    cfg = cfg,
    app = app,
    root = root,
    config = config,
    info = resolved.info,
    remote_root = M.remote_root(app, root),
    project_mount = container.project_mount(app, root),
  }
  local refusal = adapter.check(ctx)
  if refusal then
    return nil, refusal
  end

  local server_bin, serr = provision.ensure(cfg, app, adapter, {
    root = root,
    version = adapters.version(cfg, adapter.name),
    language_version = resolved.info.version,
  })
  if not server_bin then
    return nil, serr
  end
  ctx.server_bin = server_bin

  local command = adapter.command(ctx)
  local name = run.name(root, 'dap-' .. adapter.name)
  local bin_mount = run.bin_mount(app)
  local mounts = resolved.info.extra_mounts
  local argv = run.argv(cfg, {
    app = app,
    project = root,
    entrypoint = command.entrypoint,
    args = command.args,
    env = vim.tbl_extend('force', resolved.env, command.env or {}),
    name = name,
    server = 'dap-' .. adapter.name,
    kind = 'dap',
    bin_mount = bin_mount,
    extra_mounts = mounts,
  })
  usage.record(root, adapter.name, usage.server_paths(bin_mount, server_bin, nil, mounts))
  log.debug('rift.dap: ' .. table.concat(argv, ' '))

  return {
    type = 'executable',
    command = argv[1],
    args = vim.list_slice(argv, 2),
    options = { initialize_timeout_sec = INITIALIZE_TIMEOUT },
    enrich_config = function(raw, on_config)
      local copy = vim.deepcopy(raw)
      copy.type = adapter.wire_type
      copy.cwd = copy.cwd or root
      adapter.prepare(ctx, copy)
      on_config(copy)
    end,
    -- nvim-dap ignores it; it is how rift knows its own sessions.
    rift = { container = name, docker = argv[1], docker_args = cfg.docker.args },
  }
end

---@param adapter rift.dap.Adapter
---@return function nvim-dap adapter factory
local function factory(adapter)
  return function(callback, config)
    local built, err
    async.run(function()
      built, err = build(adapter, config)
    end, function(ok, crash)
      vim.schedule(function()
        if ok and built then
          callback(built)
          return
        end
        local why = tostring(not ok and crash or err)
        log.error('rift: cannot debug: ' .. why:gsub('^rift: ', ''))
      end)
    end)
  end
end

--- Run a program the debugger wants in a terminal in the debug container,
--- not on the host. Set on the session, since nvim-dap refuses an adapter
--- that replaces its own handlers.
---@param session table
local function patch(session)
  local rift = session.adapter.rift
  if not rift then
    return
  end
  local handlers = session.handlers.reverse_requests
  local terminal = handlers.runInTerminal
  handlers.runInTerminal = function(self, request)
    local body = request.arguments
    local argv = vim.list_extend({ rift.docker }, rift.docker_args or {})
    vim.list_extend(argv, { 'exec', '-it' })
    if body.cwd and body.cwd ~= '' then
      vim.list_extend(argv, { '-w', body.cwd })
    end
    for key, value in pairs(body.env or {}) do
      if type(value) == 'string' then
        vim.list_extend(argv, { '-e', key .. '=' .. value })
      end
    end
    argv[#argv + 1] = rift.container
    body.args = vim.list_extend(argv, body.args)
    body.env, body.cwd = nil, nil
    -- The pid nvim-dap answers with is docker's, on the host, and means
    -- another process in the container. It is optional, so leave it out.
    local proxy = setmetatable({
      response = function(_, req, payload)
        if payload.body then
          payload.body = vim.empty_dict()
        end
        self:response(req, payload)
      end,
    }, { __index = self })
    terminal(proxy, request)
  end
end

--- End every debug session that runs in a container. The containers go with
--- them; `session.disconnect` waits for that.
function M.terminate_all()
  local dap = package.loaded.dap
  if not dap then
    return
  end
  for _, session in pairs(dap.sessions()) do
    if session.adapter.rift then
      session:disconnect({ terminateDebuggee = true })
    end
  end
end

--- Add rift to a loaded nvim-dap. Safe to call again.
---@param dap table
function M.hook(dap)
  for _, name in ipairs(adapters.names) do
    dap.adapters[PREFIX .. name] = factory(adapters.get(name))
  end

  -- nvim-dap runs `on_config` listeners in `pairs` order, which changes from
  -- one Neovim to the next. rift has to run before its own expansion, or
  -- `pick_process` asks about the host first; so it wraps that listener.
  local listeners = dap.listeners.on_config
  local expand = listeners['dap.expand_variable']
  if expand and not M.wrapped then
    listeners['dap.expand_variable'] = function(config)
      return expand(M.retarget(config))
    end
    M.wrapped = true
  elseif not expand then
    listeners['rift'] = M.retarget
  end

  dap.listeners.after.initialize['rift'] = patch
end

--- Hook nvim-dap now if it is loaded, else the moment something requires it.
function M.setup()
  if package.loaded.dap then
    M.hook(package.loaded.dap)
    return
  end
  if M.waiting then
    return
  end
  M.waiting = true

  local function searcher(name)
    if name ~= 'dap' then
      return nil
    end
    for i, loader in ipairs(package.loaders) do
      if loader == searcher then
        table.remove(package.loaders, i)
        break
      end
    end
    M.waiting = false
    local ok, dap = pcall(require, 'dap')
    if not ok then
      return '\n\t' .. tostring(dap)
    end
    M.hook(dap)
    return function()
      return dap
    end
  end
  table.insert(package.loaders, 1, searcher)
end

return M
