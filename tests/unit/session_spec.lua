local config = require('rift.config')
local container = require('rift.container')
local docker = require('rift.docker')
local guard = require('rift.lsp.guard')
local locations = require('rift.lsp.locations')
local lsp = require('rift.lsp')
local remote = require('rift.remote')
local run = require('rift.run')
local usage = require('rift.usage')
local session = require('rift.session')
local H = require('tests.helpers')

local IMAGE = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
local IMAGE2 = 'sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
local SNAP = 'sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc'
local SNAP2 = 'sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd'

--- A pid that is certainly not running: above every platform's pid_max.
local DEAD_PID = 4000000

local scratch = H.scratch

local function app_table(over)
  return vim.tbl_extend('force', {
    id = 'aaa111aaa111',
    name = 'myapp-app-1',
    image = IMAGE,
    image_ref = 'myapp:latest',
    running = true,
    user = '',
    env = { 'PATH=/usr/local/bin:/usr/bin:/bin' },
    workdir = '/app',
    mounts = {},
    platform = 'linux/arm64',
  }, over or {})
end

describe('rift.session', function()
  local root, cache
  local originals = {}
  local docker_calls, attached, detached, notifications
  --- Which servers this Neovim is pretending to have enabled, for the
  --- detection `:RiftInit` does.
  local enabled
  --- Servers whose client has gone away while rift still believes it owns
  --- them: the user stopped it by hand, or it crashed.
  local stopped
  local resolved_app, resolve_err
  --- What `lsp.foreign_clients` returns, and every filter it was asked with.
  local foreign, foreign_filters
  --- Every `docker events` process rift asked for. `on_action` and `on_exit`
  --- are the callbacks it handed over, for a test to call.
  local watchers

  --- Canned `docker ps` output for the reaper and for `disconnect`, keyed by
  --- the subcommand under test. Anything not listed exits 0 with no output.
  local ps_output
  --- Canned answers `{ stdout, code?, stderr? }` for one subcommand
  --- (`'commit'`) or two (`'image ls'`).
  local docker_answers

  local function stub_docker()
    docker.run = function(_, args)
      docker_calls[#docker_calls + 1] = args
      local key = args[1]
      if key == 'ps' then
        return (ps_output or ''), 0, ''
      end
      local answer = docker_answers[key] or docker_answers[key .. ' ' .. tostring(args[2])]
      if answer then
        return answer[1] or '', answer[2] or 0, answer[3] or ''
      end
      return '', 0, ''
    end
  end

  local function write_config(tbl)
    assert.is_true(config.save(root, tbl))
  end

  local function bound_config(over)
    return vim.tbl_deep_extend('force', {
      version = 1,
      docker = { bin = 'docker', args = {} },
      run = { extra_args = {} },
      container = { name = 'myapp-app-1', id = 'aaa111aaa111', image = IMAGE },
    }, over or {})
  end

  --- Servers whose registered config no longer carries rift's `cmd`, mapped
  --- to the `cmd` that replaced it. `lsp.attach` puts rift's back.
  local hijacked

  before_each(function()
    hijacked = {}
    root = scratch()
    cache = scratch()
    docker_calls, attached, detached, notifications = {}, {}, {}, {}
    stopped = {}
    enabled = {}
    ps_output = ''
    docker_answers = {}
    resolved_app, resolve_err = app_table(), nil
    foreign, foreign_filters = {}, {}
    watchers = {}

    originals = {
      events = docker.events,
      watch_restart_delay = session.watch_restart_delay,
      foreign_clients = lsp.foreign_clients,
      docker_run = docker.run,
      docker_remote = docker.remote,
      resolve = container.resolve,
      inspect = container.inspect,
      discover = container.discover,
      attach = lsp.attach,
      detach = lsp.detach,
      attached = lsp.attached,
      attached_servers = lsp.attached_servers,
      is_running = lsp.is_running,
      owns_config = lsp.owns_config,
      remote_setup = remote.setup,
      remote_teardown = remote.teardown,
      locations_setup = locations.setup,
      locations_teardown = locations.teardown,
      cache_dir = run.cache_dir,
      notify = vim.notify,
      config_root = config.root,
      reconnect_delay = session.reconnect_delay,
      shutdown_timeout = session.shutdown_timeout,
      connect = session.connect,
      select = vim.ui.select,
      is_enabled = vim.lsp.is_enabled,
    }

    lsp.attached = {}

    vim.lsp.is_enabled = function(name)
      return enabled[name] == true
    end

    stub_docker()
    docker.events = function(cfg, id, on_action, on_exit)
      local w = { cfg = cfg, id = id, on_action = on_action, on_exit = on_exit, killed = false }
      w.handle = {
        kill = function()
          w.killed = true
        end,
      }
      watchers[#watchers + 1] = w
      return w.handle
    end
    -- A local engine unless a test says otherwise.
    docker.remote = function()
      return nil
    end

    -- `:RiftInit` and completion resolve the root themselves; point them at
    -- the scratch project rather than at rift's own checkout.
    config.root = function()
      return root
    end

    -- A fresh table each time, as the real one returns: `connect` sets the
    -- image of the one it is given.
    container.resolve = function()
      return resolved_app and vim.deepcopy(resolved_app), resolve_err
    end

    lsp.attach = function(cfg, app, _, server)
      attached[#attached + 1] = server
      hijacked[server] = nil
      -- What the real attach records, so connect can tell whether the
      -- server was started from the `.rift.json` it reads now.
      lsp.attached[server] = { fingerprint = lsp.fingerprint(cfg, app, server) }
      return true
    end
    lsp.detach = function(server)
      detached[#detached + 1] = server
      lsp.attached[server] = nil
    end
    lsp.attached_servers = function()
      -- Every server attached more often than detached, in attach order: a
      -- restart detaches and attaches the same name.
      local count = {}
      for _, name in ipairs(detached) do
        count[name] = (count[name] or 0) - 1
      end
      for _, name in ipairs(attached) do
        count[name] = (count[name] or 0) + 1
      end
      local live = {}
      for _, name in ipairs(attached) do
        if count[name] > 0 and not vim.tbl_contains(live, name) then
          live[#live + 1] = name
        end
      end
      return live
    end
    lsp.is_running = function(server)
      return vim.tbl_contains(lsp.attached_servers(), server) and not stopped[server]
    end
    lsp.owns_config = function(server)
      if hijacked[server] then
        return false, hijacked[server]
      end
      return true, nil
    end
    lsp.foreign_clients = function(_, _, filter)
      foreign_filters[#foreign_filters + 1] = filter
      return foreign
    end

    remote.setup = function() end
    remote.teardown = function() end
    locations.setup = function() end
    locations.teardown = function() end

    run.cache_dir = function()
      return cache
    end

    vim.notify = function(msg, level)
      notifications[#notifications + 1] = { msg = msg, level = level }
    end

    session.shutdown_timeout = function()
      return 100
    end
  end)

  after_each(function()
    -- Drop the module-level binding so the next test starts unbound.
    session.disconnect(root)

    docker.run = originals.docker_run
    docker.events = originals.events
    session.watch_restart_delay = originals.watch_restart_delay
    docker.remote = originals.docker_remote
    container.resolve = originals.resolve
    container.inspect = originals.inspect
    container.discover = originals.discover
    lsp.attach = originals.attach
    lsp.detach = originals.detach
    lsp.attached = originals.attached
    lsp.attached_servers = originals.attached_servers
    lsp.is_running = originals.is_running
    lsp.owns_config = originals.owns_config
    lsp.foreign_clients = originals.foreign_clients
    remote.setup = originals.remote_setup
    remote.teardown = originals.remote_teardown
    locations.setup = originals.locations_setup
    locations.teardown = originals.locations_teardown
    run.cache_dir = originals.cache_dir
    vim.notify = originals.notify
    config.root = originals.config_root
    session.reconnect_delay = originals.reconnect_delay
    session.shutdown_timeout = originals.shutdown_timeout
    session.connect = originals.connect
    vim.ui.select = originals.select
    vim.lsp.is_enabled = originals.is_enabled

    vim.fn.delete(root, 'rf')
    vim.fn.delete(cache, 'rf')
  end)

  --- Every notification whose message contains `needle`.
  ---@param needle string
  ---@return table[]
  local function notified(needle)
    return vim.tbl_filter(function(n)
      return n.msg:find(needle, 1, true) ~= nil
    end, notifications)
  end

  ---@param path string
  ---@return string
  local function slurp(path)
    local f = assert(io.open(path, 'rb'))
    local content = f:read('*a')
    f:close()
    return content
  end

  --- Every docker call whose argv starts with `sub`.
  ---@param sub string
  ---@return table[]
  local function docker_calls_for(sub)
    return vim.tbl_filter(function(args)
      return args[1] == sub
    end, docker_calls)
  end

  describe('connect()', function()
    it('refuses without a binding and never reaches docker', function()
      write_config({ version = 1 })
      local resolves = 0
      container.resolve = function()
        resolves = resolves + 1
        return resolved_app, nil
      end

      assert.is_false(session.connect(root))
      assert.equals(0, resolves)
      assert.same({}, docker_calls)
      assert.equals(1, #notified('not initialised; run :RiftInit'))
    end)

    it('refuses a remote engine before inspecting anything', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      docker.remote = function()
        return 'rift: the docker engine at ssh://box is remote; nothing here can be mounted'
      end
      local resolves = 0
      container.resolve = function()
        resolves = resolves + 1
        return resolved_app, nil
      end

      assert.is_false(session.connect(root))

      assert.equals(1, #notified('the docker engine at ssh://box is remote'))
      assert.equals(0, resolves)
      assert.same({}, docker_calls)
      assert.same({}, attached)
    end)

    it('attaches the inferred language servers on the first connect', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

      assert.is_true(session.connect(root))
      assert.same({ 'ty' }, attached)
    end)

    it('attaches the servers side by side, not one after another', function()
      local async = require('rift.async')
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      vim.fn.writefile({ '[package]' }, root .. '/Cargo.toml')

      -- An attach that waits on docker, as a probe or a download does.
      local order = {}
      local stubbed = lsp.attach
      lsp.attach = function(cfg, app, r, server)
        order[#order + 1] = server .. ' starts'
        async.sleep(50)
        order[#order + 1] = server .. ' ends'
        return stubbed(cfg, app, r, server)
      end

      local ok
      async.run(function()
        ok = session.connect(root)
      end)
      assert(
        vim.wait(3000, function()
          return ok ~= nil
        end, 10),
        'connect never finished'
      )

      assert.is_true(ok)
      assert.same({ 'ty starts', 'rust_analyzer starts', 'ty ends', 'rust_analyzer ends' }, order)
      assert.same({ 'ty', 'rust_analyzer' }, attached)
    end)

    describe('with a language whose choice asks the image', function()
      -- JavaScript's TypeScript probe decides between `tsc` and `ts_ls`. A
      -- Python server in the same project must not wait for it.
      local async = require('rift.async')
      local adapters = require('rift.adapters.lsp')
      local original_select, order

      before_each(function()
        order = {}
        original_select = adapters.select
        adapters.select = function(cfg, lang, ctx)
          if lang == 'javascript' then
            async.sleep(100)
            order[#order + 1] = 'javascript chosen'
          end
          return original_select(cfg, lang, ctx)
        end
        local attach, detach = lsp.attach, lsp.detach
        lsp.attach = function(cfg, app, r, server)
          order[#order + 1] = 'attach ' .. server
          return attach(cfg, app, r, server)
        end
        lsp.detach = function(server)
          order[#order + 1] = 'detach ' .. server
          return detach(server)
        end
        vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
        vim.fn.writefile({ '{}' }, root .. '/package.json')
      end)

      after_each(function()
        adapters.select = original_select
      end)

      local function connect()
        local ok
        async.run(function()
          ok = session.connect(root)
        end)
        assert(
          vim.wait(3000, function()
            return ok ~= nil
          end, 10),
          'connect never finished'
        )
        return ok
      end

      it("attaches the other languages' servers without waiting for it", function()
        write_config(bound_config({
          adapters = { lsp = { servers = { javascript = { 'tsc' } } } },
        }))

        assert.is_true(connect())

        assert.same({ 'attach ty', 'javascript chosen', 'attach tsc' }, order)
      end)

      it('still detaches a replaced server before its replacement attaches', function()
        write_config(bound_config({
          adapters = { lsp = { servers = { python = { 'ty' }, javascript = { 'tsc' } } } },
        }))
        assert.is_true(connect())
        order = {}

        write_config(bound_config({
          adapters = { lsp = { servers = { python = { 'pyright' }, javascript = { 'tsc' } } } },
        }))
        assert.is_true(connect())

        assert.same({ 'detach ty', 'attach pyright', 'javascript chosen' }, order)
      end)

      it('stops the servers of a language no longer enabled before any choice', function()
        write_config(bound_config({
          languages = { enabled = { 'python', 'javascript' } },
          adapters = { lsp = { servers = { javascript = { 'tsc' } } } },
        }))
        assert.is_true(connect())
        order = {}

        write_config(bound_config({
          languages = { enabled = { 'javascript' } },
          adapters = { lsp = { servers = { javascript = { 'tsc' } } } },
        }))
        assert.is_true(connect())

        assert.equals('detach ty', order[1])
        assert.same({ 'ty' }, detached)
      end)
    end)

    it('attaches with a binding that carries only an id', function()
      write_config({
        version = 1,
        docker = { bin = 'docker', args = {} },
        container = { id = 'aaa111aaa111' },
      })
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      -- The real resolve, with only the inspect underneath it faked.
      container.resolve = originals.resolve
      local inspected = {}
      container.inspect = function(_, ref)
        inspected[#inspected + 1] = ref
        return app_table(), nil
      end

      assert.is_true(session.connect(root))
      assert.same({ 'aaa111aaa111' }, inspected)
      assert.same({ 'ty' }, attached)
    end)

    it("hands the shim the tooling containers' mounts, to ask for when it needs them", function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      local setups = {}
      remote.setup = function(...)
        setups[#setups + 1] = { ... }
      end

      assert.is_true(session.connect(root))
      assert.is_true(session.connect(root))

      -- A function, not a list: servers attach after the shim is set up,
      -- and again later on a retry.
      assert.equals(2, #setups)
      for _, args in ipairs(setups) do
        assert.equals(lsp.tooling_mounts, args[4])
      end
    end)

    it('has the location watcher report to the shim, for rift clients only', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      local setups = {}
      locations.setup = function(...)
        setups[#setups + 1] = { ... }
      end

      assert.is_true(session.connect(root))

      assert.equals(1, #setups)
      local owns, on_file = setups[1][1], setups[1][2]
      local mine = { config = { cmd = { 'docker', 'run', '--rm', '-i', 'img', 'ty' } } }
      local theirs = { config = { cmd = { 'ty', 'server' } } }
      assert.is_true(owns(mine))
      assert.is_false(owns(theirs))

      -- With the reporting server's container, where a file the app lacks
      -- may still be.
      local expected = {}
      local original_expect = remote.expect
      remote.expect = function(...)
        expected[#expected + 1] = { ... }
      end
      on_file(
        '/go/pkg/mod/x.go',
        { config = { cmd = { 'docker', 'run', '--name', 'rift-p-gopls-1-ab' } } }
      )
      remote.expect = original_expect
      assert.same({ { '/go/pkg/mod/x.go', 'rift-p-gopls-1-ab' } }, expected)
    end)

    it('is a no-op the second time', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

      assert.is_true(session.connect(root))
      assert.is_true(session.connect(root))

      assert.same({ 'ty' }, attached)
      assert.same({}, detached)
    end)

    it('puts back a server whose client went away', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))

      -- The user stopped it by hand. The binding stands and the container has
      -- not moved, so the server goes back up and nothing else is touched.
      stopped.ty = true
      assert.is_true(session.connect(root))

      assert.same({ 'ty', 'ty' }, attached)
      assert.same({}, detached)
      assert.equals(0, #notified('was restarted'))
    end)

    it('puts back a server whose config was written over after connect', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))

      -- rift's client is still up, but the user's config assigned `ty` again
      -- on a later `FileType`: the next Python buffer would start the host
      -- server. A running client alone must not make connect skip it.
      hijacked.ty = { 'ty', 'server' }
      assert.is_true(session.connect(root))

      assert.same({ 'ty', 'ty' }, attached)
      assert.same({}, detached)
      assert.equals(
        1,
        #notified(
          '`ty` was configured again after rift connected, so Neovim would start `ty server`'
        )
      )
    end)

    it('attaches nothing when no marker file names a language', function()
      write_config(bound_config())

      assert.is_true(session.connect(root))
      assert.same({}, attached)
      -- Silence here looks like rift is broken; the fix is one key away.
      assert.equals(1, #notified('rift: no language detected in ' .. root))
      assert.equals(1, #notified('`languages.enabled`'))

      -- Once per session: `connect` runs on every reconnect.
      assert.is_true(session.connect(root))
      assert.equals(1, #notified('no language detected'))
    end)

    it('stops a server that dropped out of the desired set', function()
      -- `:RiftConnect`'s contract is "make the running set match the file",
      -- not "attach what is missing". Without this, editing the list leaves
      -- the old server answering on the buffer with its container still up,
      -- and :checkhealth reports it as healthy because the per-server checks
      -- only ever walk the desired set.
      write_config(bound_config({ adapters = { lsp = { servers = { python = { 'ty' } } } } }))
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

      assert.is_true(session.connect(root))
      assert.same({ 'ty' }, attached)

      write_config(bound_config({ adapters = { lsp = { servers = { python = { 'pyright' } } } } }))
      assert.is_true(session.connect(root))

      assert.same({ 'ty' }, detached)
      assert.same({ 'ty', 'pyright' }, attached)
    end)

    it('detaches before it attaches, so a buffer never carries two clients', function()
      -- Both directions in one pass. The other order leaves the replaced
      -- server and its replacement on the same filetype for the window in
      -- between.
      local order = {}
      lsp.attach = function(_, _, _, server)
        attached[#attached + 1] = server
        order[#order + 1] = 'attach ' .. server
        return true
      end
      lsp.detach = function(server)
        detached[#detached + 1] = server
        order[#order + 1] = 'detach ' .. server
      end

      write_config(bound_config({ adapters = { lsp = { servers = { python = { 'ty' } } } } }))
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))

      write_config(bound_config({ adapters = { lsp = { servers = { python = { 'pyright' } } } } }))
      assert.is_true(session.connect(root))

      assert.same({ 'attach ty', 'detach ty', 'attach pyright' }, order)
    end)

    it('says which server it stopped, rather than letting a container just vanish', function()
      write_config(bound_config({ adapters = { lsp = { servers = { python = { 'ty' } } } } }))
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))

      write_config(bound_config({ adapters = { lsp = { servers = { python = { 'pyright' } } } } }))
      assert.is_true(session.connect(root))

      assert.equals(1, #notified('ty is no longer configured for this project'))
    end)

    it('keeps a server that is still wanted under a different language', function()
      -- `clangd` answers for both c and cpp. Dropping one language must not
      -- take down a server the other still asks for.
      write_config(bound_config({ languages = { enabled = { 'c', 'cpp' } } }))
      assert.is_true(session.connect(root))
      assert.same({ 'clangd' }, attached)

      write_config(bound_config({ languages = { enabled = { 'cpp' } } }))
      assert.is_true(session.connect(root))

      assert.same({}, detached)
      assert.same({ 'clangd' }, attached)
    end)

    it('attaches one checker when this Neovim has two enabled, and says which', function()
      enabled.ty = true
      enabled.pyright = true
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

      assert.is_true(session.connect(root))

      assert.same({ 'ty' }, attached)
      assert.equals(1, #notified('attaching ty for python, not pyright'))
    end)

    it('explains the choice once, not on every connect', function()
      enabled.ty = true
      enabled.pyright = true
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

      assert.is_true(session.connect(root))
      assert.is_true(session.connect(root))
      assert.is_true(session.connect(root))

      assert.equals(1, #notified('attaching ty for python, not pyright'))
    end)

    describe('what a language warns about', function()
      local languages = require('rift.languages')
      local original_warnings, asked

      before_each(function()
        original_warnings, asked = languages.warnings, {}
        languages.warnings = function(_, _, _, lang)
          asked[#asked + 1] = lang
          return {
            {
              message = lang .. ' packages will not resolve: nothing mounts them',
              advice = { 'bind-mount the project', 'or install them on the host' },
            },
          }
        end
      end)

      after_each(function()
        languages.warnings = original_warnings
      end)

      it('is said at connect, with the way out', function()
        write_config(bound_config())
        vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

        assert.is_true(session.connect(root))

        assert.same({ 'python' }, asked)
        local said = notified('rift: python packages will not resolve: nothing mounts them')
        assert.equals(1, #said)
        assert.equals(vim.log.levels.WARN, said[1].level)
        assert.is_truthy(
          said[1].msg:find('bind-mount the project, or install them on the host', 1, true)
        )
      end)

      it('is asked after the servers attach, so no server waits on it', function()
        -- A language's warnings rest on its resolution, which may ask the
        -- image (Rust's toolchain).
        local attached_then
        languages.warnings = function()
          attached_then = vim.deepcopy(attached)
          return {}
        end
        write_config(bound_config())
        vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

        assert.is_true(session.connect(root))

        assert.same({ 'ty' }, attached_then)
      end)

      it('is said once, not on every connect', function()
        write_config(bound_config())
        vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

        assert.is_true(session.connect(root))
        assert.is_true(session.connect(root))
        assert.is_true(session.connect(root))

        assert.equals(1, #notified('packages will not resolve'))
      end)

      it('is said when it first applies, not only on the first connect', function()
        -- A container recreated mid-session can take on the problem; a
        -- connect that found nothing to say must not use up the one telling.
        local applies = false
        languages.warnings = function(_, _, _, lang)
          if not applies then
            return {}
          end
          return {
            { message = lang .. ' packages will not resolve', advice = { 'bind-mount it' } },
          }
        end
        write_config(bound_config())
        vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

        assert.is_true(session.connect(root))
        applies = true
        assert.is_true(session.connect(root))
        assert.is_true(session.connect(root))

        assert.equals(1, #notified('packages will not resolve'))
      end)

      it('is said again after a disconnect', function()
        write_config(bound_config())
        vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

        assert.is_true(session.connect(root))
        session.disconnect(root)
        assert.is_true(session.connect(root))

        assert.equals(2, #notified('packages will not resolve'))
      end)
    end)

    describe("what a language's own rule says about its choice", function()
      local languages = require('rift.languages')
      local original_default

      before_each(function()
        original_default = languages.default_servers
        languages.default_servers = function(_, _, _, lang)
          return {}, {
            level = 'warn',
            message = 'no checker for ' .. lang .. ': nothing to run it with',
            advice = { 'install it', 'or mount it' },
          }
        end
      end)

      after_each(function()
        languages.default_servers = original_default
      end)

      it('is said at connect, with the way out, once per session', function()
        write_config(bound_config())
        vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

        assert.is_true(session.connect(root))
        assert.is_true(session.connect(root))

        local said = notified('rift: no checker for python: nothing to run it with')
        assert.equals(1, #said)
        assert.equals(vim.log.levels.WARN, said[1].level)
        assert.is_truthy(said[1].msg:find('install it, or mount it', 1, true), said[1].msg)
      end)

      it('is said again after a disconnect', function()
        write_config(bound_config())
        vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

        assert.is_true(session.connect(root))
        session.disconnect(root)
        assert.is_true(session.connect(root))

        assert.equals(2, #notified('no checker for python'))
      end)
    end)

    it('restarts the servers when the container id changed', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))

      resolved_app = app_table({ id = 'bbb222bbb222' })
      assert.is_true(session.connect(root))

      assert.same({ 'ty' }, detached)
      assert.same({ 'ty', 'ty' }, attached)
      assert.equals(1, #notified('was restarted'))
      -- and the new id is persisted for the next Neovim
      assert.equals('bbb222bbb222', config.load(root).container.id)
    end)

    it('restarts the servers when :RiftInit binds another container', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))

      -- `adopt` writes B's id before it connects, so the file already
      -- agrees with what resolves; only the running servers still say A.
      local other = app_table({ id = 'bbb222bbb222', name = 'other-app-1', image = IMAGE2 })
      container.inspect = function()
        return other, nil
      end
      resolved_app = other
      session.init('other', root)

      assert.same({ 'ty' }, detached)
      assert.same({ 'ty', 'ty' }, attached)
      assert.equals(1, #notified('restarting servers'))
    end)

    it('restarts the servers when another Neovim recorded the new container first', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))

      write_config(bound_config({ container = { id = 'bbb222bbb222' } }))
      resolved_app = app_table({ id = 'bbb222bbb222' })
      assert.is_true(session.connect(root))

      assert.same({ 'ty' }, detached)
      assert.same({ 'ty', 'ty' }, attached)
      assert.equals(1, #notified('restarting servers'))
    end)

    it('restarts a server whose settings in .rift.json changed, and says so', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))

      write_config(bound_config({ run = { extra_args = { '--cpus', '2' } } }))
      assert.is_true(session.connect(root))

      assert.same({ 'ty' }, detached)
      assert.same({ 'ty', 'ty' }, attached)
      assert.equals(1, #notified('restarting ty: its configuration in .rift.json changed'))
      -- The binding stands: nothing about the container moved.
      assert.equals(0, #notified('restarting servers'))

      assert.is_true(session.connect(root))
      assert.same({ 'ty', 'ty' }, attached)
    end)

    it("leaves a server alone when only another server's override changed", function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))

      write_config(bound_config({
        adapters = { lsp = { overrides = { ruff = { settings = { lineLength = 100 } } } } },
      }))
      assert.is_true(session.connect(root))

      assert.same({ 'ty' }, attached)
      assert.same({}, detached)
      assert.equals(0, #notified('restarting'))
    end)

    it("never rewrites a server's env file", function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))
      -- What `lsp.attach` writes through `run.argv`; the stubbed attach
      -- writes nothing.
      local env = run.envfile(nil, resolved_app, { X = '1' }, { project = root, server = 'ty' })
      local before = slurp(env)

      assert.is_true(session.connect(root))
      assert.is_true(session.connect(root))

      assert.equals(before, slurp(env))
      assert.same({ 'ty' }, vim.fn.readdir(vim.fs.dirname(env)))
    end)

    it('removes the env files of the container it was bound to before', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))
      local old = run.envfile(nil, resolved_app, nil, { project = root, server = 'ty' })
      local other = run.envfile(nil, resolved_app, nil, { project = root .. '-b', server = 'ty' })

      resolved_app = app_table({ id = 'bbb222bbb222' })
      local new = run.envfile(nil, resolved_app, nil, { project = root, server = 'ty' })
      assert.is_true(session.connect(root))

      assert.equals(0, vim.fn.isdirectory(vim.fs.dirname(old)))
      assert.equals(1, vim.fn.filereadable(new))
      -- Another project's, bound to the same container.
      assert.equals(1, vim.fn.filereadable(other))
    end)

    it('removes them when .rift.json already names the new container', function()
      -- `:RiftInit <other>`, or another Neovim, wrote the new id first, so
      -- nothing here looks restarted. The old container's files still go.
      write_config(bound_config({ container = { id = 'bbb222bbb222' } }))
      resolved_app = app_table({ id = 'bbb222bbb222' })
      local old = run.envfile(nil, app_table(), nil, { project = root, server = 'ty' })

      assert.is_true(session.connect(root))

      assert.equals(0, vim.fn.isdirectory(vim.fs.dirname(old)))
    end)

    it('restarts the servers and drops the file cache when the image changed', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))

      local old_files = remote.cache_dir({ image = IMAGE })
      vim.fn.mkdir(old_files .. '/usr/lib', 'p')
      vim.fn.writefile({ 'stale' }, old_files .. '/usr/lib/x.py')

      resolved_app = app_table({ id = 'ccc333ccc333', image = IMAGE2 })
      assert.is_true(session.connect(root))

      assert.same({ 'ty' }, detached)
      assert.same({ 'ty', 'ty' }, attached)
      assert.equals(0, vim.fn.isdirectory(old_files))
      assert.equals(1, #notified('was rebuilt'))
    end)

    it('keeps a file cache that still matches the bound image', function()
      write_config(bound_config())
      assert.is_true(session.connect(root))

      local files = remote.cache_dir({ image = IMAGE })
      vim.fn.mkdir(files, 'p')

      assert.is_true(session.connect(root))
      assert.equals(1, vim.fn.isdirectory(files))
    end)

    it('leaves the clients alone when the container cannot be resolved', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      assert.is_true(session.connect(root))

      resolved_app, resolve_err = nil, { kind = 'none', message = 'rift: container gone' }
      assert.is_false(session.connect(root))

      assert.same({}, detached)
      assert.equals(1, #notified('rift: container gone'))
    end)

    it('records a new container id without writing rift defaults', function()
      write_config({ version = 1, container = { name = 'myapp-app-1', id = 'old' } })

      assert.is_true(session.connect(root))

      local raw = vim.json.decode(table.concat(vim.fn.readfile(config.path(root)), '\n'))
      assert.equals('aaa111aaa111', raw.container.id)
      assert.is_nil(raw.docker)
      assert.is_nil(raw.run)
    end)

    it('stops on an invalid .rift.json before any docker call', function()
      write_config(bound_config({ run = { extra_args = '--gpus all' } }))
      local resolves, systems = 0, 0
      container.resolve = function()
        resolves = resolves + 1
        return resolved_app, nil
      end
      local original_system = vim.system
      vim.system = function(...)
        systems = systems + 1
        return original_system(...)
      end

      local ok = session.connect(root)
      vim.system = original_system

      assert.is_false(ok)
      assert.equals(0, resolves)
      assert.equals(0, systems)
      assert.same({}, docker_calls)
      assert.equals(1, #notified('run.extra_args: expected a list of strings'))
    end)

    it('does not rewrite .rift.json when nothing moved', function()
      write_config(bound_config({ languages = { enabled = {} } }))
      assert.is_true(session.connect(root))

      local before = vim.fn.getftime(config.path(root))
      local mtime_before = vim.fn.readfile(config.path(root))
      assert.is_true(session.connect(root))

      assert.same(mtime_before, vim.fn.readfile(config.path(root)))
      assert.equals(before, vim.fn.getftime(config.path(root)))
    end)
  end)

  -- A config that enables its servers on their first `FileType` has enabled
  -- nothing when the startup connect decides, so rift picks its default. When
  -- the user's `vim.lsp.enable` comes after, the guard reports it and the
  -- choice follows.
  describe('a server the user enables after connect', function()
    local adapters = require('rift.adapters.lsp')
    local fire, original_on_enable

    --- Let the queued redetection run.
    local function settle()
      vim.wait(2000, function()
        return not session.busy()
      end, 10)
    end

    before_each(function()
      fire = nil
      original_on_enable = guard.on_enable
      guard.on_enable = function(fn)
        fire = fn
      end
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
    end)

    after_each(function()
      guard.on_enable = original_on_enable
    end)

    it('is listened for from connect on, and not after disconnect', function()
      write_config(bound_config())
      assert.is_true(session.connect(root))
      assert.is_function(fire)

      local told
      guard.on_enable = function(...)
        told = { n = select('#', ...), ... }
      end
      session.disconnect(root)

      assert.is_not_nil(told, 'disconnect did not touch the listener')
      assert.is_nil(told[1], 'disconnect left a listener in place')
    end)

    it('switches the language to it, and says so', function()
      write_config(bound_config())
      assert.is_true(session.connect(root))
      assert.same({ 'ty' }, attached)

      enabled.pyright = true
      fire({ 'pyright' })
      settle()

      assert.same({ 'ty', 'pyright' }, attached)
      assert.same({ 'ty' }, detached)
      local said = notified('enabled pyright after rift connected')
      assert.equals(1, #said)
      assert.is_truthy(said[1].msg:find('switching python from ty to pyright', 1, true))
    end)

    it("does not read the server rift runs back as the user's choice", function()
      write_config(bound_config())
      assert.is_true(session.connect(root))

      -- rift enabled ty itself: Neovim says so, the guard knows better.
      enabled.ty = true
      enabled.pyright = true
      local original = guard.user_enabled
      guard.user_enabled = function(name)
        return name == 'pyright'
      end
      fire({ 'pyright' })
      settle()
      guard.user_enabled = original

      assert.same({ 'ty', 'pyright' }, attached)
      assert.same({ 'ty' }, detached)
    end)

    it('leaves things alone when the choice did not change', function()
      write_config(bound_config())
      assert.is_true(session.connect(root))

      fire({ 'ty' })
      settle()

      assert.same({ 'ty' }, attached)
      assert.same({}, detached)
      assert.same({}, notified('after rift connected'))
    end)

    it('leaves a language alone that .rift.json names servers for', function()
      write_config(bound_config({ adapters = { lsp = { servers = { python = { 'ty' } } } } }))
      assert.is_true(session.connect(root))
      local before = #docker_calls

      enabled.pyright = true
      fire({ 'pyright' })
      settle()

      assert.same({ 'ty' }, attached)
      assert.same({}, detached)
      assert.equals(before, #docker_calls)
    end)

    it('ignores a server rift has no adapter for, and one for another language', function()
      write_config(bound_config())
      assert.is_true(session.connect(root))

      enabled.copilot = true
      enabled.gopls = true
      fire({ 'copilot', 'gopls' })

      assert.is_false(session.busy())
      assert.same({ 'ty' }, attached)
    end)

    it('runs the detection once for a report naming several servers', function()
      write_config(bound_config())
      assert.is_true(session.connect(root))
      local forgets = 0
      local original = adapters.forget
      adapters.forget = function()
        forgets = forgets + 1
        return original()
      end

      enabled.pyright = true
      enabled.basedpyright = true
      fire({ 'pyright', 'basedpyright' })
      settle()
      adapters.forget = original

      assert.equals(1, forgets)
    end)

    it('does nothing once disconnected', function()
      write_config(bound_config())
      assert.is_true(session.connect(root))
      local report = fire
      session.disconnect(root)
      attached, detached = {}, {}

      enabled.pyright = true
      report({ 'pyright' })
      settle()

      assert.same({}, attached)
      assert.same({}, detached)
    end)
  end)

  describe('servers rift did not attach', function()
    local adapters = require('rift.adapters.lsp')

    --- A host client on the project's python buffers, as
    --- `lsp.foreign_clients` reports it.
    local function host(name)
      return {
        name = name,
        cmd = { name .. '-langserver', '--stdio' },
        filetypes = { 'python' },
        alongside = { 'ty' },
        adapter = (adapters.get(name)),
      }
    end

    local function attach_event(buf, client_id)
      vim.api.nvim_exec_autocmds('LspAttach', { buffer = buf, data = { client_id = client_id } })
    end

    local buf

    before_each(function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      buf = vim.api.nvim_create_buf(false, true)
    end)

    after_each(function()
      vim.api.nvim_buf_delete(buf, { force = true })
    end)

    it("warns once about a host type checker beside rift's server, and says what to do", function()
      foreign = { host('pyright') }

      assert.is_true(session.connect(root))
      assert.is_true(session.connect(root))

      local warnings = notified('pyright is also attached to python buffers')
      assert.equals(1, #warnings)
      assert.equals(vim.log.levels.WARN, warnings[1].level)
      assert.is_truthy(warnings[1].msg:find('pyright-langserver --stdio', 1, true))
      assert.is_truthy(warnings[1].msg:find("beside rift's ty", 1, true))
      assert.is_truthy(warnings[1].msg:find('adapters.lsp.servers.python', 1, true))
    end)

    it('says nothing about a linter, or a server rift has no adapter for', function()
      foreign = { host('ruff'), host('pylsp') }

      assert.is_true(session.connect(root))

      assert.same({}, notified('is also attached'))
    end)

    it('warns about one that attaches after connect, checking only that client', function()
      assert.is_true(session.connect(root))
      assert.same({}, notified('is also attached'))

      foreign = { host('basedpyright') }
      attach_event(buf, 42)

      assert.equals(1, #notified('basedpyright is also attached'))
      assert.same({ bufnr = buf, client_id = 42 }, foreign_filters[#foreign_filters])
    end)

    it('stops watching once disconnected, and warns again in the next session', function()
      foreign = { host('pyright') }
      assert.is_true(session.connect(root))
      session.disconnect(root)

      local asked = #foreign_filters
      attach_event(buf, 42)
      assert.equals(asked, #foreign_filters)

      assert.is_true(session.connect(root))
      assert.equals(2, #notified('pyright is also attached'))
    end)
  end)

  describe('languages()', function()
    it('takes the configured list verbatim', function()
      local cfg = bound_config({ languages = { enabled = { 'go', 'python' } } })
      assert.same({ 'go', 'python' }, session.languages(cfg, root))
    end)

    it('infers from marker files, in a fixed order', function()
      vim.fn.writefile({ 'module x' }, root .. '/go.mod')
      vim.fn.writefile({ '{}' }, root .. '/package.json')
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')

      assert.same({ 'python', 'go', 'javascript' }, session.languages(bound_config(), root))
    end)

    it('counts a language once however many of its markers are present', function()
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      vim.fn.writefile({ 'requests' }, root .. '/requirements.txt')

      assert.same({ 'python' }, session.languages(bound_config(), root))
    end)

    it('finds a marker file one directory below the root', function()
      -- A monorepo: `.git` at the top makes that the root, and the Python
      -- project lives in `backend/`.
      vim.fn.mkdir(root .. '/backend', 'p')
      vim.fn.writefile({ '[project]' }, root .. '/backend/pyproject.toml')

      assert.same({ 'python' }, session.languages(bound_config(), root))
    end)

    it('does not look inside dependency, build and hidden directories', function()
      vim.fn.mkdir(root .. '/node_modules/x', 'p')
      vim.fn.writefile({ '{}' }, root .. '/node_modules/x/package.json')
      vim.fn.mkdir(root .. '/node_modules', 'p')
      vim.fn.writefile({ '{}' }, root .. '/node_modules/package.json')
      vim.fn.mkdir(root .. '/target', 'p')
      vim.fn.writefile({ '[package]' }, root .. '/target/Cargo.toml')
      vim.fn.mkdir(root .. '/vendor', 'p')
      vim.fn.writefile({ 'module x' }, root .. '/vendor/go.mod')
      vim.fn.mkdir(root .. '/.venv', 'p')
      vim.fn.writefile({ '[project]' }, root .. '/.venv/pyproject.toml')

      assert.same({}, session.languages(bound_config(), root))
    end)

    it('does not look two directories down', function()
      vim.fn.mkdir(root .. '/services/api', 'p')
      vim.fn.writefile({ 'module x' }, root .. '/services/api/go.mod')

      assert.same({}, session.languages(bound_config(), root))
    end)

    it('takes meson.build and a compilation database under build/ as C', function()
      vim.fn.writefile({ "project('x', 'c')" }, root .. '/meson.build')
      assert.same({ 'c' }, session.languages(bound_config(), root))

      vim.fn.delete(root .. '/meson.build')
      vim.fn.mkdir(root .. '/build', 'p')
      vim.fn.writefile({ '[]' }, root .. '/build/compile_commands.json')
      assert.same({ 'c' }, session.languages(bound_config(), root))
    end)

    it('takes a Makefile as C only beside C or C++ sources', function()
      -- Plenty of Python and JavaScript projects keep a Makefile of tasks.
      vim.fn.writefile({ 'test:', '\tpytest' }, root .. '/Makefile')
      assert.same({}, session.languages(bound_config(), root))

      vim.fn.writefile({ 'int main(void) { return 0; }' }, root .. '/main.c')
      assert.same({ 'c' }, session.languages(bound_config(), root))
    end)

    it('takes a Makefile one level down as C beside its own sources', function()
      vim.fn.mkdir(root .. '/native', 'p')
      vim.fn.writefile({ 'all:' }, root .. '/native/Makefile')
      vim.fn.writefile({ 'int f();' }, root .. '/native/f.hpp')

      assert.same({ 'c' }, session.languages(bound_config(), root))
    end)
  end)

  describe('reap()', function()
    local HOST = vim.uv.os_gethostname()

    --- One `docker ps` row as `containers` asks for it.
    local function row(id, session_label, host, kind)
      return table.concat(
        { id, session_label, 'rift-proj-ty-' .. id, kind or 'lsp', host or '' },
        '\t'
      )
    end

    it('removes containers from dead sessions and spares the live ones', function()
      ps_output = table.concat({
        row('c0ffee01', run.session_label(), HOST),
        row('c0ffee02', DEAD_PID .. '-abc123', HOST),
        row('c0ffee03', '1-abc123', HOST),
      }, '\n')

      assert.equals(1, session.reap(bound_config(), root))

      local removals = docker_calls_for('rm')
      assert.equals(1, #removals)
      assert.same({ 'rm', '-f', 'c0ffee02' }, removals[1])
      assert.equals(0, #notified('removed stray container'))
    end)

    it('leaves a container from another host alone, whatever its pid', function()
      ps_output = table.concat({
        row('c0ffee01', DEAD_PID .. '-abc123', 'some-other-host'),
        row('c0ffee02', vim.fn.getpid() .. '-abc123', 'some-other-host'),
      }, '\n')

      assert.equals(0, session.reap(bound_config(), root))
      assert.same({}, docker_calls_for('rm'))
    end)

    it('removes one from this host whose session pid is dead', function()
      ps_output = row('c0ffee02', DEAD_PID .. '-abc123', HOST)

      assert.equals(1, session.reap(bound_config(), root))
      assert.same({ { 'rm', '-f', 'c0ffee02' } }, docker_calls_for('rm'))
    end)

    it("removes one carrying this pid but another session's nonce", function()
      -- The pid came round again, after a reboot or in another pid
      -- namespace: the Neovim that labelled it is not this one.
      ps_output = row('c0ffee02', vim.fn.getpid() .. '-abc123', HOST)

      assert.equals(1, session.reap(bound_config(), root))
    end)

    it('treats a container with no rift.host, from an older rift, as before', function()
      -- Three fields, as older rift's labels read back: the rest are empty.
      ps_output = table.concat({
        'c0ffee01\t' .. vim.fn.getpid() .. '\trift-proj-ty-' .. vim.fn.getpid(),
        'c0ffee02\t' .. DEAD_PID .. '\trift-proj-ty-' .. DEAD_PID,
      }, '\n')

      assert.equals(1, session.reap(bound_config(), root))
      assert.same({ { 'rm', '-f', 'c0ffee02' } }, docker_calls_for('rm'))
    end)

    it('filters by this project, so another project is never touched', function()
      session.reap(bound_config(), root)

      local ps = docker_calls_for('ps')[1]
      assert.is_truthy(vim.tbl_contains(ps, 'label=rift.project=' .. root))
    end)

    it('removes nothing when docker fails', function()
      docker.run = function(_, args)
        docker_calls[#docker_calls + 1] = args
        return '', 1, 'Cannot connect to the Docker daemon'
      end

      assert.equals(0, session.reap(bound_config(), root))
      assert.same({}, docker_calls_for('rm'))
    end)
  end)

  describe('containers()', function()
    it('reads the kind and host of each', function()
      ps_output = 'c0ffee01\t' .. run.session_label() .. '\tn\tprobe\thost-a'
      local c = session.containers(bound_config(), root)[1]
      assert.equals('probe', c.kind)
      assert.equals('host-a', c.host)
    end)

    it('marks only this session as mine', function()
      ps_output = table.concat({
        'c0ffee01\t' .. run.session_label() .. '\tn\tlsp\t' .. vim.uv.os_gethostname(),
        'c0ffee02\t' .. vim.fn.getpid() .. '-abc123\tn\tlsp\t' .. vim.uv.os_gethostname(),
      }, '\n')
      local rows = session.containers(bound_config(), root)
      assert.is_true(rows[1].mine)
      assert.is_true(rows[1].alive)
      assert.is_false(rows[2].mine)
    end)

    it('filters by kind when asked', function()
      session.containers(bound_config(), root, { kind = 'lsp' })

      local ps = docker_calls_for('ps')[1]
      assert.is_truthy(vim.tbl_contains(ps, 'label=rift.project=' .. root))
      assert.is_truthy(vim.tbl_contains(ps, 'label=rift.kind=lsp'))
    end)

    it('does not filter by kind otherwise', function()
      session.containers(bound_config(), root)

      for _, arg in ipairs(docker_calls_for('ps')[1]) do
        assert.is_falsy(arg:find('rift.kind=', 1, true))
      end
    end)
  end)

  describe('enqueue()', function()
    local async = require('rift.async')

    local function idle()
      assert(
        vim.wait(3000, function()
          return not session.busy()
        end, 10),
        'the queue never emptied'
      )
    end

    it('runs one operation at a time, in order, even when the first yields', function()
      local order = {}
      session.enqueue(nil, function()
        order[#order + 1] = 'first starts'
        async.sleep(50)
        order[#order + 1] = 'first ends'
      end)
      session.enqueue(nil, function()
        order[#order + 1] = 'second'
      end)

      assert.is_true(session.busy())
      idle()
      assert.same({ 'first starts', 'first ends', 'second' }, order)
    end)

    it(
      'runs a waiting operation once however often it is asked for, and tells every caller',
      function()
        local runs, dones = 0, 0
        session.enqueue(nil, function()
          async.sleep(50)
        end)
        for _ = 1, 3 do
          session.enqueue('connect:/p', function()
            runs = runs + 1
          end, {
            done = function()
              dones = dones + 1
            end,
          })
        end

        idle()
        assert.equals(1, runs)
        assert.equals(3, dones)
      end
    )

    it('says a command is waiting only when something is running', function()
      session.enqueue(nil, function() end, { waiting = 'rift: waiting for the spec' })
      assert.same({}, notified('waiting for the spec'))

      session.enqueue(nil, function()
        async.sleep(50)
      end)
      session.enqueue(nil, function() end, { waiting = 'rift: waiting for the spec' })

      assert.equals(1, #notified('waiting for the spec'))
      idle()
    end)

    it('reports an operation that throws, and carries on with the next', function()
      local reported, after = nil, false
      session.enqueue(nil, function()
        async.sleep(10)
        error('exploded')
      end, {
        done = function(ok, err)
          reported = { ok = ok, err = err }
        end,
      })
      session.enqueue(nil, function()
        error('unheard')
      end)
      session.enqueue(nil, function()
        after = true
      end)

      idle()
      assert.is_false(reported.ok)
      assert.is_truthy(reported.err:find('exploded', 1, true))
      assert.equals(1, #notified('unheard'))
      assert.is_true(after)
    end)
  end)

  describe('manageable_servers()', function()
    it("names every candidate for the project's languages, and what .rift.json adds", function()
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      local cfg = bound_config({
        adapters = { lsp = { servers = { python = { 'ty', 'my_pylsp' } } } },
      })

      local names = session.manageable_servers(cfg, root)

      for _, name in ipairs({ 'basedpyright', 'pyright', 'ruff', 'ty', 'my_pylsp' }) do
        assert.is_true(vim.tbl_contains(names, name), name .. ' is not held')
      end
      assert.equals(1, #vim.tbl_filter(function(n)
        return n == 'ty'
      end, names))
    end)

    it('asks this Neovim nothing: what it enabled is decided at connect', function()
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      local asked = false
      vim.lsp.is_enabled = function()
        asked = true
        return false
      end

      session.manageable_servers(bound_config(), root)

      assert.is_false(asked)
      assert.same({}, docker_calls)
    end)
  end)

  describe('update()', function()
    local provision = require('rift.provision')
    local languages = require('rift.languages')
    local original_update, original_resolve
    --- What `provision.update` answers, per server, and what it was asked.
    local answers, asked

    before_each(function()
      answers, asked = {}, {}
      original_update, original_resolve = provision.update, languages.resolve
      provision.update = function(_, _, adapter, opts)
        asked[#asked + 1] = { name = adapter.name, version = opts.version }
        local answer = answers[adapter.name]
        if not answer then
          return nil, 'rift: ' .. adapter.name .. ' blew up'
        end
        return answer, nil
      end
      -- The real one would probe the container for the toolchain.
      languages.resolve = function(_, _, _, name)
        return { language = name, env = {}, workdir = root, info = {} }, nil
      end
      write_config(bound_config({
        adapters = { lsp = { servers = { python = { 'ty', 'ruff' } } } },
        languages = { enabled = { 'python' } },
      }))
    end)

    after_each(function()
      provision.update = original_update
      languages.resolve = original_resolve
    end)

    --- Everything added to `list` since `from`: `attached_servers` is derived
    --- from these lists, so they cannot be cleared between the connect and
    --- the update.
    ---@param list string[]
    ---@param from integer
    ---@return string[]
    local function since(list, from)
      return vim.list_slice(list, from + 1)
    end

    it('updates every desired server and restarts only the ones that moved', function()
      assert.is_true(session.connect(root))
      local a, d = #attached, #detached
      answers.ty = { changed = true, tag = 'v0.0.79' }
      answers.ruff = { changed = false, tag = '0.14.2' }

      assert.is_true(session.update(nil, root))

      assert.same(
        { 'ty', 'ruff' },
        vim.tbl_map(function(x)
          return x.name
        end, asked)
      )
      assert.same({ 'ty' }, since(detached, d))
      assert.same({ 'ty' }, since(attached, a))
      assert.equals(1, #notified('rift: updated ty to v0.0.79'))
      assert.equals(1, #notified('rift: ruff is already 0.14.2'))
    end)

    it('updates only the server it was named', function()
      assert.is_true(session.connect(root))
      local a = #attached
      answers.ty = { changed = false, tag = 'v0.0.79' }

      assert.is_true(session.update('ty', root))

      assert.same(
        { 'ty' },
        vim.tbl_map(function(x)
          return x.name
        end, asked)
      )
      assert.same({}, since(attached, a))
    end)

    it('passes the pin on, and says a pinned server was left alone', function()
      write_config(bound_config({
        adapters = {
          lsp = {
            servers = { python = { 'ty' } },
            overrides = { ty = { version = 'v0.0.70' } },
          },
        },
        languages = { enabled = { 'python' } },
      }))
      answers.ty = { changed = false, pinned = true, tag = 'v0.0.70' }

      assert.is_true(session.update('ty', root))

      assert.same({ { name = 'ty', version = 'v0.0.70' } }, asked)
      assert.equals(1, #notified('rift: ty is pinned to v0.0.70 in .rift.json'))
    end)

    it('says a server rift pins is pinned by rift, not by .rift.json or the project', function()
      local ty = require('rift.adapters.lsp.ty')
      ty.provision.pin = { version = 'v0.0.70' }
      write_config(bound_config({
        adapters = { lsp = { servers = { python = { 'ty' } } } },
        languages = { enabled = { 'python' } },
      }))
      answers.ty = { changed = false, pinned = true, tag = 'v0.0.70' }

      local ok, err = pcall(session.update, 'ty', root)
      ty.provision.pin = nil
      assert.is_true(ok, err)

      assert.same({ { name = 'ty', version = 'v0.0.70' } }, asked)
      assert.equals(1, #notified('rift: ty is pinned to v0.0.70 by rift'))
    end)

    it('reports a server that failed and still updates the rest', function()
      answers.ruff = { changed = false, tag = '0.14.2' }

      assert.is_true(session.update(nil, root))

      assert.equals(1, #notified('rift: ty blew up'))
      assert.equals(1, #notified('rift: ruff is already 0.14.2'))
    end)

    it('refuses without a binding and never reaches docker', function()
      write_config({ version = 1 })
      docker_calls = {}

      assert.is_false(session.update(nil, root))

      assert.same({}, docker_calls)
      assert.equals(1, #notified('not initialised'))
    end)

    it('leaves a server that is not attached alone, having installed the new one', function()
      answers.ty = { changed = true, tag = 'v0.0.79' }
      answers.ruff = { changed = true, tag = '0.14.2' }

      assert.is_true(session.update(nil, root))

      assert.same({}, attached)
      assert.same({}, detached)
    end)
  end)

  describe('disconnect()', function()
    it('releases servers still held from startup', function()
      guard.hold({ 'rift_session_spec_held' })
      assert.is_true(guard.holding('rift_session_spec_held'))

      session.disconnect(root)

      assert.is_false(guard.holding('rift_session_spec_held'))
    end)

    it('detaches every attached server', function()
      write_config(bound_config({ languages = { enabled = { 'python' } } }))
      assert.is_true(session.connect(root))

      session.disconnect(root)
      assert.same({ 'ty' }, detached)
      assert.is_nil(session.current())
    end)

    it('ends the debug sessions in containers', function()
      write_config(bound_config())
      assert.is_true(session.connect(root))
      local dap = require('rift.dap')
      local terminate_all, ended = dap.terminate_all, 0
      dap.terminate_all = function()
        ended = ended + 1
      end

      session.disconnect(root)
      dap.terminate_all = terminate_all

      assert.equals(1, ended)
    end)

    it('stops the location watcher', function()
      write_config(bound_config({ languages = { enabled = { 'python' } } }))
      assert.is_true(session.connect(root))
      local torn_down = 0
      locations.teardown = function()
        torn_down = torn_down + 1
      end

      session.disconnect(root)

      assert.equals(1, torn_down)
    end)

    it('force-removes a container that outlived its client', function()
      write_config(bound_config())
      assert.is_true(session.connect(root))
      ps_output = 'dead1\t' .. run.session_label() .. '\trift-proj-ty-1'

      session.disconnect(root)

      local removals = docker_calls_for('rm')
      assert.equals(1, #removals)
      assert.same({ 'rm', '-f', 'dead1' }, removals[1])
      assert.equals(1, #notified('outlived its client'))
    end)

    it('makes no docker call when this Neovim bound nothing', function()
      write_config(bound_config())

      session.disconnect(root)
      assert.same({}, docker_calls)
    end)

    it('leaves .rift.json alone', function()
      write_config(bound_config({ languages = { enabled = { 'python' } } }))
      assert.is_true(session.connect(root))

      session.disconnect(root)
      assert.equals('myapp-app-1', config.load(root).container.name)
    end)

    it("drops what rift worked out about the project's image, saved answers too", function()
      -- With the root: the probe answers saved on disk for later sessions
      -- go as well, so the next connect asks the image again.
      write_config(bound_config())
      assert.is_true(session.connect(root))
      local forgot = {}
      local original = lsp.forget
      lsp.forget = function(r)
        forgot[#forgot + 1] = r or 'no root'
        return original(r)
      end

      session.disconnect(root)
      lsp.forget = original

      assert.same({ root }, forgot)
    end)
  end)

  describe('snapshot()', function()
    --- Every `app` `lsp.attach` was handed, in order.
    local apps

    before_each(function()
      apps = {}
      local stub = lsp.attach
      lsp.attach = function(cfg, app, root_, server)
        apps[#apps + 1] = app
        return stub(cfg, app, root_, server)
      end
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      docker_answers['commit'] = { SNAP .. '\n' }
    end)

    --- Every `docker image rm` target so far.
    ---@return string[]
    local function removed_images()
      local ids = {}
      for _, args in ipairs(docker_calls) do
        if args[1] == 'image' and args[2] == 'rm' then
          ids[#ids + 1] = args[#args]
        end
      end
      return ids
    end

    it('refuses when nothing is connected, without touching docker', function()
      session.snapshot(root)

      assert.same({}, docker_calls)
      assert.equals(1, #notified('not connected'))
    end)

    it('commits the app container with the project labels and no pause', function()
      assert.is_true(session.connect(root))

      session.snapshot(root)

      local commits = docker_calls_for('commit')
      assert.equals(1, #commits)
      local args = commits[1]
      assert.equals('--pause=false', args[2])
      assert.is_truthy(table.concat(args, ' '):find('LABEL "rift.snapshot"="true"', 1, true))
      assert.is_truthy(
        table.concat(args, ' '):find('LABEL "rift.project"="' .. root .. '"', 1, true)
      )
      assert.equals('aaa111aaa111', args[#args - 1])
      local prefix = 'rift-snapshot:' .. run.project_key(root) .. '-'
      assert.is_true(vim.startswith(args[#args], prefix))
      assert.is_truthy(args[#args]:sub(#prefix + 1):match('^%d+$'))
    end)

    it("reads the image id past the engine's deprecation notice on stdout", function()
      assert.is_true(session.connect(root))
      docker_answers['commit'] = {
        'Flag --pause has been deprecated, and enabled by default.\n' .. SNAP .. '\n',
      }

      session.snapshot(root)

      assert.equals(SNAP, session.current().snapshot)
      assert.equals(SNAP, apps[#apps].image)
    end)

    it('escapes what would end a LABEL value early', function()
      local odd = root .. '/a "b" $c'
      vim.fn.mkdir(odd, 'p')
      config.save(odd, bound_config())
      assert.is_true(session.connect(odd))

      session.snapshot(odd)

      local change = table.concat(docker_calls_for('commit')[1], ' ')
      local escaped = odd:gsub('["$]', '\\%0')
      assert.is_truthy(change:find('LABEL "rift.project"="' .. escaped .. '"', 1, true))
    end)

    it('restarts the servers on the snapshot image and keeps the same container', function()
      assert.is_true(session.connect(root))

      session.snapshot(root)

      assert.same({ 'ty' }, detached)
      assert.same({ 'ty', 'ty' }, attached)
      assert.equals(IMAGE, apps[1].image)
      assert.equals(SNAP, apps[2].image)
      -- `--volumes-from` and the namespaces follow this id: it must not move.
      assert.equals('aaa111aaa111', apps[2].id)
      assert.equals(SNAP, session.current().snapshot)
      assert.equals(1, #notified('using a snapshot of myapp-app-1'))
      assert.equals(0, #notified('was rebuilt'))
    end)

    it('never writes the snapshot into .rift.json', function()
      assert.is_true(session.connect(root))

      session.snapshot(root)

      local text = table.concat(vim.fn.readfile(config.path(root)), '\n')
      assert.is_nil(text:find(SNAP, 1, true))
      assert.equals(IMAGE, config.load(root).container.image)
    end)

    it('keeps the snapshot across the connects that follow', function()
      assert.is_true(session.connect(root))
      session.snapshot(root)

      assert.is_true(session.connect(root))

      assert.same({ 'ty', 'ty' }, attached)
      assert.same({ 'ty' }, detached)
      assert.equals(SNAP, session.current().app.image)
      assert.equals(IMAGE, config.load(root).container.image)
    end)

    it('forgets the snapshot on disconnect', function()
      assert.is_true(session.connect(root))
      session.snapshot(root)
      session.disconnect(root)

      assert.is_true(session.connect(root))

      assert.equals(IMAGE, apps[#apps].image)
      assert.is_nil(session.current().snapshot)
    end)

    it('forgets the snapshot when the container id changes', function()
      assert.is_true(session.connect(root))
      session.snapshot(root)

      resolved_app = app_table({ id = 'ccc333ccc333', image = IMAGE2 })
      assert.is_true(session.connect(root))

      assert.equals(IMAGE2, apps[#apps].image)
      assert.equals('ccc333ccc333', apps[#apps].id)
      assert.is_nil(session.current().snapshot)
    end)

    it('removes the older snapshots, once the servers are off them', function()
      assert.is_true(session.connect(root))
      docker_answers['image ls'] = { SNAP .. '\n' }
      session.snapshot(root)
      docker_answers['commit'] = { SNAP2 .. '\n' }
      docker_answers['image ls'] = { SNAP .. '\n' .. SNAP2 .. '\n' }
      docker_calls = {}

      session.snapshot(root)

      -- The one in use is never removed, and the old one goes only after
      -- the new one is committed and the servers have moved: an image a
      -- running container was started from cannot be removed.
      assert.same({ SNAP }, removed_images())
      assert.equals(SNAP2, session.current().snapshot)
      local order = {}
      for _, args in ipairs(docker_calls) do
        order[#order + 1] = args[1] == 'image' and args[2] or args[1]
      end
      assert.is_true(vim.fn.index(order, 'commit') < vim.fn.index(order, 'rm'))
    end)

    it('reports a failed commit and leaves the servers where they were', function()
      assert.is_true(session.connect(root))
      docker_answers['commit'] = { '', 1, 'Error response from daemon: no space left\n' }

      session.snapshot(root)

      assert.same({ 'ty' }, attached)
      assert.same({}, detached)
      assert.is_nil(session.current().snapshot)
      assert.equals(1, #notified('snapshot failed: Error response from daemon: no space left'))
      assert.same({}, removed_images())
    end)

    it('keeps the previous snapshot when the connect that follows fails', function()
      assert.is_true(session.connect(root))
      session.snapshot(root)
      docker_answers['commit'] = { SNAP2 .. '\n' }
      resolved_app, resolve_err = nil, { kind = 'none', message = 'rift: container gone' }

      session.snapshot(root)

      assert.equals(SNAP, session.current().snapshot)
      assert.same({}, removed_images())
    end)
  end)

  describe('cleanup()', function()
    local function exclude_file()
      vim.fn.mkdir(root .. '/.git/info', 'p')
      return root .. '/.git/info/exclude'
    end

    it(
      'disconnects and removes the config, exclude entry, env files, fetched files and caches',
      function()
        write_config(bound_config({ languages = { enabled = { 'python' } } }))
        assert.is_true(session.connect(root))
        vim.fn.writefile({ '# git ls-files --others', '.rift.json', '*.swp' }, exclude_file())
        local env = run.envfile(
          nil,
          app_table(),
          { SECRET = '1' },
          { project = root, server = 'ty' }
        )
        local old_env = run.envfile(
          nil,
          app_table({ id = 'ccc333ccc333' }),
          nil,
          { project = root, server = 'ty' }
        )
        local files = remote.cache_dir({ image = IMAGE })
        vim.fn.mkdir(files .. '/usr/lib', 'p')
        local key, other = run.project_key(root), run.project_key(root .. '-b')
        local target = cache .. '/target/linux-arm64/' .. key
        local gocache = cache .. '/gocache/linux-arm64/' .. key
        local index = cache .. '/index/' .. key
        local dap_state = cache .. '/state/dap/' .. key
        local other_target = cache .. '/target/linux-arm64/' .. other
        for _, dir in ipairs({
          target .. '/debug',
          gocache .. '/gopls',
          index,
          dap_state,
          other_target,
        }) do
          vim.fn.mkdir(dir, 'p')
        end
        vim.fn.mkdir(cache .. '/bin/linux-arm64', 'p')
        vim.fn.mkdir(cache .. '/state/biome', 'p')

        session.cleanup(root)

        assert.same({ 'ty' }, detached)
        assert.is_nil(session.current())
        assert.equals(0, vim.fn.filereadable(config.path(root)))
        assert.same({ '# git ls-files --others', '*.swp' }, vim.fn.readfile(exclude_file()))
        assert.equals(0, vim.fn.filereadable(env))
        assert.equals(0, vim.fn.filereadable(old_env))
        assert.equals(0, vim.fn.isdirectory(run.env_dir(root)))
        assert.equals(0, vim.fn.isdirectory(files))
        assert.equals(0, vim.fn.isdirectory(target))
        assert.equals(0, vim.fn.isdirectory(gocache))
        assert.equals(0, vim.fn.isdirectory(index))
        assert.equals(0, vim.fn.isdirectory(dap_state))
        -- Another project's, and shared by every project on the machine.
        assert.equals(1, vim.fn.isdirectory(other_target))
        assert.equals(1, vim.fn.isdirectory(cache .. '/bin/linux-arm64'))
        assert.equals(1, vim.fn.isdirectory(cache .. '/state/biome'))
        local done = notified('run :RiftInit to start again')
        assert.equals(1, #done)
        for _, what in ipairs({
          'the env files',
          'build artifacts',
          "gopls's caches",
          'the index',
          'saved state',
        }) do
          assert.is_truthy(done[1].msg:find(what, 1, true), what .. ' in: ' .. done[1].msg)
        end
      end
    )

    it("removes the project's snapshot images, after the servers are gone", function()
      write_config(bound_config())
      assert.is_true(session.connect(root))
      docker_answers['commit'] = { SNAP .. '\n' }
      session.snapshot(root)
      docker_answers['image ls'] = { SNAP .. '\n' .. SNAP2 .. '\n' }
      docker_calls = {}

      session.cleanup(root)

      local removed = {}
      for _, args in ipairs(docker_calls) do
        if args[1] == 'image' and args[2] == 'rm' then
          removed[#removed + 1] = args[#args]
        end
      end
      assert.same({ SNAP, SNAP2 }, removed)
      local listing = vim.tbl_filter(function(args)
        return args[1] == 'image' and args[2] == 'ls'
      end, docker_calls)[1]
      assert.is_truthy(vim.tbl_contains(listing, 'label=rift.project=' .. root))
      assert.is_truthy(vim.tbl_contains(listing, 'label=rift.snapshot=true'))
      assert.equals(1, #notified('snapshot images'))
    end)

    it('works without a connected session, reading the binding from the file', function()
      write_config(bound_config())
      local env = run.envfile(nil, app_table(), { SECRET = '1' }, { project = root, server = 'ty' })

      session.cleanup(root)

      -- Only the look for snapshots an earlier Neovim left: nothing is removed.
      assert.equals(1, #docker_calls)
      assert.same({ 'image', 'ls' }, vim.list_slice(docker_calls[1], 1, 2))
      assert.equals(0, vim.fn.filereadable(config.path(root)))
      assert.equals(0, vim.fn.filereadable(env))
    end)

    it("removes every container's env files for this project, and no other's", function()
      write_config(bound_config())
      run.envfile(nil, app_table(), nil, { project = root, server = 'ty' })
      run.envfile(nil, app_table({ id = 'ccc333ccc333' }), nil, { project = root, server = 'ty' })
      local other = run.envfile(nil, app_table(), nil, { project = root .. '-b', server = 'ty' })

      session.cleanup(root)

      assert.equals(0, vim.fn.isdirectory(run.env_dir(root)))
      assert.equals(1, vim.fn.filereadable(other))
      assert.equals(1, #notified('the env files'))
    end)

    it('removes a server version no other project uses, and keeps one another uses', function()
      write_config(bound_config())
      local function version(rel)
        local dir = cache .. '/' .. rel
        vim.fn.mkdir(dir, 'p')
        return dir
      end
      local ty = version('bin/linux-arm64/versions/ty/0.1')
      local ruff = version('bin/linux-arm64/versions/ruff/0.9')
      local elsewhere = vim.fn.tempname()
      vim.fn.mkdir(elsewhere, 'p')
      usage.record(root, 'ty', { ty })
      usage.record(root, 'ruff', { ruff })
      usage.record(elsewhere, 'ruff', { ruff })

      session.cleanup(root)

      assert.equals(0, vim.fn.isdirectory(ty))
      assert.equals(1, vim.fn.isdirectory(ruff))
      local done = notified('which no other project uses')
      assert.equals(1, #done)
      assert.is_truthy(done[1].msg:find('ty, which no other project uses', 1, true))
      assert.is_truthy(
        done[1].msg:find('kept ruff, which ' .. vim.fn.fnamemodify(elsewhere, ':~'), 1, true)
      )
      vim.fn.delete(elsewhere, 'rf')
    end)

    it("removes the project's build volumes, and only those", function()
      write_config(bound_config())
      local volume = require('rift.volume')
      local mine = volume.target_name(root, 'linux/arm64')
      local theirs = volume.target_name(root .. '-b', 'linux/arm64')
      vim.fn.mkdir(cache .. '/volumes', 'p')
      vim.fn.writefile({ '{}' }, cache .. '/volumes/' .. mine .. '.json')
      vim.fn.writefile({ '{}' }, cache .. '/volumes/' .. theirs .. '.json')

      session.cleanup(root)

      local removed = {}
      for _, args in ipairs(docker_calls) do
        if args[1] == 'volume' and args[2] == 'rm' then
          removed[#removed + 1] = args[3]
        end
      end
      assert.same({ mine }, removed)
      assert.equals(1, #notified("cargo's build volume"))
      assert.same(
        { volume.target_name(root .. '-b', 'linux/arm64') },
        volume.targets_of(root .. '-b')
      )
    end)

    it('warns once when .rift.json and setup() disagree about volumes', function()
      write_config(bound_config({ volumes = false }))
      assert.is_true(session.connect(root))
      assert.is_true(session.connect(root))
      assert.equals(1, #notified('rift follows setup()'))
    end)

    it('records the setup() value in .rift.json for a project bound before 0.2.0', function()
      write_config(bound_config())
      assert.is_true(session.connect(root))
      assert.is_true(config.load(root).volumes)
    end)

    it('says so when there is nothing to clean up', function()
      session.cleanup(root)

      assert.equals(1, #notified('nothing to clean up'))
    end)
  end)

  describe('the container watcher', function()
    local connects

    --- Give the debounce and any timer it started time to fire.
    local function settle(ms)
      vim.wait(ms or 150, function()
        return false
      end, 10)
    end

    before_each(function()
      connects = {}
      session.reconnect_delay = function()
        return 30
      end
      session.watch_restart_delay = function()
        return 20
      end
      session.connect = function(target)
        connects[#connects + 1] = target
        return true
      end
    end)

    it('starts one events process for the bound container', function()
      session.bind(bound_config(), app_table(), root)

      assert.equals(1, #watchers)
      assert.equals('aaa111aaa111', watchers[1].id)
      assert.is_true(session.watching())
    end)

    it('queues one connect for a die followed by a destroy', function()
      session.bind(bound_config(), app_table(), root)

      watchers[1].on_action('die')
      watchers[1].on_action('destroy')
      settle()

      assert.same({ root }, connects)
    end)

    it('waits out the debounce before connecting', function()
      session.reconnect_delay = function()
        return 200
      end
      session.bind(bound_config(), app_table(), root)

      -- libuv starts a timer from the loop's cached clock, which the
      -- synchronous bind above can leave behind under load; without this the
      -- debounce can fire inside the "not yet" window below.
      vim.uv.update_time()
      watchers[1].on_action('die')
      settle(50)
      assert.same({}, connects)

      vim.wait(500, function()
        return #connects == 1
      end, 10)
      assert.same({ root }, connects)
    end)

    it('connects again for a later change once the first has run', function()
      session.bind(bound_config(), app_table(), root)

      watchers[1].on_action('die')
      settle()
      watchers[1].on_action('die')
      settle()

      assert.equals(2, #connects)
    end)

    it('ignores an action that is neither die nor destroy', function()
      session.bind(bound_config(), app_table(), root)

      watchers[1].on_action('start')
      settle()

      assert.same({}, connects)
    end)

    it('is stopped by disconnect, and a pending connect goes with it', function()
      session.bind(bound_config(), app_table(), root)
      watchers[1].on_action('die')

      session.disconnect(root)
      settle()

      assert.is_true(watchers[1].killed)
      assert.is_false(session.watching())
      assert.same({}, connects)
    end)

    it('moves to the new container when the app is rebound to another id', function()
      session.bind(bound_config(), app_table(), root)
      session.bind(bound_config(), app_table({ id = 'bbb222bbb222' }), root)

      assert.equals(2, #watchers)
      assert.is_true(watchers[1].killed)
      assert.is_false(watchers[2].killed)
      assert.equals('bbb222bbb222', watchers[2].id)

      -- The old process may still deliver what it had already read.
      watchers[1].on_action('die')
      settle()
      assert.same({}, connects)
    end)

    describe('through connect()', function()
      before_each(function()
        session.connect = originals.connect
      end)

      it('follows a recreated container', function()
        write_config(bound_config())
        assert.is_true(session.connect(root))
        assert.equals(1, #watchers)

        resolved_app = app_table({ id = 'ccc333ccc333' })
        assert.is_true(session.connect(root))

        assert.equals(2, #watchers)
        assert.is_true(watchers[1].killed)
        assert.equals('ccc333ccc333', watchers[2].id)
        assert.is_true(session.watching())
      end)

      it('keeps the process it has when nothing moved', function()
        write_config(bound_config())
        assert.is_true(session.connect(root))
        assert.is_true(session.connect(root))

        assert.equals(1, #watchers)
        assert.is_false(watchers[1].killed)
      end)

      it('connects once for a burst of die and destroy events', function()
        write_config(bound_config())
        assert.is_true(session.connect(root))
        local calls = 0
        session.connect = function(target, opts)
          calls = calls + 1
          return originals.connect(target, opts)
        end

        watchers[1].on_action('die')
        watchers[1].on_action('destroy')
        watchers[1].on_action('die')
        settle()

        assert.equals(1, calls)
      end)
    end)

    describe('when the events process exits', function()
      it('starts another after a pause', function()
        session.bind(bound_config(), app_table(), root)

        watchers[1].on_exit(1, 'daemon went away')
        assert.is_false(session.watching())
        vim.wait(500, function()
          return #watchers == 2
        end, 10)

        assert.equals(2, #watchers)
        assert.equals('aaa111aaa111', watchers[2].id)
        assert.is_true(session.watching())
      end)

      it('does not start another after being stopped on purpose', function()
        session.bind(bound_config(), app_table(), root)

        session.unwatch()
        watchers[1].on_exit(nil, '')
        settle()

        assert.equals(1, #watchers)
      end)

      it('gives up after three exits in a minute, saying so once', function()
        session.bind(bound_config(), app_table(), root)

        for i = 1, 2 do
          watchers[i].on_exit(1, '')
          vim.wait(500, function()
            return #watchers == i + 1
          end, 10)
        end
        assert.equals(3, #watchers)
        assert.equals(0, #notified('not watching the container'))

        watchers[3].on_exit(1, '')
        settle()

        assert.equals(3, #watchers)
        assert.is_false(session.watching())
        assert.equals(1, #notified('not watching the container'))
        assert.equals(1, #notified(':RiftConnect after a recreate'))
      end)

      it('is armed again by the next connect', function()
        write_config(bound_config())
        session.connect = originals.connect
        assert.is_true(session.connect(root))
        for i = 1, 2 do
          watchers[i].on_exit(1, '')
          vim.wait(500, function()
            return #watchers == i + 1
          end, 10)
        end
        watchers[3].on_exit(1, '')
        settle()
        assert.is_false(session.watching())

        assert.is_true(session.connect(root))

        assert.equals(4, #watchers)
        assert.is_true(session.watching())
      end)

      it('keeps going when the process cannot be spawned at all', function()
        docker.events = function()
          return nil, 'ENOENT'
        end

        session.bind(bound_config(), app_table(), root)
        assert.is_false(session.watching())
        settle()

        -- Bound all the same: the watcher is a convenience.
        assert.is_not_nil(session.current())
      end)
    end)
  end)

  describe('on_server_exit()', function()
    local connects

    before_each(function()
      connects = {}
      session.reconnect_delay = function()
        return 10
      end
      session.connect = function(target)
        connects[#connects + 1] = target
        return true
      end
      session.bind(bound_config(), app_table(), root)
    end)

    --- Fire one exit and let its debounce elapse.
    local function exit_and_settle()
      session.on_server_exit('ty', 1, 0)
      vim.wait(200, function()
        return false
      end, 20)
    end

    it('reconnects once, however many servers went down together', function()
      session.on_server_exit('ty', 1, 0)
      session.on_server_exit('pyright', 1, 0)
      session.on_server_exit('gopls', 1, 0)

      vim.wait(200, function()
        return #connects > 0
      end, 10)
      vim.wait(100, function()
        return false
      end, 20)

      assert.same({ root }, connects)
    end)

    it('gives up after three reconnects in the window and says where to look', function()
      exit_and_settle()
      exit_and_settle()
      exit_and_settle()
      assert.equals(3, #connects)

      exit_and_settle()
      assert.equals(3, #connects)
      assert.equals(1, #notified('not restarting it again'))

      -- and stays quiet rather than repeating itself on the next exit
      exit_and_settle()
      assert.equals(3, #connects)
      assert.equals(1, #notified('not restarting it again'))
    end)

    it('ignores the exit of a server rift stopped on purpose', function()
      -- A restart takes the client down with SIGTERM, which looks exactly
      -- like a crash from `on_exit`. It must not spend a retry.
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      session.connect = originals.connect

      session.disconnect(root)
      assert.is_true(session.connect(root))
      assert.same({ 'ty' }, attached)

      resolved_app = app_table({ id = 'bbb222bbb222' })
      assert.is_true(session.connect(root))
      assert.same({ 'ty' }, detached)

      session.connect = function(target)
        connects[#connects + 1] = target
        return true
      end
      exit_and_settle()

      assert.same({}, connects)
    end)

    it('ignores the exit of a server that dropped out of the desired set', function()
      -- Same rule as a restart: rift asked for this exit, so it must not
      -- spend a retry. `ensure_servers` marks it through `stop_client`.
      write_config(bound_config({ adapters = { lsp = { servers = { python = { 'ty' } } } } }))
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      session.connect = originals.connect

      session.disconnect(root)
      assert.is_true(session.connect(root))
      assert.same({ 'ty' }, attached)

      write_config(bound_config({ adapters = { lsp = { servers = { python = { 'pyright' } } } } }))
      assert.is_true(session.connect(root))
      assert.same({ 'ty' }, detached)

      session.connect = function(target)
        connects[#connects + 1] = target
        return true
      end
      exit_and_settle()

      assert.same({}, connects)
    end)

    it('spends the budget on the reconnects it schedules for itself', function()
      -- Those reconnects go through the real `connect`, which starts a fresh
      -- budget for a `:RiftConnect` the user typed. Doing that for its own
      -- reconnect would relaunch a server that fails on every launch for ever.
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      session.connect = originals.connect
      session.disconnect(root)
      assert.is_true(session.connect(root))

      -- Nothing ever comes up, so every reconnect re-attaches and the count
      -- of attaches is the count of reconnects, plus the first connect.
      stopped.ty = true
      exit_and_settle()
      exit_and_settle()
      exit_and_settle()
      exit_and_settle()

      assert.equals(4, #attached)
      assert.equals(1, #notified('not restarting it again'))
    end)

    it('starts a fresh budget when the user connects by hand', function()
      write_config(bound_config())
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      session.connect = originals.connect
      session.disconnect(root)
      assert.is_true(session.connect(root))

      stopped.ty = true
      exit_and_settle()
      exit_and_settle()
      exit_and_settle()
      exit_and_settle()
      assert.equals(4, #attached)

      -- What the exhaustion message tells the user to do once they have
      -- fixed it: the server comes back, and so does the budget.
      assert.is_true(session.connect(root))
      assert.equals(5, #attached)

      exit_and_settle()
      assert.equals(6, #attached)
    end)

    it('does nothing once disconnected', function()
      session.disconnect(root)
      exit_and_settle()
      assert.same({}, connects)
    end)
  end)

  describe('init()', function()
    it("drops what rift worked out about the project's image, saved answers too", function()
      write_config({ version = 1 })
      container.discover = function()
        return app_table(), nil
      end
      session.connect = function()
        return true
      end
      local forgot = {}
      local original = lsp.forget
      lsp.forget = function(r)
        forgot[#forgot + 1] = r or 'no root'
        return original(r)
      end

      session.init(nil, root)
      lsp.forget = original

      assert.same({ root }, forgot)
    end)

    it('writes the binding, preferring the compose service over the name', function()
      write_config({ version = 1 })
      container.discover = function()
        return app_table({ compose = { project = 'myapp', service = 'app' } }), nil
      end
      session.connect = function()
        return true
      end

      session.init()

      local cfg = config.load(root).container
      assert.equals('app', cfg.compose_service)
      assert.equals('myapp', cfg.compose_project)
      assert.equals('myapp-app-1', cfg.name)
      assert.equals('aaa111aaa111', cfg.id)
      assert.equals(IMAGE, cfg.image)
    end)

    it('records the server this Neovim already had enabled, and says so', function()
      write_config({ version = 1 })
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      enabled.ty = true
      container.discover = function()
        return app_table(), nil
      end
      session.connect = function()
        return true
      end

      session.init()

      assert.same({ 'ty' }, config.load(root).adapters.lsp.servers.python)
      assert.equals(1, #notified('running ty for python in the container'))
    end)

    it('records the resolved set, not both checkers the user had enabled', function()
      -- The trap this closes: an explicit list in .rift.json is the one
      -- input rift honours verbatim, so writing the raw detection would bake
      -- "two checkers on one buffer" into the file permanently and silently.
      write_config({ version = 1 })
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      enabled.ty = true
      enabled.pyright = true
      container.discover = function()
        return app_table(), nil
      end
      session.connect = function()
        return true
      end

      session.init()

      assert.same({ 'ty' }, config.load(root).adapters.lsp.servers.python)
      assert.equals(1, #notified('pyright was enabled for python too'))
    end)

    it('records a linter alongside the checker it recorded', function()
      write_config({ version = 1 })
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      enabled.ty = true
      enabled.ruff = true
      container.discover = function()
        return app_table(), nil
      end
      session.connect = function()
        return true
      end

      session.init()

      assert.same({ 'ruff', 'ty' }, config.load(root).adapters.lsp.servers.python)
    end)

    it('writes no server block when the user enabled none of them', function()
      -- The fallback to rift's own default stays dynamic on purpose: pinning
      -- it here would hide every adapter that lands later.
      write_config({ version = 1 })
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      container.discover = function()
        return app_table(), nil
      end
      session.connect = function()
        return true
      end

      session.init()

      assert.is_nil(vim.tbl_get(config.load(root), 'adapters', 'lsp', 'servers', 'python'))
      assert.equals(0, #notified('already enabled in this Neovim'))
    end)

    it('never writes over a server the user chose in .rift.json', function()
      write_config({ version = 1, adapters = { lsp = { servers = { python = 'pyright' } } } })
      vim.fn.writefile({ '[project]' }, root .. '/pyproject.toml')
      enabled.ty = true
      container.discover = function()
        return app_table(), nil
      end
      session.connect = function()
        return true
      end

      session.init()

      assert.equals('pyright', config.load(root).adapters.lsp.servers.python)
    end)

    it('warns when the container has no bind mount covering the project', function()
      write_config({ version = 1 })
      container.discover = function()
        return app_table(), nil
      end
      session.connect = function()
        return true
      end

      session.init()
      local said = notified('cannot see your edits')
      assert.equals(1, #said)
      -- Not a promise about dependencies: whether they resolve depends on
      -- where the language keeps them, and the language says so itself.
      assert.is_nil(said[1].msg:find('dependencies', 1, true))
    end)

    it('does not warn when a bind mount covers the project', function()
      write_config({ version = 1 })
      container.discover = function()
        return app_table({
          mounts = { { type = 'bind', source = root, destination = '/app', rw = true } },
        }),
          nil
      end
      session.connect = function()
        return true
      end

      session.init()
      assert.same({}, notified('cannot see your edits'))
    end)

    it('names the other checkout when the container runs one, and nothing else', function()
      write_config({ version = 1 })
      local main = '/code/c-main'
      container.discover = function()
        return app_table({
          mounts = { { type = 'bind', source = main, destination = '/src', rw = true } },
        }),
          nil
      end
      session.connect = function()
        return true
      end
      local worktree = require('rift.worktree')
      local original = worktree.rebase
      worktree.rebase = function(app)
        return vim.tbl_extend('force', app, { other_checkout = main })
      end

      session.init()
      worktree.rebase = original

      local said = notified('cannot see your edits')
      assert.equals(1, #said)
      assert.truthy(said[1].msg:find(main .. ', another checkout', 1, true))
    end)

    it('offers a picker when discovery is ambiguous, and binds the choice', function()
      write_config({ version = 1 })
      local items
      container.discover = function()
        return nil,
          {
            kind = 'ambiguous',
            message = 'rift: multiple running compose services; pick one',
            candidates = {
              {
                ID = 'aaa111aaa111',
                Name = 'myapp-app-1',
                Service = 'app',
                Image = 'myapp:latest',
              },
              { ID = 'ddd444ddd444', Name = 'myapp-db-1', Service = 'db', Image = 'postgres:16' },
            },
          }
      end
      container.inspect = function(_, ref)
        return app_table({ id = ref, name = 'myapp-db-1' }), nil
      end
      session.connect = function()
        return true
      end

      vim.ui.select = function(candidates, opts, on_choice)
        items = vim.tbl_map(opts.format_item, candidates)
        on_choice(candidates[2])
      end

      session.init()
      -- the binding runs in the queue and waits on git for the exclude file
      vim.wait(3000, function()
        return not session.busy()
      end)

      assert.same({ 'myapp-app-1 (app, myapp:latest)', 'myapp-db-1 (db, postgres:16)' }, items)
      assert.equals('ddd444ddd444', config.load(root).container.id)
    end)

    it('writes nothing when the picker is cancelled', function()
      write_config({ version = 1 })
      container.discover = function()
        return nil, { kind = 'ambiguous', message = 'pick one', candidates = { { ID = 'a' } } }
      end
      vim.ui.select = function(_, _, on_choice)
        on_choice(nil)
      end

      session.init()
      assert.is_nil(config.load(root).container)
    end)

    it('reports a discovery failure and writes nothing', function()
      write_config({ version = 1 })
      container.discover = function()
        return nil, { kind = 'none', message = 'rift: no running container mounts this project' }
      end

      session.init()
      assert.equals(1, #notified('no running container mounts'))
      assert.is_nil(config.load(root).container)
    end)
  end)

  describe('complete()', function()
    it("lists running containers, minus rift's own tooling containers", function()
      ps_output = table.concat({
        'myapp-app-1\t',
        'myapp-db-1\t',
        'rift-proj-ty-42\t/Users/me/proj',
      }, '\n')

      assert.same({ 'myapp-app-1', 'myapp-db-1' }, session.complete(''))
    end)

    it('filters by what has been typed', function()
      ps_output = 'myapp-app-1\t\nmyapp-db-1\t\nother-1\t'
      assert.same({ 'myapp-app-1', 'myapp-db-1' }, session.complete('myapp'))
    end)

    it('returns nothing when docker is unreachable', function()
      docker.run = function()
        return '', 1, 'Cannot connect to the Docker daemon'
      end
      assert.same({}, session.complete(''))
    end)
  end)
end)
