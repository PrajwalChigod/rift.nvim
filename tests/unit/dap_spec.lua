--- `rift.dap` and the debug adapters: which configurations are taken over,
--- and what each one turns into for the container.
local adapters = require('rift.adapters.dap')
local dap = require('rift.dap')
local provision = require('rift.provision')
local python_package = require('rift.provision.python_package')
local run = require('rift.run')
local session = require('rift.session')
local H = require('tests.helpers')

local ROOT = '/Users/me/proj'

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

local BIND = { type = 'bind', source = ROOT, destination = '/app', rw = true }

--- `config` after `name`'s `prepare`.
---@param name string
---@param config table
---@param over table?
---@return table
local function prepared(name, config, over)
  local ctx = vim.tbl_extend('force', {
    app = app(),
    root = ROOT,
    remote_root = '/app',
    config = config,
    info = {},
    state = '/opt/rift-state/dap/x',
  }, over or {})
  local copy = vim.deepcopy(config)
  adapters.get(name).prepare(ctx, copy)
  return copy
end

describe('dap adapters', function()
  it('stand in for the types configurations use', function()
    local want = {
      python = 'debugpy',
      debugpy = 'debugpy',
      go = 'delve',
      delve = 'delve',
      ['pwa-node'] = 'js_debug',
      codelldb = 'codelldb',
      gdb = 'gdb',
    }
    for kind, name in pairs(want) do
      assert.equals(name, adapters.for_type(kind).name)
    end
    assert.is_nil(adapters.for_type('bashdb'))
    assert.is_nil(adapters.for_type(nil))
  end)

  it('debugpy runs at the app path when the project is mounted there', function()
    local config = prepared('debugpy', {
      request = 'launch',
      program = ROOT .. '/main.py',
      cwd = ROOT,
      args = { ROOT .. '/tests', '-q', ROOT .. '-other' },
      pythonPath = '/usr/bin/python3',
    }, { info = { interpreter = 'python3' }, project_mount = BIND })
    assert.equals('/app/main.py', config.program)
    assert.equals('/app', config.cwd)
    assert.same({ '/app/tests', '-q', ROOT .. '-other' }, config.args)
    assert.same({ { localRoot = ROOT, remoteRoot = '/app' } }, config.pathMappings)
    assert.is_nil(config.pythonPath)
    assert.same({ 'python3' }, config.python)
  end)

  it('debugpy runs at the host path when the image only has a copy', function()
    local config = prepared(
      'debugpy',
      { request = 'launch', program = ROOT .. '/main.py' },
      { info = { interpreter = 'python3' } }
    )
    assert.equals(ROOT .. '/main.py', config.program)
    assert.is_nil(config.pathMappings)
  end)

  it('debugpy attach keeps the path of a virtual environment in the image', function()
    local config = prepared(
      'debugpy',
      { request = 'attach', processId = 1 },
      { info = { interpreter = 'python', prefix = '/app/.venv' } }
    )
    assert.same({
      { localRoot = '/app/.venv', remoteRoot = '/app/.venv' },
      { localRoot = ROOT, remoteRoot = '/app' },
    }, config.pathMappings)
    assert.is_nil(config.processId)
  end)

  it('debugpy refuses to attach by pid before Python 3.14', function()
    local check = adapters.get('debugpy').check
    local config = { request = 'attach', processId = 1 }
    local old = check({ config = config, info = { interpreter = 'python', version = '3.12.16' } })
    assert.is_truthy(old:find('3.14', 1, true))
    assert.is_nil(check({ config = config, info = { interpreter = 'python', version = '3.14.2' } }))
  end)

  it('delve builds outside the project and refuses an image without Go', function()
    local config = prepared('delve', { request = 'launch', program = ROOT })
    assert.equals('/opt/rift-state/dap/x/__debug_bin', config.output)
    assert.equals('remote', config.outputMode)

    local check = adapters.get('delve').check
    assert.is_truthy(check({ config = { request = 'launch' }, info = {} }):find('build stage'))
    assert.is_nil(check({ config = { request = 'launch' }, info = { goroot = '/usr/local/go' } }))
    assert.is_nil(check({ config = { request = 'launch', mode = 'exec' }, info = {} }))
  end)

  it('js-debug attaches through the inspector SIGUSR1 opens', function()
    local config = prepared('js_debug', { request = 'attach', processId = 1 })
    assert.equals(9229, config.port)
    assert.equals('/app', config.remoteRoot)
    assert.is_nil(config.processId)

    local command = adapters.get('js_debug').command({
      config = { request = 'attach', processId = 7 },
      relay = '/r',
      server_bin = '/s',
      state = '/x',
    })
    assert.is_truthy(vim.list_contains(command.args, '7:USR1'))
    assert.is_true(command.share_pid)
  end)

  it('codelldb maps the build path back to the host', function()
    local config = prepared('codelldb', { request = 'attach', processId = 5 })
    assert.equals(5, config.pid)
    assert.same({ ['/app'] = ROOT }, config.sourceMap)
  end)
end)

describe('rift.dap', function()
  local current, busy, root
  before_each(function()
    current, busy, root = session.current, session.busy, require('rift.config').root
    require('rift.config').root = function()
      return ROOT
    end
  end)
  after_each(function()
    session.current, session.busy = current, busy
    require('rift.config').root = root
  end)

  local function bind(value)
    session.current = function()
      return value
    end
    session.busy = function()
      return false
    end
  end

  it('retargets a copy, never the configuration itself', function()
    bind({ app = app(), root = ROOT })
    local config = { type = 'python', request = 'launch', name = 'x' }
    assert.equals('rift.debugpy', dap.retarget(config).type)
    assert.equals('python', config.type)
  end)

  it('swaps a process picker for its own', function()
    bind({ app = app(), root = ROOT })
    local host = function() end
    local config = { type = 'pwa-node', request = 'attach', processId = host }
    assert.equals(dap.pick_process, dap.retarget(config).processId)
    assert.equals(host, config.processId)
  end)

  it('leaves everything else alone', function()
    bind({ app = app(), root = ROOT })
    local shell = { type = 'bashdb' }
    assert.equals(shell, dap.retarget(shell))
    local opted_out = { type = 'python', rift = false }
    assert.equals(opted_out, dap.retarget(opted_out))

    bind({ app = app(), root = '/Users/me/other' })
    local elsewhere = { type = 'python' }
    assert.equals(elsewhere, dap.retarget(elsewhere))

    bind(nil)
    assert.equals(elsewhere, dap.retarget(elsewhere))
  end)

  it('runs before nvim-dap expands the configuration', function()
    bind({ app = app(), root = ROOT })
    local seen
    local fake = {
      adapters = {},
      listeners = {
        on_config = {
          ['dap.expand_variable'] = function(config)
            seen = config.type
            return config
          end,
        },
        after = { initialize = {} },
      },
    }
    dap.wrapped = nil
    dap.hook(fake)
    dap.hook(fake)
    fake.listeners.on_config['dap.expand_variable']({ type = 'go' })
    assert.equals('rift.delve', seen)
    assert.is_function(fake.adapters['rift.js_debug'])
    dap.wrapped = nil
  end)

  it('finds the project in a bind mount, else in the working directory', function()
    assert.equals('/app', dap.remote_root(app({ mounts = { BIND } }), ROOT))
    assert.equals('/app/api', dap.remote_root(app({ mounts = { BIND } }), ROOT .. '/api'))
    assert.equals('/srv', dap.remote_root(app({ workdir = '/srv' }), ROOT))
    assert.equals(ROOT, dap.remote_root(app({ workdir = '' }), ROOT))
  end)
end)

describe('what debugging adds to the shared parts', function()
  local function argv(spec)
    return run.argv(
      H.cfg(),
      vim.tbl_extend('force', {
        app = app(),
        project = ROOT,
        entrypoint = 'x',
        name = 'n',
        bin_mount = '/b',
        server = 'dap-x',
        kind = 'dap',
      }, spec)
    )
  end

  it('joins the pid namespace with or without SYS_PTRACE', function()
    assert.is_true(vim.list_contains(argv({ share_pid = true }), 'SYS_PTRACE'))
    local plain = argv({ share_pid = 'plain' })
    assert.is_true(vim.list_contains(plain, '--pid'))
    assert.is_false(vim.list_contains(plain, 'SYS_PTRACE'))
  end)

  it('mounts a directory of the image at the project path', function()
    local dir = vim.fn.tempname()
    local args = argv({
      extra_mounts = { { image_path = '/app/node_modules', dst = dir .. '/node_modules' } },
    })
    local want = string.format(
      'type=image,source=%s,image-subpath=app/node_modules,target=%s/node_modules',
      app().image,
      dir
    )
    assert.is_true(vim.list_contains(args, want))
    assert.equals(1, vim.fn.isdirectory(dir .. '/node_modules'))
  end)

  it('takes a pure wheel only', function()
    local body = vim.json.encode({
      info = { version = '1.8.23' },
      urls = {
        {
          packagetype = 'bdist_wheel',
          filename = 'debugpy-1.8.23-cp314-cp314-manylinux.whl',
          url = 'u1',
          digests = { sha256 = 'a' },
        },
        {
          packagetype = 'bdist_wheel',
          filename = 'debugpy-1.8.23-py2.py3-none-any.whl',
          url = 'u2',
          digests = { sha256 = 'b' },
        },
      },
    })
    assert.equals('u2', python_package.parse(body).url)
    assert.is_nil(python_package.parse('{}'))
  end)

  it('checks a download against a checksum pinned in the descriptor', function()
    local desc = { checksum = { ['a.tar.gz'] = 'ff' } }
    assert.same({ sha256 = 'ff' }, provision.release_checksum(desc, 'https://x/a.tar.gz'))
    local sums, err = provision.release_checksum(desc, 'https://x/b.tar.gz')
    assert.is_nil(sums)
    assert.is_truthy(err)
  end)
end)
