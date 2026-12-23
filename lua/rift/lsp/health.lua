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
local guard = require('rift.lsp.guard')
local languages = require('rift.languages')
local lsp = require('rift.lsp')
local node = require('rift.provision.node')
local provision = require('rift.provision')
local session = require('rift.session')

local health = vim.health

local M = {}

--- Report the artifact the server would actually run.
---
--- Through `provision.ensure` in `dry_run` mode rather than by rebuilding
--- the cache layout here: where an artifact lives is the delivery kind's
--- business, and it depends on the **version** -- a pinned server runs from
--- its own versioned directory, not from the link every project shares, and
--- a check that looked at the link would pass while the pin was missing.
--- A dry run answers from the cache and never downloads anything.
---@param cfg table
---@param app table
---@param root string
---@param adapter rift.lsp.Adapter
---@param resolved rift.Resolved? for a version the adapter derives
local function check_artifact(cfg, app, root, adapter, resolved)
  local platform, err = provision.platform(app)
  if not platform then
    health.error(err)
    return
  end

  local version = adapters.version(cfg, adapter, resolved)
  local server_bin, perr, extra = provision.ensure(cfg, app, adapter, {
    root = root,
    version = version,
    dry_run = true,
  })

  if server_bin then
    health.ok(
      string.format(
        '%s: %s present for %s (%s)',
        adapter.name,
        server_bin,
        platform.id,
        version or 'latest'
      )
    )
    -- Which build runs, for a server with more than one delivery (clangd:
    -- the zip, LLVM's arm64 build, or the image's own), and whether it is
    -- emulated.
    if type(adapter.describe) == 'function' then
      health.info(adapter.describe(cfg, app, root, extra or {}))
    end
  else
    health.error(
      string.format('%s: %s for %s', adapter.name, perr, platform.id),
      { 'run :RiftConnect -- rift downloads it on the next attach' }
    )
  end
end

--- Preflight what the adapter says the image must already contain.
---
--- Empty for self-contained servers like `ty`. The same memoised question
--- `lsp.attach` asks, so after a connect this costs no container; before
--- one it costs one short-lived container per requirement.
---@param cfg table
---@param app table
---@param root string
---@param adapter rift.lsp.Adapter
local function check_requires(cfg, app, root, adapter)
  for _, req in ipairs(adapter.requires or {}) do
    local err = lsp.requirement(cfg, app, root, req.bin, req.env)
    if err then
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

--- Report whether rift's Node runs in the image, for a server on it.
---
--- The question the attach asks before it enables the server; answered from
--- what was saved, or by one short-lived container. Only once Node is in
--- the cache: before that `check_artifact` has already said what to do.
---@param cfg table
---@param app table
---@param root string
---@param adapter rift.lsp.Adapter
local function check_runtime(cfg, app, root, adapter)
  if vim.tbl_get(adapter, 'provision', 'kind') ~= 'js_bundle' then
    return
  end
  local bin_dir = provision.bin_mount(app)
  local link = bin_dir and bin_dir .. '/' .. node.link_name(provision.libc(cfg, app, root))
  if not link or vim.fn.filereadable(link) == 0 then
    return
  end

  local refusal = node.cannot_run(cfg, app, root, bin_dir, adapter.name)
  if refusal then
    -- Not a refusal any more (RIFT-52): the attach runs rift's glibc Node
    -- through rift's own runtime instead. Said, so a slower first start and
    -- the extra mount are not a surprise.
    local first = vim.split(refusal:gsub('^rift: ', ''), '\n', { plain = true })[1]
    health.info(
      string.format(
        "%s: the image cannot run rift's musl Node, so it runs rift's glibc Node through "
          .. "rift's own runtime (%s). To use the musl build instead, add "
          .. '`RUN apk add --no-cache libstdc++` to the Dockerfile',
        adapter.name,
        first:match('has no (%S-)%.?$') or 'a library is missing'
      )
    )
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

  if lsp.owns_cmd(cfg, registered.cmd) then
    health.ok(string.format("%s: vim.lsp.config is rift's", name))
  else
    -- Not "another plugin": the usual writer is the user's own config,
    -- registering its servers after rift connected.
    health.warn(string.format('%s: configured with a cmd rift did not write', name), {
      "Neovim will start that instead of rift's container",
      "run :RiftConnect to put rift's config back",
      'registered cmd: ' .. docker.describe(registered.cmd),
    })
  end

  local overridden = guard.overridden(name)
  if overridden > 0 then
    health.info(
      string.format(
        "%s: kept rift's cmd over %d later vim.lsp.config %s",
        name,
        overridden,
        overridden == 1 and 'write' or 'writes'
      ),
      {
        'something registers this server after rift connects, often a config that '
          .. 'registers its servers on their first FileType',
        string.format('defining it in lsp/%s.lua instead avoids the ordering altogether', name),
      }
    )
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

--- Where a language's server list came from, in words. Rendered rather than
--- printed raw, because `.rift.json` and "you enabled it yourself" are
--- different answers to "why is *this* server running".
local SOURCE = {
  config = 'from .rift.json',
  enabled = 'enabled in this Neovim',
  rule = "chosen by the project's own toolchain",
  default = "rift's default",
}

--- Say which primary answers for a language, and which were passed over.
---
--- The one thing a developer with two checkers enabled needs from this
--- report: not that a server is missing, but that rift chose between them
--- on purpose, and which knob changes the choice.
---@param lang string
---@param decision rift.lsp.Decision
local function report_selection(lang, decision)
  if #decision.passed_over > 0 then
    health.warn(
      string.format(
        '%s: %s answers for this language; %s passed over',
        lang,
        decision.primary,
        table.concat(decision.passed_over, ', ')
      ),
      {
        'two type checkers on one buffer publish contradictory diagnostics',
        'to run them all anyway: ' .. adapters.explicit_list(lang, decision) .. ' in .rift.json',
      }
    )
  elseif decision.primary then
    health.ok(
      string.format(
        '%s: %s answers for this language (%s)',
        lang,
        decision.primary,
        SOURCE[decision.source] or decision.source
      )
    )
  end
end

--- Say whether a later `vim.lsp.config` write can take a server from rift.
--- Silent with nothing attached: there is nothing to guard yet, and the
--- attached-clients report below already says so.
local function report_guard()
  local status = guard.status()
  if status == 'installed' then
    health.ok("later vim.lsp.config writes to rift's servers keep rift's cmd")
  elseif status == 'unavailable' then
    health.warn('vim.lsp.config writes are not guarded on this Neovim', {
      'its internals are not what rift expects, so a config written after rift connects '
        .. 'starts the host server',
      "run :RiftConnect to put rift's config back when that happens",
    })
  end
end

--- Say what the startup hold is doing, and whether rift was set up too late
--- for it to matter.
local function report_hold()
  local held = guard.holding()
  ---@cast held string[]
  if #held > 0 then
    health.info('holding ' .. table.concat(held, ', ') .. ' until rift connects')
  end

  local late = guard.late()
  if #late > 0 then
    health.warn(
      string.format('%s already running when rift was set up', table.concat(late, ', ')),
      {
        'rift holds servers back from setup() until it connects; these started before that, '
          .. 'from the host',
        'set rift up at startup: with lazy.nvim, `lazy = false`, or '
          .. "`event = { 'BufReadPre', 'BufNewFile', 'VeryLazy' }`",
      }
    )
  end
end

--- Report servers on this project's buffers that rift did not start.
---
--- A type checker rift has an adapter for is a warning: it resolves imports
--- on the host and disagrees with rift's server about every one of them. A
--- linter, or a server rift does not know, is only listed -- rift cannot say
--- whether it needs the container's dependencies.
---@param cfg table
---@param root string
local function report_foreign(cfg, root)
  for _, f in ipairs(lsp.foreign_clients(cfg, root)) do
    local msg = string.format(
      "%s: attached to %s buffers from the host, beside rift's %s",
      f.name,
      table.concat(f.filetypes, '/'),
      table.concat(f.alongside, ', ')
    )
    local cmd = 'cmd: ' .. docker.describe(f.cmd)

    if f.adapter and adapters.is_primary(f.adapter) then
      health.warn(msg, {
        "it resolves imports on the host, where the container's dependencies are not",
        'stop enabling it in this project; see :h rift-faq',
        string.format(
          'or add it to adapters.lsp.servers.%s in .rift.json to run it in the container',
          (f.adapter.languages or {})[1] or '<language>'
        ),
        cmd,
      })
    elseif f.adapter then
      health.info(msg, {
        'it lints or formats rather than type-checks, so it needs the dependencies less',
        cmd,
      })
    else
      health.info(msg, {
        "rift has no adapter for it, so cannot say whether it needs the container's "
          .. 'dependencies',
        cmd,
      })
    end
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
  if not (c.compose_service or c.name or c.id) then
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

  local desired = {}

  for _, lang in ipairs(langs) do
    -- With the container in hand, ask the same question `:RiftConnect`
    -- asks. Without the context a language whose default is a rule rather
    -- than a list -- JavaScript, where the project's own TypeScript decides
    -- between `tsc` and `ts_ls` -- would be checked for the wrong server,
    -- which is precisely the thing this report exists to catch. It costs one
    -- short-lived container, which an explicit `:checkhealth` can afford.
    local decision = adapters.select(cfg, lang, { app = app, root = root })
    local servers = decision.servers
    -- Memoised, and `select` above has already paid for it where a language
    -- has a rule of its own; `check_artifact` needs it for a version an
    -- adapter derives from the project, as `tsc` does.
    local resolved = languages.resolve(cfg, app, root, lang)
    -- The rule's own account of its choice comes first: when it decided on
    -- nothing, "no adapter yet" would be the wrong reason. Unprefixed, like
    -- the language's warnings below: the note names the language itself.
    local note = decision.note
    if note then
      local say = note.level == 'warn' and health.warn or health.info
      say(note.message, note.advice)
    elseif #servers == 0 then
      health.info(string.format('%s: no LSP adapter yet', lang))
    end

    report_selection(lang, decision)

    for _, w in ipairs(languages.warnings(cfg, app, root, lang)) do
      health.warn(w.message, w.advice)
    end

    for _, name in ipairs(servers) do
      desired[name] = true
      local adapter, aerr = adapters.get(name)
      if not adapter then
        health.error(aerr)
      else
        check_artifact(cfg, app, root, adapter, resolved)
        check_runtime(cfg, app, root, adapter)
        check_requires(cfg, app, root, adapter)
        check_registration(cfg, adapter)
      end
    end
  end

  report_guard()
  report_hold()

  if session.busy() then
    health.info('rift is connecting in the background; run this again once it has finished')
  end

  -- Servers this Neovim enabled, against what the daemon actually has. A
  -- tooling container that is gone means the server died and nothing has
  -- reconnected yet -- but only if it ever ran. Neovim starts a client on
  -- the first buffer of the server's filetype, so a server enabled for
  -- files nobody has opened (`tsc` for the `package.json` in a Python
  -- project) has no client and no container, and that is not a failure.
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
      local entry = lsp.attached[name] or {}
      local tooling = entry.container
      local client = lsp.client(name)

      -- Checked here rather than in the per-server loop above, because that
      -- loop walks the *desired* set: a server that has dropped out of it is
      -- invisible to every check in it, which is exactly how a stale client
      -- used to be reported as healthy.
      if not desired[name] then
        health.warn(
          string.format('%s: attached, but not a server this project asks for any more', name),
          {
            'adapters.lsp.servers in .rift.json changed, or a different server was enabled since',
            'run :RiftConnect -- it stops servers that left the desired set',
          }
        )
      end

      if tooling and running[tooling] then
        health.ok(string.format('%s: tooling container %s is running', name, tooling))
      elseif not client and not entry.exit then
        health.info(
          string.format(
            '%s: enabled; starts when a %s buffer is opened',
            name,
            table.concat(entry.filetypes or {}, '/')
          )
        )
      elseif not client and entry.exit.stopped then
        -- `:lsp stop` or the like. Not a failure, whatever the exit code:
        -- `tsc` exits 1 even after a clean shutdown.
        health.info(
          string.format(
            '%s: stopped on request; starts again on the next %s buffer, or run :RiftConnect',
            name,
            table.concat(entry.filetypes or {}, '/')
          )
        )
      elseif client and not client.initialized then
        -- `docker run` is creating the container; `docker ps` may not list
        -- it for a moment.
        health.info(string.format('%s: starting', name))
      else
        local advice =
          { 'the server process died; see :LspLog', 'run :RiftConnect to start it again' }
        if entry.exit then
          table.insert(
            advice,
            1,
            string.format(
              'it quit with exit code %d%s',
              entry.exit.code,
              (entry.exit.signal or 0) ~= 0 and (', signal ' .. entry.exit.signal) or ''
            )
          )
        end
        health.error(
          string.format('%s: tooling container %s is gone', name, tostring(tooling)),
          advice
        )
      end
    end

    report_foreign(cfg, root)
  end

  health.info('server stderr goes to :LspLog')
end

return M
