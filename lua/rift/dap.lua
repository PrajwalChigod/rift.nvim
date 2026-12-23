--- Debugging through nvim-dap, in the bound project's container.
---
--- The developer keeps their own nvim-dap configurations and keymaps. For a
--- bound project rift answers for the adapter types it knows: it points the
--- configuration at an adapter of its own, which runs in a tooling
--- container, one per debug session. Unbound projects and types rift does
--- not know go to the developer's own adapters, untouched.
---
--- nvim-dap only ever sees an `executable` adapter: `docker run` with the
--- adapter's DAP bytes on stdio. Adapters that serve TCP are fronted by
--- `rift-relay`. No port is published.
local adapters = require('rift.adapters.dap')
local async = require('rift.async')
local docker = require('rift.docker')
local languages = require('rift.languages')
local log = require('rift.log')
local path = require('rift.path')
local provision = require('rift.provision')
local run = require('rift.run')

local M = {}

local PREFIX = 'rift.'

--- The first debug start on a cold cache downloads; nvim-dap waits for the
--- adapter factory without a limit, so only the container's own start has
--- to fit in here.
local INITIALIZE_TIMEOUT = 30

--- How long a session started during the startup connect waits for it.
local CONNECT_TIMEOUT = 60000

--- Extra mounts of the debug containers of this session, by destination.
---@type table<string, table>
local mounted = {}

--- For `rift.remote`: a frame may be in a file only a debug container has at
--- that path.
---@return table[]
function M.tooling_mounts()
  return vim.tbl_values(mounted)
end

--- Where the app has the project: the destination of the bind mount that
--- holds it, or the image's working directory when the source was copied in.
---@param app table
---@param root string
---@return string
function M.remote_root(app, root)
  local mount = require('rift.container').project_mount(app, root)
  if mount then
    local host = path.new(app.mounts):to_container(root)
    return host or mount.destination
  end
  return app.workdir ~= '' and app.workdir or root
end

--- The state directory of `rift.dap`, with a directory for one session.
---@param name string container name
---@return string host base
---@return string container base
---@return string container session directory
local function state_dirs(name)
  local host, container = provision.state_dir('dap')
  run.mkdir(host .. '/' .. name)
  vim.uv.fs_chmod(host .. '/' .. name, 511) -- 0777
  return host, container, container .. '/' .. name
end

--- Run `fn` as a rift task and hand its first two results to `done`, on the
--- main loop. A thrown error is reported and `done` gets nil.
---@param fn fun(): any, any
---@param done fun(a: any, b: any)
local function task(fn, done)
  local a, b
  async.run(function()
    a, b = fn()
  end, function(ok, err)
    vim.schedule(function()
      if not ok then
        log.error('rift: debugging failed: ' .. tostring(err))
        a, b = nil, nil
      end
      done(a, b)
    end)
  end)
end

--- Processes of the app container, from inside its pid namespace.
---@param bound table from `session.current`
---@return table[]? processes
---@return string? err
function M.processes(bound)
  local cfg, app, root = bound.cfg, bound.app, bound.root
  local relay, err = provision.ensure(cfg, app, adapters.relay, { root = root })
  if not relay then
    return nil, err
  end
  local argv = run.argv(cfg, {
    app = app,
    project = root,
    entrypoint = relay,
    args = { 'ps' },
    name = run.name(root, 'dap-ps'),
    server = 'dap-ps',
    kind = 'dap',
    bin_mount = run.bin_mount(app),
    share_pid = true,
  })
  local stdout, code, stderr = docker.exec(argv, { timeout = 20000 })
  if code ~= 0 then
    return nil, vim.trim(stderr)
  end
  local list = vim.tbl_filter(function(p)
    -- Not the init and relay of the container that asked.
    return #p.args > 0 and not vim.list_contains(p.args, relay)
  end, vim.json.decode(stdout))
  return list, nil
end

--- Stands in for `processId = pick_process`, which would list the host's
--- processes. Runs in the coroutine nvim-dap expands configurations in.
---@return integer
local function pick_process()
  local co = coroutine.running()
  local bound = require('rift.session').current()
  if not bound then
    log.error('rift: not connected yet; try again once :RiftConnect is done')
    return require('dap').ABORT
  end
  task(function()
    return M.processes(bound)
  end, function(list, err)
    if not list then
      log.error('rift: could not list the processes of the container: ' .. tostring(err))
      coroutine.resume(co, require('dap').ABORT)
      return
    end
    if #list == 1 then
      coroutine.resume(co, list[1].pid)
      return
    end
    vim.ui.select(list, {
      prompt = 'Process in ' .. bound.app.name .. ': ',
      format_item = function(p)
        return string.format('%d  %s', p.pid, table.concat(p.args, ' '))
      end,
    }, function(choice)
      coroutine.resume(co, choice and choice.pid or require('dap').ABORT)
    end)
  end)
  return coroutine.yield()
end
M.pick_process = pick_process

--- Whether a debug session started now is one for the container: the current
--- file belongs to the bound project, or to one rift is connecting to at this
--- moment, which must not fall back to the host's adapter.
---@return boolean
function M.in_bound_project()
  local session = require('rift.session')
  local config = require('rift.config')
  local bound, root = session.current(), config.root()
  if bound then
    return path.under(root, bound.root)
  end
  return session.busy() and vim.fn.filereadable(config.path(root)) == 1
end

--- `config`, pointed at rift's adapter when the project is bound and rift
--- has one for its type. The caller's table is never written to: nvim-dap
--- keeps it for `run_last`.
---@param config table
---@return table
function M.retarget(config)
  local adapter = config.rift ~= false and M.in_bound_project() and adapters.for_type(config.type)
  if not adapter then
    return config
  end
  local copy = setmetatable(vim.tbl_extend('force', {}, config), getmetatable(config))
  copy.type = PREFIX .. adapter.name
  for _, key in ipairs({ 'processId', 'pid' }) do
    if type(copy[key]) == 'function' then
      copy[key] = pick_process
    end
  end
  return copy
end

--- Everything one debug session needs, asked of docker and the cache.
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
    return nil, 'the project is not connected; run :RiftConnect'
  end
  local cfg, app, root = bound.cfg, bound.app, bound.root

  local resolved = adapter.language and languages.introspect(cfg, app, root, adapter.language)
    or { env = {}, info = {} }
  local name = run.name(root, 'dap-' .. adapter.name)
  local ctx = {
    cfg = cfg,
    app = app,
    root = root,
    config = config,
    info = resolved.info,
    remote_root = M.remote_root(app, root),
    project_mount = require('rift.container').project_mount(app, root),
  }

  local refusal = adapter.check and adapter.check(ctx)
  if refusal then
    return nil, refusal
  end

  local rerr, serr
  ctx.relay, rerr = provision.ensure(cfg, app, adapters.relay, { root = root })
  if not ctx.relay then
    return nil, rerr
  end
  if adapter.provision then
    ctx.server_bin, serr =
      provision.ensure(cfg, app, adapter, { root = root, version = adapter.version })
    if not ctx.server_bin then
      return nil, serr
    end
  end
  local state_host, state_dst, state = state_dirs(name)
  ctx.state = state
  vim.fn.writefile(vim.split(adapters.get('debugpy').ATTACH, '\n'), state_host .. '/attach.py')

  local command = adapter.command(ctx)
  local mounts = vim.deepcopy(resolved.info.extra_mounts or {})
  vim.list_extend(mounts, adapter.mounts and adapter.mounts(ctx) or {})
  for _, mount in ipairs(mounts) do
    mounted[mount.dst] = mount
  end
  mounts[#mounts + 1] = { source = state_host, dst = state_dst }

  local argv = run.argv(cfg, {
    app = command.user and vim.tbl_extend('force', app, { user = command.user }) or app,
    project = root,
    entrypoint = command.entrypoint,
    args = command.args,
    env = vim.tbl_extend('force', resolved.env, command.env or {}),
    name = name,
    server = 'dap-' .. adapter.name,
    kind = 'dap',
    bin_mount = run.bin_mount(app),
    extra_mounts = mounts,
    share_pid = command.share_pid,
  })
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
    rift = {
      container = name,
      adapter = adapter.name,
      docker = argv[1],
      relay = ctx.relay,
      port_file = state .. '/port',
      state = state_host .. '/' .. name,
    },
  }
end

--- A child session (js-debug's processes, debugpy's subprocesses) talks to
--- the same adapter over a second connection, made from inside the parent's
--- container, which has it on its own loopback whatever network it is on.
---@param parent table the parent's `rift` table
---@param config table
---@return table
local function child(parent, config)
  local args = { 'exec', '-i', parent.container, parent.relay, 'connect' }
  local connect = config.connect
  if connect then
    args[#args + 1] = string.format('%s:%d', connect.host or '127.0.0.1', connect.port)
  else
    vim.list_extend(args, { '--port-file', parent.port_file })
  end
  return {
    type = 'executable',
    command = parent.docker,
    args = args,
    options = { initialize_timeout_sec = INITIALIZE_TIMEOUT },
    rift = parent,
  }
end

---@param adapter rift.dap.Adapter
---@return function nvim-dap adapter factory
local function factory(adapter)
  return function(callback, config, parent)
    if parent and parent.adapter.rift then
      callback(child(parent.adapter.rift, config))
      return
    end
    task(function()
      return build(adapter, config)
    end, function(built, err)
      if built then
        callback(built)
      else
        log.error('rift: cannot debug: ' .. (err or 'see :messages'))
      end
    end)
  end
end

--- Point what an adapter asks the client to do at the container: child
--- sessions at rift's adapter, and a terminal at the debug container. Set on
--- the session, since nvim-dap refuses an adapter that replaces its own
--- handlers.
---@param session table
local function patch(session)
  local rift = session.adapter.rift
  if not rift or session.rift_patched then
    return
  end
  session.rift_patched = true
  local handlers = session.handlers.reverse_requests

  local start = handlers.startDebugging
  handlers.startDebugging = function(self, request)
    request.arguments.configuration.type = PREFIX .. rift.adapter
    start(self, request)
  end

  local terminal = handlers.runInTerminal
  handlers.runInTerminal = function(self, request)
    local body = request.arguments
    local argv = { rift.docker, 'exec', '-it', '-w', body.cwd ~= '' and body.cwd or '/' }
    for key, value in pairs(body.env or {}) do
      if type(value) == 'string' then
        vim.list_extend(argv, { '-e', key .. '=' .. value })
      end
    end
    argv[#argv + 1] = rift.container
    body.args = vim.list_extend(argv, body.args)
    body.env, body.cwd = nil, nil
    -- The pid nvim-dap answers with is docker's, on the host. js-debug
    -- looks for it in the container and ends the session when it is not
    -- there, so leave it out; it is optional in the protocol.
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

  session.on_close['rift'] = function(closed)
    if not closed.parent then
      vim.schedule(function()
        vim.fn.delete(rift.state, 'rf')
      end)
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
