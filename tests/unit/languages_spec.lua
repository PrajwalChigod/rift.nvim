local languages = require('rift.languages')
local run = require('rift.run')
local H = require('tests.helpers')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'myapp-app-1',
  image = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  image_ref = 'myapp:latest',
  running = true,
  user = '1000:1000',
  env = { 'PATH=/usr/local/bin:/usr/bin:/bin', 'PYTHONUNBUFFERED=1' },
  workdir = '/app',
  mounts = {},
  platform = 'linux/arm64',
}

local ROOT = '/Users/me/proj'

local PY_JSON = vim.json.encode({
  path = { '', '/usr/local/lib/python3.11', '/usr/local/lib/python3.11/site-packages' },
  prefix = '/usr/local',
  version = '3.11.4 (main, Jun  7 2023, 12:45:03) [GCC 12.2.0]',
})

local cfg = H.cfg

local function with_venv(path)
  local app = vim.deepcopy(APP)
  app.env = vim.list_extend(vim.deepcopy(APP.env), { 'VIRTUAL_ENV=' .. path })
  return app
end

local entrypoint = H.entrypoint

local stub_system = H.stub_system

describe('rift.languages', function()
  local cache, original_cache_dir, restore

  before_each(function()
    -- `resolve` memoises per container for the session, so each test has to
    -- start from an empty cache or it reads the previous test's answer.
    languages.forget()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
  end)

  after_each(function()
    if restore then
      restore()
      restore = nil
    end
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
  end)

  describe('get()', function()
    it('returns the module for a known language', function()
      local mod, err = languages.get('python')
      assert.is_nil(err)
      assert.is_function(mod.resolve)
    end)

    it('reports an unknown language without throwing', function()
      local mod, err = languages.get('cobol')
      assert.is_nil(mod)
      assert.is_truthy(err:find('no language module for `cobol`', 1, true))
    end)

    it('rejects a name that could escape the registry', function()
      for _, name in ipairs({ '../run', 'rift.run', '', 'py thon' }) do
        local mod, err = languages.get(name)
        assert.is_nil(mod)
        assert.is_truthy(err:find('invalid language name', 1, true))
      end
    end)
  end)

  describe('env()', function()
    it('reads a key from the app environment', function()
      assert.equals('1', languages.env(APP, 'PYTHONUNBUFFERED'))
    end)

    it('returns nil for a key the app does not set', function()
      assert.is_nil(languages.env(APP, 'VIRTUAL_ENV'))
    end)

    it('keeps the last value when a key repeats, as docker does', function()
      assert.equals('3', languages.env({ env = { 'A=1', 'B=2', 'A=3' } }, 'A'))
    end)

    it('reads an empty value', function()
      assert.equals('', languages.env({ env = { 'A=' } }, 'A'))
    end)
  end)

  describe('run.probe()', function()
    it('runs a one-shot tooling container built by run.argv', function()
      local calls
      calls, restore = stub_system({ { entrypoint = 'go', stdout = 'go1.23\n' } })

      local stdout, err = run.probe(cfg(), APP, ROOT, 'go', { 'version' })

      assert.is_nil(err)
      assert.equals('go1.23\n', stdout)
      assert.equals(1, #calls)

      local argv = calls[1].argv
      assert.same({ 'docker', 'run', '--rm', '-i', '--init' }, vim.list_slice(argv, 1, 5))
      assert.equals('go', entrypoint(argv))
      assert.same({ APP.image, 'version' }, vim.list_slice(argv, #argv - 1))
    end)

    it('mounts a bin dir for the image platform, creating it if need be', function()
      local calls
      calls, restore = stub_system({ { entrypoint = 'go' } })

      run.probe(cfg(), APP, ROOT, 'go', {})

      local mount = cache .. '/bin/linux-arm64'
      assert.is_true(vim.tbl_contains(calls[1].argv, mount .. ':/opt/rift:ro'))
      assert.equals(1, vim.fn.isdirectory(mount))
    end)

    it('bounds the probe with a timeout', function()
      local calls
      calls, restore = stub_system({ { entrypoint = 'go' } })

      run.probe(cfg(), APP, ROOT, 'go', { 'version' })
      assert.equals(10000, calls[1].opts.timeout)

      run.probe(cfg(), APP, ROOT, 'go', { 'version' }, { timeout = 500 })
      assert.equals(500, calls[2].opts.timeout)
    end)

    it('maps docker exit 127 to `missing` and 126 to `not-executable`', function()
      restore = select(
        2,
        stub_system({
          { entrypoint = 'gone', code = 127 },
          { entrypoint = 'noexec', code = 126 },
        })
      )

      local stdout, err = run.probe(cfg(), APP, ROOT, 'gone', {})
      assert.is_nil(stdout)
      assert.equals('missing', err)

      stdout, err = run.probe(cfg(), APP, ROOT, 'noexec', {})
      assert.is_nil(stdout)
      assert.equals('not-executable', err)
    end)

    it('returns stderr for any other non-zero exit', function()
      restore = select(2, stub_system({ { entrypoint = 'python3', code = 1, stderr = 'boom\n' } }))

      local stdout, err = run.probe(cfg(), APP, ROOT, 'python3', {})
      assert.is_nil(stdout)
      assert.equals('boom', err)
    end)

    it('names the exit code when a failing probe says nothing', function()
      restore = select(2, stub_system({ { entrypoint = 'python3', code = 3 } }))

      local _, err = run.probe(cfg(), APP, ROOT, 'python3', {})
      assert.equals('probe exited 3', err)
    end)

    it('accepts a caller-supplied bin mount', function()
      local calls
      calls, restore = stub_system({ { entrypoint = 'go' } })

      run.probe(cfg(), APP, ROOT, 'go', {}, { bin_mount = '/cache/bin/linux-amd64' })

      local argv = calls[1].argv
      assert.is_true(vim.tbl_contains(argv, '/cache/bin/linux-amd64:/opt/rift:ro'))
    end)
  end)

  describe('resolve()', function()
    it('fills in the defaults every adapter relies on', function()
      restore = select(2, stub_system({ { entrypoint = 'python3', stdout = PY_JSON } }))

      local resolved, err = languages.resolve(cfg(), APP, ROOT, 'python')

      assert.is_nil(err)
      assert.equals('python', resolved.language)
      assert.equals(ROOT, resolved.workdir)
      assert.same({}, resolved.env)
      assert.is_table(resolved.info)
    end)

    it('reports an unknown language instead of throwing', function()
      local resolved, err = languages.resolve(cfg(), APP, ROOT, 'cobol')
      assert.is_nil(resolved)
      assert.is_truthy(err:find('cobol', 1, true))
    end)
  end)

  describe('introspect()', function()
    it('adds what the toolchain reports to what resolve() knows', function()
      restore = select(2, stub_system({ { entrypoint = 'python3', stdout = PY_JSON } }))

      local resolved = languages.introspect(cfg(), APP, ROOT, 'python')

      assert.equals('python', resolved.language)
      assert.equals(ROOT, resolved.workdir)
      assert.equals('python3', resolved.info.interpreter)
    end)

    it('asks once per container, then answers from memory', function()
      local calls
      calls, restore = stub_system({ { entrypoint = 'python3', stdout = PY_JSON } })

      languages.introspect(cfg(), APP, ROOT, 'python')
      languages.introspect(cfg(), APP, ROOT, 'python')

      assert.equals(1, #calls)
    end)

    it('asks again after forget()', function()
      local calls
      calls, restore = stub_system({ { entrypoint = 'python3', stdout = PY_JSON } })

      languages.introspect(cfg(), APP, ROOT, 'python')
      languages.forget()
      languages.introspect(cfg(), APP, ROOT, 'python')

      assert.equals(2, #calls)
    end)

    it('is resolve() for a language with nothing to ask', function()
      local calls
      calls, restore = stub_system({})
      -- c's resolve creates clangd's index mountpoint, so it needs a real root.
      local root = vim.fs.joinpath(cache, 'proj')
      vim.fn.mkdir(root, 'p')

      local resolved = languages.introspect(cfg(), APP, root, 'c')

      assert.same({}, calls)
      assert.same(languages.resolve(cfg(), APP, root, 'c'), resolved)
    end)

    it('reports an unknown language instead of throwing', function()
      local resolved, err = languages.introspect(cfg(), APP, ROOT, 'cobol')
      assert.is_nil(resolved)
      assert.is_truthy(err:find('cobol', 1, true))
    end)
  end)

  describe('deliver()', function()
    it('hands resolved back unchanged for a language with nothing to deliver', function()
      local calls
      calls, restore = stub_system({})

      local root = vim.fs.joinpath(cache, 'proj')
      vim.fn.mkdir(root, 'p')

      local resolved = languages.resolve(cfg(), APP, root, 'c')
      local delivered = languages.deliver(cfg(), APP, root, 'c', vim.deepcopy(resolved))

      assert.same({}, calls)
      assert.same(resolved, delivered)
    end)
  end)

  describe('warnings()', function()
    it('is empty for a language that has nothing to say', function()
      restore = select(2, stub_system({ { entrypoint = 'python3', stdout = PY_JSON } }))

      assert.same({}, languages.warnings(cfg(), APP, ROOT, 'python'))
    end)

    it('is empty for an unknown language', function()
      assert.same({}, languages.warnings(cfg(), APP, ROOT, 'cobol'))
    end)
  end)
end)

describe('rift.languages.python', function()
  local cache, original_cache_dir, restore, notifications, original_notify

  before_each(function()
    languages.forget()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end

    notifications = {}
    original_notify = vim.notify
    vim.notify = function(msg, level)
      notifications[#notifications + 1] = { msg = msg, level = level }
    end
  end)

  after_each(function()
    if restore then
      restore()
      restore = nil
    end
    vim.notify = original_notify
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
  end)

  it('asks the image nothing to start a server', function()
    -- `ty`, `pyright` and `ruff` resolve imports themselves, and nothing on
    -- the LSP path read the interpreter's answer, which cost a container on
    -- every start (~150 ms measured). `introspect` asks when something does.
    local calls
    calls, restore = stub_system({ { entrypoint = 'python3', stdout = PY_JSON } })

    local resolved = languages.resolve(cfg(), APP, ROOT, 'python')

    assert.same({}, calls)
    assert.same({}, resolved.env)
    assert.same({}, resolved.info)
  end)

  it('probes python3 with the JSON payload and parses the answer', function()
    local calls
    calls, restore = stub_system({ { entrypoint = 'python3', stdout = PY_JSON } })

    local resolved = languages.introspect(cfg(), APP, ROOT, 'python')

    assert.equals(1, #calls)
    local argv = calls[1].argv
    assert.equals('python3', entrypoint(argv))
    assert.equals('-c', argv[#argv - 1])
    assert.is_truthy(argv[#argv]:find('import sys,json', 1, true))
    assert.is_truthy(argv[#argv]:find('json.dumps', 1, true))

    assert.same({
      interpreter = 'python3',
      prefix = '/usr/local',
      version = '3.11.4',
      sys_path = {
        '',
        '/usr/local/lib/python3.11',
        '/usr/local/lib/python3.11/site-packages',
      },
    }, resolved.info)
  end)

  it('falls back to python when python3 is missing', function()
    local calls
    calls, restore = stub_system({
      { entrypoint = 'python3', code = 127 },
      { entrypoint = 'python', stdout = PY_JSON },
    })

    local resolved = languages.introspect(cfg(), APP, ROOT, 'python')

    assert.equals(2, #calls)
    assert.equals('python', resolved.info.interpreter)
  end)

  it('prefers the app VIRTUAL_ENV interpreter over python3', function()
    local calls
    calls, restore = stub_system({ { entrypoint = '/opt/venv/bin/python', stdout = PY_JSON } })

    local resolved = languages.introspect(cfg(), with_venv('/opt/venv'), ROOT, 'python')

    assert.equals(1, #calls)
    assert.equals('/opt/venv/bin/python', entrypoint(calls[1].argv))
    assert.equals('/opt/venv/bin/python', resolved.info.interpreter)
  end)

  it('falls back past a broken VIRTUAL_ENV to python3', function()
    local calls
    calls, restore = stub_system({
      { entrypoint = '/opt/venv/bin/python', code = 127 },
      { entrypoint = 'python3', stdout = PY_JSON },
    })

    local resolved = languages.introspect(cfg(), with_venv('/opt/venv'), ROOT, 'python')

    assert.equals(2, #calls)
    assert.equals('python3', resolved.info.interpreter)
  end)

  it('uses a configured interpreter verbatim and tries nothing else', function()
    local calls
    calls, restore = stub_system({ { entrypoint = '/usr/bin/python3.9', code = 127 } })

    local conf = cfg({ languages = { python = { interpreter = '/usr/bin/python3.9' } } })
    local resolved = languages.introspect(conf, with_venv('/opt/venv'), ROOT, 'python')

    assert.equals(1, #calls)
    assert.equals('/usr/bin/python3.9', entrypoint(calls[1].argv))
    assert.is_nil(resolved.info.interpreter)
  end)

  it('treats "auto" as no configuration', function()
    local calls
    calls, restore = stub_system({ { entrypoint = 'python3', stdout = PY_JSON } })

    local conf = cfg({ languages = { python = { interpreter = 'auto' } } })
    languages.introspect(conf, APP, ROOT, 'python')

    assert.equals('python3', entrypoint(calls[1].argv))
  end)

  it('warns without failing when no interpreter exists', function()
    local calls
    calls, restore = stub_system({
      { entrypoint = 'python3', code = 127 },
      { entrypoint = 'python', code = 127 },
    })

    local resolved, err = languages.introspect(cfg(), APP, ROOT, 'python')

    assert.equals(2, #calls)
    assert.is_nil(err)
    assert.is_nil(resolved.info.interpreter)
    assert.same({}, resolved.env)
    assert.equals(ROOT, resolved.workdir)

    assert.equals(1, #notifications)
    assert.equals(vim.log.levels.WARN, notifications[1].level)
    assert.is_truthy(notifications[1].msg:find('python3, python', 1, true))
  end)

  it('treats unparseable output as a failed candidate', function()
    local calls
    calls, restore = stub_system({
      { entrypoint = 'python3', stdout = 'Python 3.11.4\n' },
      { entrypoint = 'python', stdout = PY_JSON },
    })

    local resolved = languages.introspect(cfg(), APP, ROOT, 'python')

    assert.equals(2, #calls)
    assert.equals('python', resolved.info.interpreter)
  end)
end)
