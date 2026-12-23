local adapters = require('rift.adapters.lsp')
local exits = require('rift.lsp.exits')
local guard = require('rift.lsp.guard')
local lsp = require('rift.lsp')
local provision = require('rift.provision')
local run = require('rift.run')
local ty = require('rift.adapters.lsp.ty')
local H = require('tests.helpers')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'myapp-app-1',
  image = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  image_ref = 'myapp:latest',
  running = true,
  user = '1000:1000',
  env = { 'PATH=/usr/local/bin:/usr/bin:/bin' },
  workdir = '/app',
  mounts = {},
  platform = 'linux/arm64',
}

local ROOT = '/Users/me/proj'

local PY_JSON = vim.json.encode({
  path = { '/usr/local/lib/python3.11/site-packages' },
  prefix = '/usr/local',
  version = '3.11.4 (main) [GCC]',
})

local cfg = H.cfg

local index_of = H.index_of

describe('rift.adapters.lsp', function()
  local original_is_enabled
  --- Which servers this Neovim is pretending to have enabled.
  local enabled

  before_each(function()
    enabled = {}
    original_is_enabled = vim.lsp.is_enabled
    vim.lsp.is_enabled = function(name)
      return enabled[name] == true
    end
    adapters.forget()
  end)

  after_each(function()
    vim.lsp.is_enabled = original_is_enabled
    adapters.forget()
    adapters._reset()
  end)

  --- Register a second adapter for python for this test, so multi-candidate
  --- behaviour is testable before a real one exists. Returns a teardown.
  ---
  --- `opts.role` and `opts.priority` are set only when given, so the
  --- default -- an adapter that declares neither -- stays testable.
  ---@param name string
  ---@param opts { role: string?, priority: integer? }?
  ---@return fun()
  local function with_extra_adapter(name, opts)
    opts = opts or {}
    adapters._register(name, {
      name = name,
      languages = { 'python' },
      filetypes = { 'python' },
      role = opts.role,
      priority = opts.priority,
      provision = {},
      requires = {},
      inject = function()
        return {}
      end,
    })
    return adapters._reset
  end

  --- Write an adapter file the way another plugin would: into its own
  --- directory on the runtimepath, under rift's module path. rift must not
  --- see it. The module's `name` is `as`, so a test can tell which file a
  --- loaded adapter came from. Returns a teardown.
  ---@param name string file name, without `.lua`
  ---@param as string? the `name` field, default `name`
  ---@return fun()
  local function with_rtp_adapter(name, as)
    local dir = vim.fn.tempname()
    local mod = dir .. '/lua/rift/adapters/lsp'
    vim.fn.mkdir(mod, 'p')
    vim.fn.writefile({
      'return {',
      "  name = '" .. (as or name) .. "',",
      "  languages = { 'python' },",
      "  filetypes = { 'python' },",
      '  provision = {},',
      '  requires = {},',
      '  inject = function()',
      '    return {}',
      '  end,',
      '}',
    }, mod .. '/' .. name .. '.lua')

    vim.opt.rtp:prepend(dir)
    return function()
      vim.opt.rtp:remove(dir)
      vim.fn.delete(dir, 'rf')
    end
  end

  describe('candidates()', function()
    -- Asserted as properties, not as a census: the list grows with every
    -- adapter that lands, and these should not need editing when it does.
    it('finds the adapters that serve a language', function()
      local found = adapters.candidates('python')

      assert.is_true(#found > 0)
      for _, name in ipairs({ 'ty', 'pyright' }) do
        assert.is_true(vim.tbl_contains(found, name), name .. ' is not a python candidate')
      end
      for _, name in ipairs(found) do
        local adapter = adapters.get(name)
        assert.is_truthy(adapter, name .. ' is not loadable')
        assert.is_true(
          vim.tbl_contains(adapter.languages, 'python'),
          name .. ' does not serve python'
        )
      end
    end)

    it('is sorted, so the attach order does not depend on the filesystem', function()
      local found = adapters.candidates('python')
      local sorted = vim.deepcopy(found)
      table.sort(sorted)

      assert.same(sorted, found)
    end)

    it('includes an adapter registered for the session', function()
      local before = adapters.candidates('python')
      assert.is_false(vim.tbl_contains(before, 'fakepyright'))

      with_extra_adapter('fakepyright')
      local found = adapters.candidates('python')

      assert.is_true(vim.tbl_contains(found, 'fakepyright'), 'the registered adapter is missing')
      assert.equals(#before + 1, #found)
    end)

    it('forgets a registered adapter after _reset()', function()
      with_extra_adapter('fakepyright')
      adapters._reset()

      assert.is_false(vim.tbl_contains(adapters.candidates('python'), 'fakepyright'))
      assert.is_nil(adapters.get('fakepyright'))
    end)

    it('ignores an adapter file another plugin puts on the runtimepath', function()
      -- Seeing it would make the adapter shape a public API by accident.
      local teardown = with_rtp_adapter('fakepyright')
      local found = adapters.candidates('python')
      local names = adapters.names()
      teardown()

      assert.is_false(vim.tbl_contains(found, 'fakepyright'))
      assert.is_false(vim.tbl_contains(names, 'fakepyright'))
    end)

    it('is empty for a language rift has no adapter for', function()
      assert.same({}, adapters.candidates('cobol'))
    end)
  end)

  describe('detect()', function()
    it('reports only the candidates this Neovim has enabled', function()
      local teardown = with_extra_adapter('fakepyright')
      enabled.fakepyright = true

      local found = adapters.detect('python')
      teardown()

      assert.same({ 'fakepyright' }, found)
    end)

    it('reports nothing when the user enabled none of them', function()
      assert.same({}, adapters.detect('python'))
    end)

    it('does not count a server enabled after the first look', function()
      -- rift enables what it attaches, so a second look would read its own
      -- choice back as the user's.
      assert.same({}, adapters.detect('python'))
      enabled.ty = true
      assert.same({}, adapters.detect('python'))
    end)

    describe('with what the guard knows', function()
      local original_user_enabled, known

      before_each(function()
        known = {}
        original_user_enabled = guard.user_enabled
        guard.user_enabled = function(name)
          return known[name]
        end
      end)

      after_each(function()
        guard.user_enabled = original_user_enabled
      end)

      it("does not read a server rift enabled itself back as the user's", function()
        -- rift attached ty and enabled it: Neovim says enabled, the guard
        -- knows the user did not.
        enabled.ty = true
        known.ty = false
        enabled.pyright = true
        known.pyright = true

        assert.same({ 'pyright' }, adapters.detect('python'))
      end)

      it('asks Neovim about a server the guard has not seen', function()
        enabled.pyright = true

        assert.same({ 'pyright' }, adapters.detect('python'))
      end)

      it("takes the guard's word that the user turned a server off", function()
        enabled.pyright = true
        known.pyright = false

        assert.same({}, adapters.detect('python'))
      end)
    end)

    it('looks again after forget()', function()
      assert.same({}, adapters.detect('python'))
      enabled.ty = true
      adapters.forget()

      assert.same({ 'ty' }, adapters.detect('python'))
    end)
  end)

  describe('get()', function()
    it('returns the ty adapter', function()
      local adapter, err = adapters.get('ty')
      assert.is_nil(err)
      assert.equals('ty', adapter.name)
      assert.is_function(adapter.inject)
    end)

    it('reports an unsupported server without throwing', function()
      local adapter, err = adapters.get('sourcekit')
      assert.is_nil(adapter)
      assert.is_truthy(err:find('no LSP adapter for `sourcekit`', 1, true))
    end)

    it('rejects a name that could escape the registry', function()
      local adapter, err = adapters.get('../../run')
      assert.is_nil(adapter)
      assert.is_truthy(err:find('invalid server name', 1, true))
    end)

    it('does not treat the registry itself as an adapter', function()
      local adapter, err = adapters.get('init')
      assert.is_nil(adapter)
      assert.is_truthy(err:find('no LSP adapter for `init`', 1, true))
    end)

    it('does not load an adapter file another plugin puts on the runtimepath', function()
      -- A `.rift.json` naming it must be refused as unknown, not attached.
      local teardown = with_rtp_adapter('fakepyright')
      local adapter, err = adapters.get('fakepyright')
      teardown()

      assert.is_nil(adapter)
      assert.is_truthy(err:find('no LSP adapter for `fakepyright`', 1, true))
    end)

    it('returns the same module a plain require of the adapter does', function()
      -- Tests and health checks change a field on the required module and
      -- expect the registry to see it.
      assert.is_true(rawequal(ty, adapters.get('ty')))
    end)

    describe('when another plugin has a file named like a built-in', function()
      local MODNAME = 'rift.adapters.lsp.ty'
      local teardown

      before_each(function()
        teardown = with_rtp_adapter('ty', 'shadow')
        package.loaded[MODNAME] = nil
      end)

      after_each(function()
        teardown()
        -- Put back the module every other spec holds.
        package.loaded[MODNAME] = ty
      end)

      it("loads rift's own adapter, not the other file", function()
        local adapter = assert(adapters.get('ty'))
        assert.equals('ty', adapter.name)
      end)

      it('replaces a copy of the other file that was already required', function()
        assert.equals('shadow', require(MODNAME).name)

        local adapter = assert(adapters.get('ty'))

        assert.equals('ty', adapter.name)
        assert.is_true(rawequal(adapter, package.loaded[MODNAME]))
      end)
    end)
  end)

  describe('for_language()', function()
    it('defaults python to ty', function()
      assert.same({ 'ty' }, adapters.for_language(cfg(), 'python'))
    end)

    it('takes a single configured server as a list', function()
      local conf = cfg({ adapters = { lsp = { servers = { python = 'pyright' } } } })
      assert.same({ 'pyright' }, adapters.for_language(conf, 'python'))
    end)

    it('takes a configured list verbatim, so a linter can attach alongside', function()
      local conf = cfg({ adapters = { lsp = { servers = { python = { 'ty', 'ruff' } } } } })
      assert.same({ 'ty', 'ruff' }, adapters.for_language(conf, 'python'))
    end)

    it('prefers a server the user already enabled over the default', function()
      local teardown = with_extra_adapter('fakepyright')
      enabled.fakepyright = true
      adapters.forget()

      local servers = adapters.for_language(cfg(), 'python')
      teardown()

      assert.same({ 'fakepyright' }, servers)
    end)

    it('attaches one checker when the user enabled two, the higher-priority one', function()
      -- The realistic shape of this: `ty` and `pyright` both enabled after
      -- trying them, or `basedpyright` added without removing `pyright`.
      -- Two checkers on one buffer publish contradictory diagnostics.
      enabled.ty = true
      local teardown = with_extra_adapter('fakepyright', { role = 'primary', priority = 2 })
      enabled.fakepyright = true
      adapters.forget()

      local decision = adapters.select(cfg(), 'python')
      teardown()

      assert.same({ 'ty' }, decision.servers)
      assert.equals('ty', decision.primary)
      assert.same({ 'fakepyright' }, decision.passed_over)
      assert.equals('enabled', decision.source)
    end)

    it('keeps a linter alongside the checker that won', function()
      -- The case the one-primary rule must not break: `ruff` and `biome`
      -- exist precisely to attach beside a checker, and `ruff` is in
      -- Python's own default list for that reason.
      enabled.ty = true
      enabled.ruff = true
      local teardown = with_extra_adapter('fakepyright', { role = 'primary', priority = 2 })
      enabled.fakepyright = true
      adapters.forget()

      local decision = adapters.select(cfg(), 'python')
      teardown()

      assert.same({ 'ruff', 'ty' }, decision.servers)
      assert.same({ 'fakepyright' }, decision.passed_over)
    end)

    it(
      'drops an adapter that declares no role, rather than letting it be a second checker',
      function()
        -- An adapter that forgets the field is treated as a primary of the
        -- worst priority: it still attaches when it is alone, and loses to a
        -- declared primary rather than quietly doubling up.
        enabled.ty = true
        local teardown = with_extra_adapter('fakepyright')
        enabled.fakepyright = true
        adapters.forget()

        local decision = adapters.select(cfg(), 'python')
        teardown()

        assert.same({ 'ty' }, decision.servers)
        assert.same({ 'fakepyright' }, decision.passed_over)
      end
    )

    it('honours an explicit list of two checkers -- the file is a decision', function()
      local conf = cfg({ adapters = { lsp = { servers = { python = { 'ty', 'pyright' } } } } })
      local decision = adapters.select(conf, 'python')

      assert.same({ 'ty', 'pyright' }, decision.servers)
      assert.same({}, decision.passed_over)
      assert.equals('config', decision.source)
    end)

    it('keeps a name it has no adapter for, so attach can report it', function()
      -- Swallowing it here would turn a typo in .rift.json into a server
      -- that silently never attaches and never explains why.
      local conf = cfg({ adapters = { lsp = { servers = { python = { 'ty', 'sourcekit' } } } } })
      assert.same({ 'ty', 'sourcekit' }, adapters.for_language(conf, 'python'))
    end)

    it('lets .rift.json override what the user enabled', function()
      enabled.ty = true
      local conf = cfg({ adapters = { lsp = { servers = { python = 'pyright' } } } })

      assert.same({ 'pyright' }, adapters.for_language(conf, 'python'))
    end)

    it('returns nothing for a language with no default', function()
      assert.same({}, adapters.for_language(cfg(), 'cobol'))
    end)

    it('does not hand out the config table itself', function()
      local conf = cfg({ adapters = { lsp = { servers = { python = { 'ty' } } } } })
      local list = adapters.for_language(conf, 'python')
      list[#list + 1] = 'ruff'
      assert.same({ 'ty' }, conf.adapters.lsp.servers.python)
    end)
  end)

  describe('config()', function()
    -- `run.argv` writes the env file under the cache: keep that out of the
    -- developer's real one.
    local cache, original_cache_dir
    before_each(function()
      cache = vim.fn.tempname()
      original_cache_dir = run.cache_dir
      run.cache_dir = function()
        return cache
      end
    end)
    after_each(function()
      run.cache_dir = original_cache_dir
      vim.fn.delete(cache, 'rf')
    end)

    local ctx = {
      cfg = cfg(),
      app = APP,
      root = ROOT,
      resolved = { env = { X = '1' }, workdir = ROOT, info = {} },
      server_bin = '/opt/rift/fake',
      name = 'rift-proj-fake-1',
      bin_mount = '/cache/bin/linux-arm64',
      extra_mounts = {},
    }
    local fake = { name = 'fake', filetypes = { 'python' } }

    it('builds cmd through run.argv with the args after the entrypoint', function()
      local conf = adapters.config(ctx, fake, { args = { 'server', '--x' } })
      assert.equals('docker', conf.cmd[1])
      assert.equals('/opt/rift/fake', conf.cmd[index_of(conf.cmd, '--entrypoint') + 1])
      assert.same({ 'server', '--x' }, vim.list_slice(conf.cmd, #conf.cmd - 1))
      assert.equals(ROOT, H.root_for(conf, ROOT .. '/a.py'))
      assert.same({ 'python' }, conf.filetypes)
      assert.same({}, conf.settings)
    end)

    it("writes the server's env to a file named after the adapter", function()
      local conf = adapters.config(ctx, fake)
      local path = conf.cmd[index_of(conf.cmd, '--env-file') + 1]

      assert.equals(run.env_dir(ROOT, APP.id) .. '/fake', path)
      assert.is_true(vim.tbl_contains(vim.fn.readfile(path), 'X=1'))
    end)

    it('nulls processId only for a server that watches the client pid', function()
      assert.is_nil(adapters.config(ctx, fake).before_init)

      local watching = vim.tbl_extend('force', fake, { watches_client_pid = true })
      local conf = adapters.config(ctx, watching)
      local params = { processId = 123 }
      conf.before_init(params)
      assert.equals(vim.NIL, params.processId)
    end)

    it('merges spec.extra over the result', function()
      local conf = adapters.config(ctx, fake, { extra = { root_dir = '/elsewhere' } })
      assert.equals('/elsewhere', conf.root_dir)
    end)

    -- A string root_dir has Neovim start the server for every buffer of the
    -- filetype, wherever it lives, in a container that cannot see the file.
    describe('root_dir', function()
      local conf
      before_each(function()
        conf = adapters.config(ctx, fake)
      end)

      it('serves a file under the project', function()
        assert.equals(ROOT, H.root_for(conf, ROOT .. '/a.py'))
        assert.equals(ROOT, H.root_for(conf, ROOT .. '/pkg/deep/b.py'))
      end)

      it('serves a file fetched from the container, for the second hop', function()
        assert.equals(
          ROOT,
          H.root_for(conf, '/usr/lib/x.py', function(buf)
            vim.b[buf].rift_remote = {}
          end)
        )
      end)

      it('serves a fetched file marked only after it was asked', function()
        -- The order `gd` produces: Neovim's filetype detection fires
        -- FileType before the shim's BufNewFile has fetched and marked it.
        local buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_name(buf, '/usr/lib/x.py')
        local root
        conf.root_dir(buf, function(dir)
          root = dir
        end)
        assert.is_nil(root)
        vim.b[buf].rift_remote = {}

        vim.wait(200, function()
          return root ~= nil
        end, 5)
        vim.api.nvim_buf_delete(buf, { force = true })
        assert.equals(ROOT, root)
      end)

      it('declines a file anywhere else, then and later', function()
        assert.is_nil(H.root_for(conf, '/elsewhere/a.py'))
        assert.is_nil(H.root_for(conf, '/usr/lib/x.py'))
      end)

      it('declines a sibling project whose path merely starts the same', function()
        assert.is_nil(H.root_for(conf, ROOT .. '2/a.py'))
      end)

      it('declines a buffer with no name', function()
        local buf = vim.api.nvim_create_buf(false, true)
        local called = false
        conf.root_dir(buf, function()
          called = true
        end)
        vim.wait(50, function()
          return called
        end, 5)
        vim.api.nvim_buf_delete(buf, { force = true })
        assert.is_false(called)
      end)

      -- Through Neovim's own enable callback and filetype detection, and
      -- the real BufNewFile shim, with an in-process server in place of the
      -- container and a stub in place of `docker cp`.
      describe('through vim.lsp.enable', function()
        local name = 'rift_root_dir_spec'
        local remote = require('rift.remote')
        local original_system

        before_each(function()
          vim.cmd('filetype on')
          conf.cmd = function(dispatchers)
            local closing = false
            return {
              request = function(method, _, callback)
                callback(nil, method == 'initialize' and { capabilities = {} } or nil)
                return true, 1
              end,
              notify = function(method)
                if method == 'exit' then
                  dispatchers.on_exit(0, 15)
                end
                return true
              end,
              is_closing = function()
                return closing
              end,
              terminate = function()
                closing = true
              end,
            }
          end
          vim.lsp.config(name, conf)
          vim.lsp.enable(name)

          original_system = vim.system
          vim.system = function(argv, ...)
            if argv[1] == 'docker' and argv[2] == 'cp' then
              vim.fn.writefile({ 'def get(): ...' }, argv[#argv])
              return {
                wait = function()
                  return { code = 0, stdout = '', stderr = '' }
                end,
              }
            end
            return original_system(argv, ...)
          end
          remote.setup(ctx.cfg, APP, ROOT)
        end)

        after_each(function()
          remote.teardown()
          vim.system = original_system
          vim.lsp.enable(name, false)
          for _, client in ipairs(vim.lsp.get_clients({ name = name })) do
            client:stop(true)
          end
          vim.cmd('silent! %bwipeout!')
        end)

        --- Whether `buf` gets the server within a moment.
        local function attached(buf)
          return vim.wait(300, function()
            return #vim.lsp.get_clients({ bufnr = buf, name = name }) > 0
          end, 10)
        end

        --- A python buffer named `file`, as `:edit` would make one.
        local function python_buffer(file)
          local buf = vim.api.nvim_create_buf(true, false)
          vim.api.nvim_buf_set_name(buf, file)
          vim.bo[buf].filetype = 'python'
          return buf
        end

        it('attaches a file under the project', function()
          assert.is_true(attached(python_buffer(ROOT .. '/attached.py')))
        end)

        it('attaches nothing to a file outside it', function()
          assert.is_false(attached(python_buffer('/elsewhere/attached.py')))
        end)

        it('attaches a dependency fetched from the container, for the second hop', function()
          local file = '/usr/local/lib/python3.11/site-packages/requests/api.py'
          vim.cmd.edit(file)
          local buf = vim.api.nvim_get_current_buf()

          assert.is_truthy(vim.b[buf].rift_remote, 'the shim did not fetch it')
          assert.equals('acwrite', vim.bo[buf].buftype)
          assert.is_true(attached(buf))
        end)
      end)
    end)
  end)

  describe('overrides()', function()
    it('is always a table', function()
      assert.same({}, adapters.overrides(cfg(), 'ty'))
    end)

    it('reads the server block', function()
      local conf = cfg({ adapters = { lsp = { overrides = { ty = { version = '0.0.78' } } } } })
      assert.equals('0.0.78', adapters.overrides(conf, 'ty').version)
    end)
  end)
end)

describe('rift.adapters.lsp.ty', function()
  local cache, original_cache_dir

  before_each(function()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
  end)

  after_each(function()
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
  end)

  local function ctx(conf)
    return {
      cfg = conf or cfg(),
      app = APP,
      root = ROOT,
      resolved = { language = 'python', env = {}, workdir = ROOT, info = {} },
      server_bin = '/opt/rift/ty',
      name = 'rift-proj-ty-1',
      bin_mount = cache .. '/bin/linux-arm64',
    }
  end

  it('declares a static binary and needs nothing from the image', function()
    assert.equals('static_binary', ty.provision.kind)
    assert.equals('ty', ty.provision.bin)
    assert.same({}, ty.requires)
    assert.same({ 'python' }, ty.filetypes)
  end)

  it('builds cmd through run.argv, with the mounted binary as entrypoint', function()
    local c = ctx()
    local conf = ty.inject(c)

    assert.same(
      run.argv(c.cfg, {
        app = APP,
        project = ROOT,
        entrypoint = '/opt/rift/ty',
        args = { 'server' },
        env = {},
        name = 'rift-proj-ty-1',
        server = 'ty',
        kind = 'lsp',
        bin_mount = c.bin_mount,
      }),
      conf.cmd
    )
    assert.is_truthy(vim.tbl_contains(conf.cmd, 'rift.kind=lsp'))

    assert.equals('/opt/rift/ty', conf.cmd[index_of(conf.cmd, '--entrypoint') + 1])
    assert.equals('server', conf.cmd[#conf.cmd])
  end)

  it('roots the server at the host path, so project paths need no mapping', function()
    local conf = ty.inject(ctx())
    assert.equals(ROOT, H.root_for(conf, ROOT .. '/a.py'))
    assert.is_true(vim.tbl_contains(conf.cmd, ROOT .. ':' .. ROOT))
  end)

  it('passes the language env through to the container', function()
    local c = ctx()
    c.resolved.env = { PYTHONPATH = '/opt/rift/lib/python' }
    ty.inject(c)

    local lines = vim.fn.readfile(run.env_dir(ROOT, APP.id) .. '/ty')
    assert.is_true(vim.tbl_contains(lines, 'PYTHONPATH=/opt/rift/lib/python'))
  end)

  it('has no settings unless the user configured some', function()
    assert.same({}, ty.inject(ctx()).settings)
  end)

  it('takes settings from the user override block', function()
    local conf = cfg({
      adapters = { lsp = { overrides = { ty = { settings = { ty = { logLevel = 'debug' } } } } } },
    })
    assert.same({ ty = { logLevel = 'debug' } }, ty.inject(ctx(conf)).settings)
  end)

  it('does not alias the user config into the client settings', function()
    local conf = cfg({ adapters = { lsp = { overrides = { ty = { settings = { a = 1 } } } } } })
    local settings = ty.inject(ctx(conf)).settings
    settings.a = 2
    assert.equals(1, conf.adapters.lsp.overrides.ty.settings.a)
  end)
end)

describe('rift.lsp', function()
  local cache, original_cache_dir, original_lsp, original_system, notifications, original_notify
  local calls

  --- Stub `vim.system`: python probes answer with `PY_JSON`, `docker ps`
  --- with `ps_stdout`, everything else exits 0.
  local function stub_system(ps_stdout)
    vim.system = function(argv)
      calls.system[#calls.system + 1] = argv
      local stdout = ''
      if argv[2] == 'ps' then
        stdout = ps_stdout or ''
      elseif vim.tbl_contains(argv, '-c') then
        stdout = PY_JSON
      end
      return {
        wait = function()
          return { code = 0, stdout = stdout, stderr = '' }
        end,
      }
    end
  end

  --- Only what rift said. Neovim notifies about plenty else -- a deferred
  --- startup error lands on the first `vim.wait` in the suite -- and a test
  --- that indexes `notifications[1]` is really asserting that nothing else in
  --- the process ever notified, which is not what it means.
  ---@return table[]
  local function rift_notifications()
    return vim.tbl_filter(function(n)
      return type(n.msg) == 'string' and n.msg:find('rift:', 1, true) ~= nil
    end, notifications)
  end

  --- A fake `vim.lsp.Client`: `stop()` is a method on the client itself on
  --- 0.12, `vim.lsp.stop_client` being deprecated.
  ---@param id integer
  ---@param cmd string[]
  ---@param state? { initialized?: boolean, stopped?: boolean, attached_buffers?: table }
  local function fake_client(id, cmd, state)
    state = state or {}
    return {
      id = id,
      name = 'ty',
      config = { cmd = cmd },
      initialized = state.initialized ~= false,
      attached_buffers = state.attached_buffers or {},
      stop = function(self)
        calls.stop[#calls.stop + 1] = self.id
      end,
      is_stopped = function()
        return state.stopped == true
      end,
    }
  end

  --- Stub the three `vim.lsp` entry points the orchestrator uses. `clients`
  --- is what `get_clients` returns until a stop is requested, filtered the
  --- way Neovim filters: a client joins a buffer only once initialized, and
  --- a starting one is visible only when `_uninitialized` asks for it.
  local function stub_lsp(clients)
    vim.lsp.config = function(name, conf)
      calls.config[#calls.config + 1] = { name = name, conf = conf }
    end
    vim.lsp.enable = function(name, enable)
      calls.enable[#calls.enable + 1] = { name = name, enable = enable }
    end
    vim.lsp.get_clients = function(filter)
      filter = filter or {}
      -- a stopped client is gone from the next query, as it would be
      if #calls.stop > 0 then
        return {}
      end
      return vim.tbl_filter(function(client)
        return (filter.name == nil or client.name == filter.name)
          and (filter.bufnr == nil or client.attached_buffers[filter.bufnr] ~= nil)
          and (filter._uninitialized or client.initialized)
      end, clients or {})
    end
  end

  before_each(function()
    -- `lsp.forget()` also clears the memoised language resolutions, which
    -- are per container for the session: without it a test that counts probes
    -- counts zero, because an earlier test already asked.
    lsp.forget()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache .. '/bin/linux-arm64', 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end

    calls = { config = {}, enable = {}, stop = {}, system = {} }
    original_lsp = {
      config = vim.lsp.config,
      enable = vim.lsp.enable,
      get_clients = vim.lsp.get_clients,
    }
    original_system = vim.system

    notifications = {}
    original_notify = vim.notify
    vim.notify = function(msg, level)
      notifications[#notifications + 1] = { msg = msg, level = level }
    end

    lsp.attached = {}
  end)

  after_each(function()
    for k, v in pairs(original_lsp) do
      vim.lsp[k] = v
    end
    vim.system = original_system
    exits.reset()
    vim.notify = original_notify
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
    lsp.attached = {}
    guard.reset()
  end)

  local function place_binary()
    local path = cache .. '/bin/linux-arm64/ty'
    vim.fn.writefile({ '#!/bin/true' }, path)
    return path
  end

  it('remembers the filetypes it attached for', function()
    place_binary()
    stub_system()
    stub_lsp()

    assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
    assert.same({ 'python' }, lsp.attached.ty.filetypes)
  end)

  it('records what the server was started from', function()
    place_binary()
    stub_system()
    stub_lsp()

    assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
    assert.equals(lsp.fingerprint(cfg(), APP, 'ty'), lsp.attached.ty.fingerprint)
  end)

  it('records which cached binary this project runs, for :RiftCleanup', function()
    place_binary()
    stub_system()
    stub_lsp()

    assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
    local paths = require('rift.usage').records()[ROOT]
    assert.is_truthy(paths and vim.tbl_contains(paths, 'bin/linux-arm64/ty'), vim.inspect(paths))
  end)

  describe('fingerprint()', function()
    it('is the same for the same inputs', function()
      assert.equals(lsp.fingerprint(cfg(), APP, 'ty'), lsp.fingerprint(cfg(), APP, 'ty'))
    end)

    it('changes with each thing the server is started from', function()
      local base = lsp.fingerprint(cfg(), APP, 'ty')
      local changed = {
        docker = lsp.fingerprint(cfg({ docker = { args = { '--context', 'x' } } }), APP, 'ty'),
        run = lsp.fingerprint(cfg({ run = { extra_args = { '--cpus', '2' } } }), APP, 'ty'),
        settings = lsp.fingerprint(
          cfg({ adapters = { lsp = { overrides = { ty = { settings = { a = 1 } } } } } }),
          APP,
          'ty'
        ),
        version = lsp.fingerprint(
          cfg({ adapters = { lsp = { overrides = { ty = { version = '0.0.1' } } } } }),
          APP,
          'ty'
        ),
        language = lsp.fingerprint(
          cfg({ languages = { python = { interpreter = '/usr/bin/python3' } } }),
          APP,
          'ty'
        ),
        id = lsp.fingerprint(cfg(), vim.tbl_extend('force', APP, { id = 'bbb' }), 'ty'),
        image = lsp.fingerprint(cfg(), vim.tbl_extend('force', APP, { image = 'sha256:b' }), 'ty'),
      }
      for what, fp in pairs(changed) do
        assert.are_not.equals(base, fp, what)
      end
    end)

    it("ignores another server's override and another language's block", function()
      local base = lsp.fingerprint(cfg(), APP, 'ty')
      assert.equals(
        base,
        lsp.fingerprint(
          cfg({ adapters = { lsp = { overrides = { ruff = { settings = { a = 1 } } } } } }),
          APP,
          'ty'
        )
      )
      assert.equals(base, lsp.fingerprint(cfg({ languages = { go = { x = 1 } } }), APP, 'ty'))
    end)
  end)

  it('registers and enables the adapter config', function()
    place_binary()
    stub_system()
    stub_lsp()

    assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))

    assert.equals(1, #calls.config)
    assert.equals('ty', calls.config[1].name)

    local conf = calls.config[1].conf
    assert.equals(ROOT, H.root_for(conf, ROOT .. '/a.py'))
    assert.equals('docker', conf.cmd[1])
    assert.equals('/opt/rift/ty', conf.cmd[index_of(conf.cmd, '--entrypoint') + 1])
    assert.is_function(conf.on_exit)
    assert.is_nil(conf.cmd_env)

    assert.same({ { name = 'ty', enable = nil } }, calls.enable)
    local container = lsp.attached.ty.container
    assert.is_not_nil(container:match('^rift%-proj%-ty%-%d+%-%x+$'), container)
    assert.equals(container, conf.cmd[index_of(conf.cmd, '--name') + 1])
  end)

  it("records the binary mount it gave the server's container", function()
    place_binary()
    stub_system()
    stub_lsp()

    assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))

    local bin_mount
    for _, a in ipairs(calls.config[1].conf.cmd) do
      bin_mount = a:match('^(.*):/opt/rift:ro$') or bin_mount
    end
    assert.is_truthy(bin_mount, 'no /opt/rift mount in the argv')
    assert.same(
      { { source = bin_mount, dst = '/opt/rift', readonly = true } },
      lsp.attached.ty.mounts
    )
  end)

  it('unions the mounts of every attached server, once per path', function()
    lsp.attached.clangd = {
      mounts = {
        { source = '/cache/bin', dst = '/opt/rift', readonly = true },
        { source = '/cache/index', dst = ROOT .. '/.cache/clangd' },
      },
    }
    lsp.attached.tsc = {
      mounts = {
        { source = '/cache/bin', dst = '/opt/rift', readonly = true },
        { volume = 'proj_nm', dst = ROOT .. '/node_modules' },
      },
    }

    assert.same({
      { source = '/cache/bin', dst = '/opt/rift', readonly = true },
      { source = '/cache/index', dst = ROOT .. '/.cache/clangd' },
      { volume = 'proj_nm', dst = ROOT .. '/node_modules' },
    }, lsp.tooling_mounts())

    -- A copy: `remote.lua` must not be able to edit what `lsp` recorded.
    lsp.tooling_mounts()[1].dst = '/elsewhere'
    assert.equals('/opt/rift', lsp.attached.clangd.mounts[1].dst)
  end)

  it('starts ty without a probe container first', function()
    -- Nothing `ty` needs comes from asking the image: no `requires`, no
    -- libc-sensitive build, and the interpreter's answer is not read.
    place_binary()
    stub_system()
    stub_lsp()

    assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))

    local probes = vim.tbl_filter(function(argv)
      return vim.tbl_contains(argv, 'rift.kind=probe')
    end, calls.system)
    assert.same({}, probes)
  end)

  it('lets a .rift.json pin beat the version the adapter derives from the project', function()
    place_binary()
    stub_system()
    stub_lsp()

    -- The adapter derives one version; the developer pinned another. What
    -- reaches `provision.ensure` is the pin: that precedence is decided
    -- here, so `provision` never has to read the LSP override block.
    local seen = {}
    local original_ensure = provision.ensure
    provision.ensure = function(_, _, adapter, opts)
      seen[#seen + 1] = { adapter = adapter.name, version = opts and opts.version }
      return '/opt/rift/ty', nil
    end
    local original_version = ty.version
    ty.version = function()
      return 'derived'
    end

    local ok = pcall(function()
      assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
      assert.same({ { adapter = 'ty', version = 'derived' } }, seen)

      seen = {}
      lsp.forget()
      local pinned = cfg({ adapters = { lsp = { overrides = { ty = { version = 'v0.0.70' } } } } })
      assert.is_true(lsp.attach(pinned, APP, ROOT, 'ty'))
      assert.same({ { adapter = 'ty', version = 'v0.0.70' } }, seen)
    end)

    provision.ensure = original_ensure
    ty.version = original_version
    assert.is_true(ok)
  end)

  it('reports a non-zero exit through the hook the session installs', function()
    place_binary()
    stub_system()
    stub_lsp()

    local reported = {}
    local original_hook = lsp.on_server_exit
    lsp.on_server_exit = function(name, code, signal)
      reported[#reported + 1] = { name = name, code = code, signal = signal }
    end

    assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
    local conf = calls.config[1].conf
    conf.on_exit(0, 0, 7)
    conf.on_exit(1, 15, 7)
    vim.wait(100, function()
      return #reported == 1
    end)
    lsp.on_server_exit = original_hook

    -- A clean exit is logged but is nobody's business to reconnect from.
    assert.same({ { name = 'ty', code = 1, signal = 15 } }, reported)
  end)

  describe('a server that exits because it was asked to stop', function()
    local original_hook, original_by_id, saved_notify, reported, notified

    before_each(function()
      place_binary()
      stub_system()
      stub_lsp()
      reported, notified = {}, {}
      original_hook = lsp.on_server_exit
      lsp.on_server_exit = function(name, code)
        reported[#reported + 1] = { name = name, code = code }
      end
      -- What Neovim's `Client:stop()` leaves on the client: rift asked for
      -- nothing, the user ran `:lsp stop`.
      original_by_id = vim.lsp.get_client_by_id
      vim.lsp.get_client_by_id = function(id)
        return id == 7 and { id = 7, name = 'ty', _is_stopping = true } or nil
      end
      saved_notify = vim.notify
      vim.notify = function(msg)
        notified[#notified + 1] = msg
      end
    end)

    after_each(function()
      lsp.on_server_exit = original_hook
      vim.lsp.get_client_by_id = original_by_id
      vim.notify = saved_notify
    end)

    it('is not restarted, whatever its exit code', function()
      -- `tsc` 7.0.2 exits 1 after a correct `shutdown` and `exit`, so a
      -- `:lsp stop tsc` read as a crash had rift start it again in seconds.
      assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
      calls.config[1].conf.on_exit(1, 0, 7)
      vim.wait(100, function()
        return lsp.attached.ty.exit ~= nil
      end)
      vim.wait(50)

      assert.same({}, reported)
      assert.same({ code = 1, signal = 0, stopped = true }, lsp.attached.ty.exit)
    end)

    it("is not reported as a crash by Neovim's exit notice", function()
      assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
      calls.config[1].conf.on_exit(1, 0, 7)
      vim.wait(100, function()
        return lsp.attached.ty.exit ~= nil
      end)

      local notice = 'Client ty quit with exit code 1 and signal 0. Check log for errors: x'
      vim.notify(notice)
      -- Only that one: a real crash afterwards is still said out loud.
      vim.notify(notice)

      assert.same({ notice }, notified)
    end)

    it('still reconnects after a crash, when nobody asked it to stop', function()
      vim.lsp.get_client_by_id = function(id)
        return id == 7 and { id = 7, name = 'ty', _is_stopping = false } or nil
      end
      assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
      calls.config[1].conf.on_exit(1, 0, 7)
      vim.wait(100, function()
        return #reported == 1
      end)

      assert.same({ { name = 'ty', code = 1 } }, reported)
      assert.same({ code = 1, signal = 0 }, lsp.attached.ty.exit)
    end)
  end)

  describe('a start that lost the race for its container name (RIFT-64)', function()
    local original_hook, original_by_id, original_wait, saved_notify
    local reported, notified, held, fired, buf

    before_each(function()
      place_binary()
      stub_lsp()
      reported, notified, fired = {}, {}, 0
      -- How many more `docker ps` looks still find the old container.
      held = 2
      vim.system = function(argv, _, on_exit)
        calls.system[#calls.system + 1] = argv
        local stdout = ''
        if argv[2] == 'ps' and vim.tbl_contains(argv, '-aq') then
          stdout = held > 0 and 'c0ffee\n' or ''
          held = held - 1
        elseif vim.tbl_contains(argv, '-c') then
          stdout = PY_JSON
        end
        local result = { code = 0, stdout = stdout, stderr = '' }
        -- The wait runs in a task, which asks for the callback.
        if on_exit then
          vim.schedule(function()
            on_exit(result)
          end)
        end
        return {
          wait = function()
            return result
          end,
        }
      end
      original_hook = lsp.on_server_exit
      lsp.on_server_exit = function(name, code)
        reported[#reported + 1] = { name = name, code = code }
      end
      original_by_id = vim.lsp.get_client_by_id
      vim.lsp.get_client_by_id = function(id)
        return id == 7 and { id = 7, name = 'ty', _is_stopping = false } or nil
      end
      original_wait = lsp.name_wait
      saved_notify = vim.notify
      vim.notify = function(msg)
        notified[#notified + 1] = msg
      end
      vim.api.nvim_create_augroup('nvim.lsp.enable', { clear = true })
      vim.api.nvim_create_autocmd('FileType', {
        group = 'nvim.lsp.enable',
        pattern = 'python',
        callback = function()
          fired = fired + 1
        end,
      })
      buf = vim.api.nvim_create_buf(true, false)
      vim.bo[buf].filetype = 'python'
      fired = 0
    end)

    after_each(function()
      lsp.on_server_exit = original_hook
      vim.lsp.get_client_by_id = original_by_id
      lsp.name_wait = original_wait
      vim.notify = saved_notify
      pcall(vim.api.nvim_del_augroup_by_name, 'nvim.lsp.enable')
      vim.api.nvim_buf_delete(buf, { force = true })
    end)

    local NOTICE = 'Client ty quit with exit code 125 and signal 0. Check log for errors: x'

    it('waits for the old container to go, then starts again, saying nothing', function()
      assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
      fired = 0
      calls.config[1].conf.on_exit(125, 0, 7)
      vim.wait(2000, function()
        return fired > 0
      end, 20)
      vim.notify(NOTICE)

      assert.is_true(fired > 0, 'the server was not started again')
      assert.same({}, reported)
      assert.same({}, notified)
    end)

    it('says so itself and reconnects as before when no container holds the name', function()
      held = 0
      assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
      calls.config[1].conf.on_exit(125, 0, 7)
      vim.wait(200, function()
        return #reported > 0
      end)

      assert.same({ { name = 'ty', code = 125 } }, reported)
      assert.equals(1, #vim.tbl_filter(function(m)
        return m:find('docker could not start ty', 1, true) ~= nil
      end, notified))
    end)

    it('hands over to the reconnect when the old container outlasts the wait', function()
      held = 1000
      lsp.name_wait = function()
        return 200
      end
      assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
      calls.config[1].conf.on_exit(125, 0, 7)
      vim.wait(2000, function()
        return #reported > 0
      end, 20)

      assert.same({ { name = 'ty', code = 125 } }, reported)
    end)

    it('does not wait when another client of the server is still running', function()
      held = 1000
      assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
      local original_get = vim.lsp.get_clients
      vim.lsp.get_clients = function()
        return {
          {
            id = 3,
            name = 'ty',
            is_stopped = function()
              return false
            end,
          },
          {
            id = 7,
            name = 'ty',
            is_stopped = function()
              return false
            end,
          },
        }
      end
      fired = 0
      calls.config[1].conf.on_exit(125, 0, 7)
      vim.wait(300, function()
        return #reported > 0
      end, 20)
      vim.lsp.get_clients = original_get
      held = 0
      vim.wait(300)

      assert.same({ { name = 'ty', code = 125 } }, reported)
      assert.equals(0, fired, 'it started the server again beside the live one')
    end)
  end)

  it('remembers how its server exited, for `:checkhealth` to tell died from not started', function()
    place_binary()
    stub_system()
    stub_lsp()

    local original_hook = lsp.on_server_exit
    lsp.on_server_exit = function() end

    assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
    local first = calls.config[1].conf
    assert.is_nil(lsp.attached.ty.exit)

    first.on_exit(1, 9, 7)
    vim.wait(100, function()
      return lsp.attached.ty.exit ~= nil
    end)
    assert.same({ code = 1, signal = 9 }, lsp.attached.ty.exit)

    -- A new container replaces the entry. The old client's exit arriving
    -- late is about a container that is no longer this server's.
    assert.is_true(lsp.attach(cfg(), APP, ROOT, 'ty'))
    assert.is_nil(lsp.attached.ty.exit)
    first.on_exit(1, 9, 7)
    vim.wait(50)
    lsp.on_server_exit = original_hook

    assert.is_nil(lsp.attached.ty.exit)
  end)

  it('refuses to attach when provisioning fails', function()
    -- no binary in the cache, and the stubbed curl answers with nothing
    stub_system()
    stub_lsp()

    assert.is_false(lsp.attach(cfg(), APP, ROOT, 'ty'))

    assert.same({}, calls.config)
    assert.same({}, calls.enable)
    assert.equals(vim.log.levels.ERROR, notifications[#notifications].level)
    assert.is_truthy(notifications[#notifications].msg:find('ty', 1, true))
  end)

  it('reports a failed download once', function()
    stub_system()
    stub_lsp()
    -- The release lookup answers; the download itself fails.
    local stubbed = vim.system
    vim.system = function(argv, ...)
      if argv[1] == 'curl' then
        -- The download, not the release lookup, which also names `-o`.
        local failed = vim.tbl_contains(argv, '-o') and not vim.tbl_contains(argv, '-I')
        local answer = argv[#argv]:match('%.sha256$') and string.rep('a', 64)
          or '302 https://github.com/astral-sh/ty/releases/tag/v0.0.79'
        return {
          wait = function()
            return {
              code = failed and 22 or 0,
              stdout = failed and '' or answer,
              stderr = failed and 'curl: (22) 404' or '',
            }
          end,
        }
      end
      return stubbed(argv, ...)
    end

    assert.is_false(lsp.attach(cfg(), APP, ROOT, 'ty'))

    local errors = vim.tbl_filter(function(n)
      return n.level == vim.log.levels.ERROR
    end, notifications)
    assert.equals(1, #errors, vim.inspect(errors))
    assert.is_truthy(errors[1].msg:find('download failed', 1, true))
  end)

  it('refuses an unsupported image platform before touching the network', function()
    stub_system()
    stub_lsp()
    local app = vim.tbl_extend('force', APP, { platform = 'linux/riscv64' })

    assert.is_false(lsp.attach(cfg(), app, ROOT, 'ty'))

    assert.same({}, calls.config)
    assert.is_truthy(notifications[#notifications].msg:find('linux/riscv64', 1, true))
    local curls = vim.tbl_filter(function(argv)
      return argv[1] == 'curl'
    end, calls.system)
    assert.same({}, curls)
  end)

  it('refuses an unknown server without touching docker', function()
    stub_system()
    stub_lsp()

    assert.is_false(lsp.attach(cfg(), APP, ROOT, 'sourcekit'))

    assert.same({}, calls.system)
    assert.same({}, calls.config)
  end)

  it('stops a client whose cmd no longer matches', function()
    place_binary()
    stub_system()

    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = 'python'
    stub_lsp({ fake_client(7, { 'docker', 'run', 'stale' }) })

    lsp.attach(cfg(), APP, ROOT, 'ty')

    -- The attach that follows on the buffer: 're-triggering attach' below.
    assert.same({ 7 }, calls.stop)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  describe('re-triggering attach on open buffers', function()
    -- Neovim's own group for the `FileType` that starts enabled configs, and
    -- one standing for everything else on that event: ftplugins, syntax,
    -- treesitter, the user's autocmds. Both on this test's buffer only: a
    -- Python buffer another test left open would be counted too.
    local enable_group, other_group, counts, buf

    before_each(function()
      place_binary()
      stub_system()
      stub_lsp()
      buf = vim.api.nvim_create_buf(false, true)
      vim.bo[buf].filetype = 'python'

      counts = { enable = 0, other = 0 }
      -- Replaces Neovim's own, if an earlier test made it: its callback would
      -- run against the stubbed `vim.lsp`.
      enable_group = vim.api.nvim_create_augroup('nvim.lsp.enable', { clear = true })
      vim.api.nvim_create_autocmd('FileType', {
        group = enable_group,
        buffer = buf,
        callback = function()
          counts.enable = counts.enable + 1
        end,
      })
      other_group = vim.api.nvim_create_augroup('rift_test_ftplugin', { clear = true })
      vim.api.nvim_create_autocmd('FileType', {
        group = other_group,
        buffer = buf,
        callback = function()
          counts.other = counts.other + 1
        end,
      })
    end)

    after_each(function()
      pcall(vim.api.nvim_del_augroup_by_id, enable_group)
      pcall(vim.api.nvim_del_augroup_by_id, other_group)
      vim.api.nvim_buf_delete(buf, { force = true })
    end)

    it("runs only Neovim's LSP attach, not every FileType autocmd", function()
      -- The whole event re-ran ftplugins, syntax and treesitter on every
      -- open buffer, once per server: 85 ms at 41 buffers, measured.
      lsp.attach(cfg(), APP, ROOT, 'ty')

      assert.equals(1, counts.enable)
      assert.equals(0, counts.other)
    end)

    it('keeps the options the user set on the buffer', function()
      -- A re-run ftplugin sets them back to the filetype's defaults.
      vim.api.nvim_create_autocmd('FileType', {
        group = other_group,
        buffer = buf,
        callback = function(args)
          vim.bo[args.buf].shiftwidth = 4
        end,
      })
      vim.bo[buf].shiftwidth = 2

      lsp.attach(cfg(), APP, ROOT, 'ty')

      assert.equals(2, vim.bo[buf].shiftwidth)
    end)

    it("does not apply the buffer's modeline again", function()
      -- `nvim_exec_autocmds` applies it after the event by default, which
      -- sets back what `:setlocal` changed as surely as an ftplugin does.
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'x = 1', '# vim: shiftwidth=8' })
      vim.bo[buf].modeline = true
      -- Neovim applies a modeline to the current buffer only.
      local previous = vim.api.nvim_get_current_buf()
      vim.api.nvim_set_current_buf(buf)
      vim.bo[buf].shiftwidth = 2

      lsp.attach(cfg(), APP, ROOT, 'ty')
      vim.api.nvim_set_current_buf(previous)

      assert.equals(2, vim.bo[buf].shiftwidth)
    end)

    it('falls back to the whole event when Neovim has no such group', function()
      -- The group name is Neovim's, not documented: if it is ever renamed,
      -- rift still attaches, as it did before.
      vim.api.nvim_del_augroup_by_id(enable_group)

      lsp.attach(cfg(), APP, ROOT, 'ty')

      assert.equals(1, counts.other)
    end)

    it('touches no buffer of another filetype', function()
      -- One with no ftplugin, so setting it runs nothing of Neovim's.
      vim.bo[buf].filetype = 'rifttest'
      -- Setting it fired `FileType` itself.
      counts = { enable = 0, other = 0 }

      lsp.attach(cfg(), APP, ROOT, 'ty')

      assert.equals(0, counts.enable)
      assert.equals(0, counts.other)
    end)
  end)

  it('leaves a client alone when its cmd still matches', function()
    place_binary()
    stub_system()

    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = 'python'

    stub_lsp()
    lsp.attach(cfg(), APP, ROOT, 'ty')
    local first = lsp.attached.ty

    -- Attached again with its client still up, as connect does after a
    -- later `vim.lsp.config` write took rift's config: the running
    -- container's name is kept, so the cmd is the same and the client stays.
    stub_lsp({ fake_client(7, first.cmd) })
    lsp.attach(cfg(), APP, ROOT, 'ty')

    assert.same({}, calls.stop)
    assert.equals(first.container, lsp.attached.ty.container)
    assert.same(first.cmd, lsp.attached.ty.cmd)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it('names the container afresh once the old client is gone', function()
    place_binary()
    stub_system()
    stub_lsp()

    lsp.attach(cfg(), APP, ROOT, 'ty')
    local first = lsp.attached.ty.container
    lsp.attach(cfg(), APP, ROOT, 'ty')

    -- The old container may still be on its way out: a second one of the
    -- same name would fail to start.
    assert.are_not.equal(first, lsp.attached.ty.container)
  end)

  it('stops a host client that is still starting and on no buffer yet', function()
    -- The startup race. Neovim was opened on a Python file, the user's config
    -- started `ty server` on its `FileType`, and rift connected before
    -- `initialize` returned. That client is on no buffer yet, so a
    -- buffer-scoped query never saw it and the `FileType` rift fires reused it.
    place_binary()
    stub_system()
    stub_lsp({ fake_client(7, { 'ty', 'server' }, { initialized = false }) })

    lsp.attach(cfg(), APP, ROOT, 'ty')

    assert.same({ 7 }, calls.stop)
  end)

  it("replaces a client that was not rift's without a notification", function()
    place_binary()
    stub_system()
    stub_lsp({ fake_client(7, { 'ty', 'server' }) })

    lsp.attach(cfg(), APP, ROOT, 'ty')

    local said = vim.tbl_filter(function(n)
      return n.msg:find("not running in rift's container", 1, true) ~= nil
    end, notifications)
    -- Routine on every startup where the host server beat rift to a buffer:
    -- the logfile has it, a popup would not help.
    assert.equals(0, #said)
  end)

  it('keeps quiet about a stale client of its own', function()
    place_binary()
    stub_system()
    stub_lsp({ fake_client(7, { 'docker', 'run', 'stale' }) })

    lsp.attach(cfg(), APP, ROOT, 'ty')

    assert.same({ 7 }, calls.stop)
    assert.same({}, notifications)
  end)

  it('does not report the exit of the stale client it replaced', function()
    place_binary()
    stub_system()
    stub_lsp({ fake_client(7, { 'docker', 'run', 'stale' }) })

    lsp.attach(cfg(), APP, ROOT, 'ty')
    vim.notify(
      'Client ty quit with exit code 143 and signal 0. Check log for errors: /tmp/lsp.log',
      vim.log.levels.WARN
    )

    assert.same({ 7 }, calls.stop)
    assert.same({}, notifications)
  end)

  it('does not stop a client that is already stopping', function()
    -- A second stop sends a second `shutdown`, which the server answers with
    -- "Shutdown already requested" on the user's screen.
    place_binary()
    stub_system()
    stub_lsp({ fake_client(7, { 'ty', 'server' }, { stopped = true }) })

    lsp.attach(cfg(), APP, ROOT, 'ty')

    assert.same({}, calls.stop)
  end)

  describe('is_running()', function()
    local RIFT_CMD = { 'docker', 'run', '--rm', '-i', 'rift' }

    before_each(function()
      lsp.attached =
        { ty = { cfg = cfg(), root = ROOT, container = 'rift-proj-ty-1', cmd = RIFT_CMD } }
    end)

    it("counts rift's client", function()
      stub_lsp({ fake_client(1, RIFT_CMD) })
      assert.is_true(lsp.is_running('ty'))
    end)

    it('does not count a host client of the same name', function()
      -- Counting any client by name is what let `:RiftConnect` skip a server
      -- whose buffer was being answered by the host `ty`.
      stub_lsp({ fake_client(1, { 'ty', 'server' }) })
      assert.is_false(lsp.is_running('ty'))
    end)

    it('does not count a client on its way out', function()
      stub_lsp({ fake_client(1, RIFT_CMD, { stopped = true }) })
      assert.is_false(lsp.is_running('ty'))
    end)
  end)

  describe('owns_config()', function()
    -- Against the real `vim.lsp.config`, under a name no other spec uses: the
    -- point is how Neovim's own writes behave.
    local NAME = 'rift_spec_owned'
    local RIFT_CMD = { 'docker', 'run', '--rm', '-i', 'rift' }

    before_each(function()
      vim.lsp.config[NAME] = { cmd = RIFT_CMD }
      lsp.attached = { [NAME] = { cfg = cfg(), root = ROOT, container = 'c', cmd = RIFT_CMD } }
    end)

    it('holds across a later write that leaves cmd alone', function()
      vim.lsp.config(NAME, { settings = { x = 1 } })
      assert.is_true((lsp.owns_config(NAME)))
    end)

    it('fails after a later assignment, and names what replaced it', function()
      vim.lsp.config[NAME] = { cmd = { 'ty', 'server' }, settings = {} }

      local owned, registered = lsp.owns_config(NAME)

      assert.is_false(owned)
      assert.same({ 'ty', 'server' }, registered)
    end)

    it('fails after a later call that passes a cmd', function()
      vim.lsp.config(NAME, { cmd = { 'ty', 'server' } })
      assert.is_false((lsp.owns_config(NAME)))
    end)

    it('is false for a server rift never attached', function()
      lsp.attached = {}
      assert.is_false((lsp.owns_config(NAME)))
    end)
  end)

  describe('file watcher registrations', function()
    --- Attach, then hand `registrations` to the handler rift installed and
    --- return what it passed on to Neovim.
    ---@param registrations table[]
    ---@return table[]
    local function through_handler(registrations)
      place_binary()
      stub_system()
      stub_lsp()
      lsp.attach(cfg(), APP, ROOT, 'ty')

      local seen
      local original = vim.lsp.handlers['client/registerCapability']
      vim.lsp.handlers['client/registerCapability'] = function(_, result)
        seen = result.registrations
      end

      calls.config[1].conf.handlers['client/registerCapability'](
        nil,
        { registrations = registrations },
        { client_id = 1 }
      )

      vim.lsp.handlers['client/registerCapability'] = original
      return seen
    end

    local function watch_reg(watchers)
      return {
        id = 'w1',
        method = 'workspace/didChangeWatchedFiles',
        registerOptions = { watchers = watchers },
      }
    end

    local function based(dir)
      return { globPattern = { baseUri = vim.uri_from_fname(dir), pattern = '**' }, kind = 7 }
    end

    it('drops watchers on container-only paths the host cannot open', function()
      local kept = through_handler({
        watch_reg({ based(ROOT), based('/usr/local/lib/python3.11/site-packages') }),
      })

      assert.equals(1, #kept)
      local watchers = kept[1].registerOptions.watchers
      assert.equals(1, #watchers)
      assert.equals(vim.uri_from_fname(ROOT), watchers[1].globPattern.baseUri)
    end)

    it('keeps a watcher on a subdirectory of the project', function()
      local kept = through_handler({ watch_reg({ based(ROOT .. '/src') }) })
      assert.equals(1, #kept[1].registerOptions.watchers)
    end)

    it('is not fooled by a sibling directory sharing a prefix', function()
      local kept = through_handler({ watch_reg({ based(ROOT .. '2') }) })
      assert.same({}, kept)
    end)

    it('keeps a bare pattern, which is relative to the workspace', function()
      local kept = through_handler({ watch_reg({ { globPattern = '**/*.py', kind = 7 } }) })
      assert.equals(1, #kept[1].registerOptions.watchers)
    end)

    it('drops a registration whose watchers were all container-only', function()
      local kept = through_handler({ watch_reg({ based('/usr/local/lib') }) })
      assert.same({}, kept)
    end)

    --- The other half of `RelativePattern.baseUri`, which the protocol types
    --- as `WorkspaceFolder | URI`. biome sends this form.
    local function folder_based(dir)
      return {
        globPattern = {
          baseUri = { uri = vim.uri_from_fname(dir), name = dir },
          pattern = '**',
        },
        kind = 7,
      }
    end

    it('reads a baseUri sent as a WorkspaceFolder, not just as a URI', function()
      -- Reading only the string form threw out of the handler, which cost
      -- the server its whole registration -- file watching included.
      local kept = through_handler({
        watch_reg({ folder_based(ROOT), folder_based('/usr/local/lib') }),
      })

      assert.equals(1, #kept)
      local watchers = kept[1].registerOptions.watchers
      assert.equals(1, #watchers)
      assert.equals(vim.uri_from_fname(ROOT), watchers[1].globPattern.baseUri.uri)
    end)

    it('keeps a watcher whose base it cannot parse, rather than throwing', function()
      -- Failing open costs a noisy watcher; throwing costs the registration.
      for _, pattern in ipairs({
        { baseUri = 'not a uri at all', pattern = '**' },
        { baseUri = 42, pattern = '**' },
        { baseUri = { name = 'no uri field' }, pattern = '**' },
        { pattern = '**' },
      }) do
        local kept = through_handler({ watch_reg({ { globPattern = pattern, kind = 7 } }) })
        assert.equals(
          1,
          #kept[1].registerOptions.watchers,
          'dropped a watcher for ' .. vim.inspect(pattern)
        )
      end
    end)

    it('passes every other registration through untouched', function()
      local diagnostic = { id = 'd1', method = 'textDocument/diagnostic', registerOptions = {} }
      local kept = through_handler({ diagnostic, watch_reg({ based('/usr/local/lib') }) })
      assert.same({ diagnostic }, kept)
    end)
  end)

  describe('detach()', function()
    it('disables the server, stops its clients and verifies the container is gone', function()
      place_binary()
      stub_system()
      stub_lsp()
      lsp.attach(cfg(), APP, ROOT, 'ty')
      local container = lsp.attached.ty.container

      stub_lsp({ fake_client(7, {}) })
      lsp.detach('ty')

      assert.same({ name = 'ty', enable = false }, calls.enable[#calls.enable])
      assert.same({ 7 }, calls.stop)
      assert.is_nil(lsp.attached.ty)

      local ps = vim.tbl_filter(function(argv)
        return argv[2] == 'ps'
      end, calls.system)
      assert.is_true(#ps > 0)
      assert.is_true(vim.tbl_contains(ps[1], 'name=^' .. container .. '$'))
      assert.equals(0, #rift_notifications())
    end)

    describe('a client that is still initializing', function()
      -- Neovim hides it from the default client query, and stopping it before
      -- `initialize` returns terminates it outright: the `docker run` client
      -- can die before it has attached, and the container is left running
      -- with nobody to close its stdin.
      local original_timeout

      before_each(function()
        original_timeout = lsp.starting_timeout
        lsp.starting_timeout = function()
          return 60
        end
      end)

      after_each(function()
        lsp.starting_timeout = original_timeout
      end)

      --- A client that stays uninitialized until `initialized_after` ms, and
      --- records whether it had finished when it was stopped.
      local function starting_client(id, initialized_after)
        local client = fake_client(id, {}, { initialized = false })
        if initialized_after then
          vim.defer_fn(function()
            client.initialized = true
          end, initialized_after)
        end
        client.stop = function(self)
          calls.stop[#calls.stop + 1] = self.id
          calls.initialized_at_stop = self.initialized
        end
        return client
      end

      it('is stopped, though Neovim hides it by default', function()
        place_binary()
        stub_system()
        stub_lsp()
        lsp.attach(cfg(), APP, ROOT, 'ty')

        stub_lsp({ starting_client(7) })
        lsp.detach('ty')

        assert.same({ 7 }, calls.stop)
      end)

      it('is given the time to finish, and then shut down properly', function()
        place_binary()
        stub_system()
        stub_lsp()
        lsp.attach(cfg(), APP, ROOT, 'ty')
        lsp.starting_timeout = function()
          return 2000
        end

        stub_lsp({ starting_client(7, 80) })
        local started = vim.uv.hrtime()
        lsp.detach('ty')

        assert.same({ 7 }, calls.stop)
        assert.is_true(calls.initialized_at_stop, 'it was stopped before it initialized')
        assert.is_true((vim.uv.hrtime() - started) / 1e6 < 1500, 'it waited out the whole timeout')
      end)

      it('is stopped anyway once it has taken too long', function()
        place_binary()
        stub_system()
        stub_lsp()
        lsp.attach(cfg(), APP, ROOT, 'ty')

        stub_lsp({ starting_client(7) })
        lsp.detach('ty')

        assert.same({ 7 }, calls.stop)
        assert.is_false(calls.initialized_at_stop)
      end)

      it('is not waited for when it is already stopped', function()
        place_binary()
        stub_system()
        stub_lsp()
        lsp.attach(cfg(), APP, ROOT, 'ty')
        lsp.starting_timeout = function()
          return 5000
        end

        local client = fake_client(7, {}, { initialized = false, stopped = true })
        stub_lsp({ client })
        local started = vim.uv.hrtime()
        lsp.detach('ty')

        assert.is_true((vim.uv.hrtime() - started) / 1e6 < 2500)
      end)
    end)

    it('does not let Neovim report the exit of a client it stopped as a failure', function()
      -- A server asked to stop can still end with a non-zero status (tsc
      -- answers a clean `exit` with 1), and Neovim warns about any of them.
      place_binary()
      stub_system()
      stub_lsp()
      lsp.attach(cfg(), APP, ROOT, 'ty')

      stub_lsp({ fake_client(7, {}) })
      lsp.detach('ty')
      vim.notify(
        'Client ty quit with exit code 143 and signal 0. Check log for errors: /tmp/lsp.log',
        vim.log.levels.WARN
      )

      assert.same({}, notifications)
    end)

    it('still reports an exit it did not ask for', function()
      place_binary()
      stub_system()
      stub_lsp()
      lsp.attach(cfg(), APP, ROOT, 'ty')

      stub_lsp({ fake_client(7, {}) })
      lsp.detach('ty')
      vim.notify(
        'Client ty quit with exit code 143 and signal 0. Check log for errors: /tmp/lsp.log',
        vim.log.levels.WARN
      ) -- the client it stopped
      vim.notify(
        'Client ty quit with exit code 143 and signal 0. Check log for errors: /tmp/lsp.log',
        vim.log.levels.WARN
      ) -- a second one: a crash

      assert.equals(1, #notifications)
      assert.is_truthy(notifications[1].msg:find('quit with exit code 143', 1, true))
    end)

    it('expects one exit per client it stops', function()
      place_binary()
      stub_system()
      stub_lsp()
      lsp.attach(cfg(), APP, ROOT, 'ty')

      stub_lsp({ fake_client(7, {}), fake_client(8, {}) })
      lsp.detach('ty')
      for _ = 1, 3 do
        vim.notify(
          'Client ty quit with exit code 143 and signal 0. Check log for errors: /tmp/lsp.log',
          vim.log.levels.WARN
        )
      end

      assert.equals(1, #notifications)
    end)

    it('expects nothing for a server with no client to stop', function()
      stub_system()
      stub_lsp()

      lsp.detach('ty')
      vim.notify(
        'Client ty quit with exit code 143 and signal 0. Check log for errors: /tmp/lsp.log',
        vim.log.levels.WARN
      )

      assert.equals(1, #notifications)
    end)

    it('warns and force-removes a container that survived the client', function()
      place_binary()
      stub_system('c0ffee\n')
      stub_lsp()
      lsp.attach(cfg(), APP, ROOT, 'ty')
      local container = lsp.attached.ty.container

      lsp.detach('ty')

      local removed = vim.tbl_filter(function(argv)
        return argv[2] == 'rm'
      end, calls.system)
      assert.same({ 'docker', 'rm', '-f', container }, removed[1])
      local warned = rift_notifications()
      assert.equals(1, #warned, 'expected one rift notification: ' .. vim.inspect(warned))
      assert.equals(vim.log.levels.WARN, warned[1].level)
      assert.is_truthy(warned[1].msg:find('stdin EOF', 1, true))
    end)

    it('guards the server while attached, and stops guarding it on detach', function()
      place_binary()
      stub_system()
      stub_lsp()

      lsp.attach(cfg(), APP, ROOT, 'ty')
      assert.is_true(guard.guards('ty'))

      lsp.detach('ty')
      assert.is_false(guard.guards('ty'))
    end)

    it('is safe for a server that was never attached', function()
      stub_system()
      stub_lsp()

      lsp.detach('ty')

      assert.same({ name = 'ty', enable = false }, calls.enable[1])
      assert.same({}, calls.system)
    end)
  end)
end)
