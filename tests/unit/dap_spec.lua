--- `rift.dap` and the debug adapters: which configurations are taken over,
--- and what each one turns into for the container.
local adapters = require('rift.adapters.dap')
local config_file = require('rift.config')
local dap = require('rift.dap')
local languages = require('rift.languages')
local log = require('rift.log')
local provision = require('rift.provision')
local run = require('rift.run')
local session = require('rift.session')
local usage = require('rift.usage')
local H = require('tests.helpers')

local ROOT = '/Users/me/proj'
local BIND = { type = 'bind', source = ROOT, destination = '/app', rw = true }

local function app(over)
  return vim.tbl_extend('force', {
    id = string.rep('3f', 32),
    name = 'app-1',
    image = 'sha256:' .. string.rep('a', 64),
    running = true,
    user = '',
    env = {},
    workdir = '/app',
    mounts = {},
    platform = 'linux/amd64',
  }, over or {})
end

--- A stand-in for the nvim-dap module: what `hook` touches of it.
local function fake_dap(sessions)
  local fake = { adapters = {}, seen = {} }
  fake.listeners = {
    on_config = {
      ['dap.expand_variable'] = function(config)
        fake.seen[#fake.seen + 1] = config
        return config
      end,
    },
    after = { initialize = {} },
  }
  fake.sessions = function()
    return sessions or {}
  end
  return fake
end

describe('debugpy', function()
  local debugpy = adapters.get('debugpy')

  local function prepared(config, copied)
    local ctx = {
      root = ROOT,
      remote_root = '/app',
      project_mount = not copied and BIND or nil,
      info = { interpreter = 'python3' },
    }
    local copy = vim.deepcopy(config)
    debugpy.prepare(ctx, copy)
    return copy
  end

  it('runs at the path the app has the project mounted at', function()
    local config = prepared({
      program = ROOT .. '/main.py',
      cwd = ROOT,
      args = { ROOT .. '/tests/test_a.py::test_b', '-q', ROOT .. '-other', 3 },
      env = { PYTHONPATH = ROOT .. '/src:/lib', DEBUG = '1' },
    })
    assert.equals('/app/main.py', config.program)
    assert.equals('/app', config.cwd)
    assert.same({ '/app/tests/test_a.py::test_b', '-q', ROOT .. '-other', 3 }, config.args)
    assert.same({ PYTHONPATH = '/app/src:/lib', DEBUG = '1' }, config.env)
    assert.same({ { localRoot = ROOT, remoteRoot = '/app' } }, config.pathMappings)
  end)

  it('runs at the host path when the image only has a copy', function()
    local config = prepared({ program = ROOT .. '/main.py' }, true)
    assert.equals(ROOT .. '/main.py', config.program)
    assert.is_nil(config.pathMappings)
  end)

  it("keeps the developer's own path mappings", function()
    local mine = { { localRoot = ROOT .. '/x', remoteRoot = '/x' } }
    assert.same(mine, prepared({ pathMappings = mine }).pathMappings)
  end)

  it("uses the image's interpreter, not the one the configuration names", function()
    local config = prepared({ pythonPath = '/usr/bin/python3', python = '/opt/homebrew/python' })
    assert.is_nil(config.pythonPath)
    assert.same({ 'python3' }, config.python)
  end)

  it('refuses attach, and an image without Python', function()
    local info = { interpreter = 'python3' }
    assert.is_nil(debugpy.check({ config = { request = 'launch' }, info = info }))
    assert.is_truthy(debugpy.check({ config = { request = 'attach' }, info = info }):find('launch'))
    assert.is_truthy(
      debugpy.check({ config = { request = 'launch' }, info = {} }):find('no Python')
    )
  end)
end)

describe('rift.dap', function()
  local saved, buf
  local bound

  before_each(function()
    saved = {
      { session, 'current', session.current },
      { session, 'busy', session.busy },
      { languages, 'introspect', languages.introspect },
      { provision, 'ensure', provision.ensure },
      { usage, 'record', usage.record },
      { log, 'error', log.error },
      { config_file, 'root', config_file.root },
      { config_file, 'path', config_file.path },
      { config_file, 'load', config_file.load },
      { package.loaded, 'dap', package.loaded.dap },
    }
    bound = { cfg = H.cfg(), app = app({ mounts = { BIND } }), root = ROOT }
    session.current = function()
      return bound
    end
    session.busy = function()
      return false
    end
    dap.wrapped = nil
    buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_name(buf, ROOT .. '/main.py')
  end)

  after_each(function()
    for _, entry in ipairs(saved) do
      entry[1][entry[2]] = entry[3]
    end
    package.loaded.dap = saved[#saved][3]
    dap.wrapped = nil
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  describe('retarget()', function()
    it('points a copy at the container, never the configuration itself', function()
      local config = { type = 'python', request = 'launch', program = '${file}' }
      assert.equals('rift.debugpy', dap.retarget(config).type)
      assert.equals('python', config.type)
    end)

    it('leaves alone what is not about the bound project', function()
      local outside = { type = 'python', program = '/tmp/x.py' }
      assert.equals(outside, dap.retarget(outside))
      local unknown = { type = 'bashdb' }
      assert.equals(unknown, dap.retarget(unknown))

      vim.api.nvim_buf_set_name(buf, '/tmp/x.py')
      local file = { type = 'python', program = '${file}' }
      assert.equals(file, dap.retarget(file))
      local inside = { type = 'python', program = ROOT .. '/a.py' }
      assert.equals('rift.debugpy', dap.retarget(inside).type)

      bound = nil
      assert.equals(inside, dap.retarget(inside))
    end)

    it("counts a dependency's file as the project's", function()
      vim.api.nvim_buf_set_name(buf, '/usr/lib/python3/site-packages/a.py')
      vim.b[buf].rift_remote = { container = 'x', path = 'y' }
      assert.equals('rift.debugpy', dap.retarget({ type = 'python', program = '${file}' }).type)
    end)

    it('takes over while rift is still connecting', function()
      bound = nil
      session.busy = function()
        return true
      end
      local dir = H.scratch()
      vim.fn.writefile({ '{}' }, dir .. '/.rift.json')
      config_file.root = function()
        return dir
      end
      local config = { type = 'python', program = dir .. '/a.py' }
      assert.equals('rift.debugpy', dap.retarget(config).type)
      vim.fn.delete(dir, 'rf')
    end)

    it('follows the aliases of .rift.json', function()
      bound.cfg = H.cfg({ adapters = { dap = { aliases = { python = false, mine = 'debugpy' } } } })
      local python = { type = 'python' }
      assert.equals(python, dap.retarget(python))
      assert.equals('rift.debugpy', dap.retarget({ type = 'mine' }).type)
      assert.equals('rift.debugpy', dap.retarget({ type = 'debugpy' }).type)
    end)

    it("drops a picker that would list the host's processes", function()
      local config = { type = 'python', request = 'attach', processId = function() end }
      assert.is_nil(dap.retarget(config).processId)
    end)
  end)

  describe('hook()', function()
    it('retargets before nvim-dap expands, once however often it is called', function()
      local fake = fake_dap()
      dap.hook(fake)
      dap.hook(fake)
      fake.listeners.on_config['dap.expand_variable']({ type = 'python' })
      assert.equals(1, #fake.seen)
      assert.equals('rift.debugpy', fake.seen[1].type)
      assert.is_function(fake.adapters['rift.debugpy'])
    end)

    it('waits for nvim-dap to be loaded', function()
      local before = #package.loaders
      package.loaded.dap = nil
      package.preload.dap = function()
        return fake_dap()
      end
      dap.setup()
      dap.setup()
      assert.is_function(require('dap').adapters['rift.debugpy'])
      assert.equals(before, #package.loaders)
      package.preload.dap = nil
    end)
  end)

  describe('the adapter', function()
    local errors

    --- Start a session; its adapter, or nil when rift refused.
    local function start(config)
      local fake, got = fake_dap(), nil
      dap.hook(fake)
      fake.adapters['rift.debugpy'](function(adapter)
        got = adapter
      end, config)
      vim.wait(2000, function()
        return got ~= nil or #errors > 0
      end, 5)
      return got
    end

    before_each(function()
      errors = {}
      log.error = function(msg)
        errors[#errors + 1] = msg
      end
      languages.introspect = function()
        return { env = {}, info = { interpreter = 'python3', version = '3.12.1' } }
      end
      provision.ensure = function()
        return '/opt/rift/lib/python/debugpy/debugpy'
      end
      usage.record = function() end
    end)

    it('is a docker run of its own that speaks over stdio', function()
      local got = start({ type = 'rift.debugpy', request = 'launch' })
      assert.equals('executable', got.type)
      assert.equals('docker', got.command)
      assert.equals('python3', H.entrypoint(got.args))
      assert.equals('/opt/rift/lib/python/debugpy/debugpy/adapter', got.args[#got.args])
      assert.is_true(vim.list_contains(got.args, 'rift.kind=dap'))
      assert.is_true(vim.list_contains(got.args, '-i'))
      assert.is_false(vim.list_contains(got.args, '-p'))
      assert.is_false(vim.list_contains(got.args, '--pid'))
      assert.equals(run.name_of(got.args), got.rift.container)
    end)

    it('rewrites a copy of the configuration for the container', function()
      local config = { type = 'rift.debugpy', request = 'launch', program = ROOT .. '/a.py' }
      local sent
      start(config).enrich_config(config, function(c)
        sent = c
      end)
      assert.equals('debugpy', sent.type)
      assert.equals('/app/a.py', sent.program)
      assert.equals('/app', sent.cwd)
      assert.equals(ROOT .. '/a.py', config.program)
    end)

    it('is installed at the version .rift.json names, for this Python', function()
      bound.cfg =
        H.cfg({ adapters = { dap = { overrides = { debugpy = { version = '1.8.14' } } } } })
      local opts
      provision.ensure = function(_, _, _, o)
        opts = o
        return '/opt/rift/x'
      end
      start({ request = 'launch' })
      assert.equals('1.8.14', opts.version)
      assert.equals('3.12.1', opts.language_version)
    end)

    it('says why it does not start', function()
      assert.is_nil(start({ request = 'attach' }))
      assert.is_truthy(errors[1]:find('cannot debug: attaching', 1, true))

      errors, bound = {}, nil
      assert.is_nil(start({ request = 'launch' }))
      assert.is_truthy(errors[1]:find(':RiftConnect', 1, true))

      errors = {}
      bound = { cfg = H.cfg(), app = app(), root = ROOT }
      provision.ensure = function()
        return nil, 'rift: no network'
      end
      assert.is_nil(start({ request = 'launch' }))
      assert.equals('rift: cannot debug: no network', errors[1])
    end)
  end)

  it('runs a terminal program in the debug container', function()
    local fake = fake_dap()
    dap.hook(fake)
    local asked, answered
    local s = {
      adapter = { rift = { container = 'c1', docker = 'docker', docker_args = { '-H', 'x' } } },
      handlers = {
        reverse_requests = {
          runInTerminal = function(self, request)
            asked = request.arguments
            self:response(request, { success = true, body = { processId = 99 } })
          end,
        },
      },
      response = function(_, _, payload)
        answered = payload
      end,
    }
    fake.listeners.after.initialize.rift(s)
    s.handlers.reverse_requests.runInTerminal(s, {
      arguments = { args = { 'python3', 'a.py' }, cwd = '/app', env = { A = '1' } },
    })
    assert.same(
      { 'docker', '-H', 'x', 'exec', '-it', '-w', '/app', '-e', 'A=1', 'c1', 'python3', 'a.py' },
      asked.args
    )
    assert.is_nil(asked.cwd)
    assert.is_nil(answered.body.processId)
  end)

  it("ends its own sessions and not the host's", function()
    local ended = {}
    local function one(name, rift)
      return {
        adapter = { rift = rift },
        disconnect = function(_, opts)
          ended[name] = opts
        end,
      }
    end
    package.loaded.dap = fake_dap({ one('ours', {}), one('host', nil) })
    dap.terminate_all()
    assert.same({ ours = { terminateDebuggee = true } }, ended)
  end)

  it('finds the project in a bind mount, else in the working directory', function()
    assert.equals('/app', dap.remote_root(app({ mounts = { BIND } }), ROOT))
    assert.equals('/app/api', dap.remote_root(app({ mounts = { BIND } }), ROOT .. '/api'))
    assert.equals('/srv', dap.remote_root(app({ workdir = '/srv' }), ROOT))
    assert.equals(ROOT, dap.remote_root(app({ workdir = '' }), ROOT))
  end)
end)
