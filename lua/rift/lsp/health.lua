--- `:checkhealth rift.lsp` -- one report per server rift would attach for
--- this project: is its artifact in the cache, does the image satisfy what
--- it needs, is Neovim's registered config still rift's, and is the tooling
--- container of an attached client still alive.
---
--- Separate from `:checkhealth rift` on purpose. Phases 2 and 3 add
--- `rift.dap` and `rift.neotest` beside it, and nothing aggregates them.
local adapters = require('rift.adapters.lsp')
local config = require('rift.config')
local container = require('rift.container')
local docker = require('rift.docker')
local languages = require('rift.languages')
local lsp = require('rift.lsp')
local provision = require('rift.provision')
local run = require('rift.run')
local session = require('rift.session')

local health = vim.health

local M = {}

--- Whether `cmd` is a rift `docker run` argv.
---
--- `vim.lsp.config` merges every source, so the last writer of `cmd` wins:
--- if another plugin (or an `lsp/<server>.lua` on the runtimepath) set one,
--- Neovim spawns that instead and rift's container is never created. The
--- argv rift produces always starts with the configured engine and `run`,
--- `docker.args` included, so comparing that prefix is enough.
---@param cfg table
---@param cmd any as registered
---@return boolean
function M.owns_cmd(cfg, cmd)
  if type(cmd) ~= 'table' then
    return false
  end

  local prefix = docker.argv(cfg, 'run')
  for i = 1, #prefix do
    if cmd[i] ~= prefix[i] then
      return false
    end
  end
  return true
end

--- Report the server artifact in the host cache for the image's platform.
---@param app table
---@param adapter rift.lsp.Adapter
local function check_artifact(app, adapter)
  local platform, err = provision.platform(app)
  if not platform then
    health.error(err)
    return
  end

  local bin = (adapter.provision or {}).bin
  if not bin then
    health.error(string.format('adapter `%s` declares no provision', adapter.name))
    return
  end

  local bin_dir = run.bin_mount(app)

  -- Where the artifact lives is the delivery kind's business, not this
  -- module's: `js_bundle` has two halves and `npm_binary` puts its binary
  -- inside a directory. A kind that says nothing gets the common layout.
  local artifacts
  local ok, kind = pcall(require, 'rift.provision.' .. tostring(adapter.provision.kind))
  if ok and type(kind) == 'table' and type(kind.host_artifacts) == 'function' then
    artifacts = kind.host_artifacts(bin_dir, adapter.provision)
  else
    artifacts = { { path = bin_dir .. '/' .. bin, what = bin } }
  end

  for _, artifact in ipairs(artifacts) do
    if vim.fn.filereadable(artifact.path) == 1 then
      health.ok(string.format('%s: %s present for %s', adapter.name, artifact.path, platform.id))
    else
      health.error(
        string.format(
          '%s: no %s artifact for %s (%s)',
          adapter.name,
          artifact.what,
          platform.id,
          artifact.path
        ),
        { 'run :RiftConnect -- rift downloads it on the next attach' }
      )
    end
  end
end

--- Preflight what the adapter says the image must already contain.
---
--- Empty for self-contained servers like `ty`. Docker answers 127 for a
--- missing entrypoint and 126 for one that is not executable before anything
--- in the image runs, so this costs one short-lived container per
--- requirement and never needs a shell.
---@param cfg table
---@param app table
---@param root string
---@param adapter rift.lsp.Adapter
local function check_requires(cfg, app, root, adapter)
  for _, req in ipairs(adapter.requires or {}) do
    local _, err = languages.probe(cfg, app, root, req.bin, { '--version' })
    if err == 'missing' or err == 'not-executable' then
      health.error(
        string.format(
          '%s: `%s` is %s in image %s',
          adapter.name,
          req.bin,
          err == 'missing' and 'not present' or 'not executable',
          app.image_ref or app.image
        ),
        { req.why, 'bind to a build/dev service that has it: :RiftInit <service>' }
      )
    else
      -- A non-zero exit from the binary itself still proves it is there:
      -- only docker's own 126/127 mean it could not be run at all.
      health.ok(string.format('%s: `%s` present in the image', adapter.name, req.bin))
    end
  end
end

--- Report whether Neovim's registered config for `name` is the one rift
--- wrote, and -- for servers that watch the client pid -- whether
--- `processId` is nulled.
---@param cfg table
---@param adapter rift.lsp.Adapter
local function check_registration(cfg, adapter)
  local name = adapter.name
  local ok, registered = pcall(function()
    return vim.lsp.config[name]
  end)
  registered = ok and registered or nil

  if type(registered) ~= 'table' or registered.cmd == nil then
    health.info(string.format('%s: not registered yet; run :RiftConnect', name))
    return
  end

  if M.owns_cmd(cfg, registered.cmd) then
    health.ok(string.format("%s: vim.lsp.config is rift's", name))
  else
    health.warn(string.format('another plugin has configured `%s`', name), {
      "rift's config will not be used until you remove that, or run :RiftInit after it loads",
      'registered cmd: ' .. table.concat(vim.tbl_map(tostring, registered.cmd), ' '),
    })
  end

  -- Servers that watch the client pid exit when it is not in their
  -- namespace, and the host pid never is. Which servers those are is
  -- declared by the adapter, not inferred from its delivery kind: `tsc` is a
  -- Go binary with a watchdog of its own, so keying this off `js_bundle`
  -- reported nothing for the one server whose clients were dying. Ask the
  -- registered hook what it does with a pid rather than checking that it
  -- merely exists.
  if not adapter.watches_client_pid then
    return
  end

  local params = { processId = vim.fn.getpid() }
  pcall(function()
    return registered.before_init(params, registered)
  end)
  if params.processId == vim.NIL then
    health.ok(string.format('%s: before_init nulls processId', name))
  else
    health.error(
      string.format('%s: before_init leaves processId set', name),
      { 'this server exits when it cannot see the client pid, which lives on the host' }
    )
  end
end

function M.check()
  health.start('rift.lsp')

  local root = config.root()
  local cfg = config.load(root)
  if not cfg then
    health.error('.rift.json could not be read', { 'see :checkhealth rift' })
    return
  end

  local c = cfg.container or {}
  if not (c.compose_service or c.name) then
    health.info('not bound; run :RiftInit')
    return
  end

  local app, err = container.resolve(cfg, root)
  if not app then
    health.error(err.message, { 'see :checkhealth rift' })
    return
  end

  local langs = session.languages(cfg, root)
  if #langs == 0 then
    health.warn(string.format('no language detected in %s', root), {
      'rift infers languages from marker files (pyproject.toml, go.mod, package.json, …)',
      'set `languages.enabled` in .rift.json to say so explicitly',
    })
  end

  for _, lang in ipairs(langs) do
    -- With the container in hand, ask the same question `:RiftConnect`
    -- asks. Without the context a language whose default is a rule rather
    -- than a list -- JavaScript, where the project's own TypeScript decides
    -- between `tsc` and `vtsls` -- would be checked for the wrong server,
    -- which is precisely the thing this report exists to catch. It costs one
    -- short-lived container, which an explicit `:checkhealth` can afford.
    local servers = adapters.for_language(cfg, lang, { app = app, root = root })
    if #servers == 0 then
      health.info(string.format('%s: no LSP adapter yet', lang))
    end

    for _, name in ipairs(servers) do
      local adapter, aerr = adapters.get(name)
      if not adapter then
        health.error(aerr)
      else
        check_artifact(app, adapter)
        check_requires(cfg, app, root, adapter)
        check_registration(cfg, adapter)
      end
    end
  end

  -- Clients this Neovim attached, against what the daemon actually has: a
  -- tooling container that is gone means the server died and nothing has
  -- reconnected yet.
  local attached = lsp.attached_servers()
  table.sort(attached)

  if #attached == 0 then
    health.info('no rift-managed client is attached in this Neovim')
  else
    local running = {}
    for _, entry in ipairs(session.containers(cfg, root)) do
      running[entry.name] = true
    end

    for _, name in ipairs(attached) do
      local tooling = (lsp.attached[name] or {}).container
      if tooling and running[tooling] then
        health.ok(string.format('%s: tooling container %s is running', name, tooling))
      else
        health.error(
          string.format('%s: tooling container %s is gone', name, tostring(tooling)),
          { 'the server process died; see :LspLog', 'run :RiftConnect to start it again' }
        )
      end
    end
  end

  health.info('server stderr goes to :LspLog')
end

return M
