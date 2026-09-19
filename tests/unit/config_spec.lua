local config = require('rift.config')
local H = require('tests.helpers')

local scratch_dir = H.scratch

describe('rift.config', function()
  local dir

  before_each(function()
    dir = scratch_dir()
  end)

  after_each(function()
    vim.fn.delete(dir, 'rf')
  end)

  it('path() joins root and filename', function()
    assert.equals(dir .. '/.rift.json', config.path(dir))
  end)

  it('load() on an absent file returns defaults', function()
    local tbl = config.load(dir)
    assert.is_not_nil(tbl)
    assert.equals(1, tbl.version)
    assert.equals('docker', tbl.docker.bin)
    assert.same({}, tbl.docker.args)
    assert.same({}, tbl.run.extra_args)
  end)

  it('save() then load() round-trips and preserves unknown keys', function()
    local written = {
      version = 1,
      container = { compose_service = 'app', id = 'abc123' },
      docker = { bin = 'docker' },
      an_unknown_future_key = { nested = true, list = { 1, 2, 3 } },
    }
    assert.is_true(config.save(dir, written))

    local loaded = config.load(dir)
    assert.is_not_nil(loaded)
    assert.equals('app', loaded.container.compose_service)
    assert.equals('abc123', loaded.container.id)
    assert.same({ nested = true, list = { 1, 2, 3 } }, loaded.an_unknown_future_key)
    -- defaults still filled in for keys the written table omitted
    assert.same({}, loaded.run.extra_args)
  end)

  it('update() preserves keys the mutator does not touch', function()
    assert.is_true(config.save(dir, {
      version = 1,
      container = { compose_service = 'app' },
      docker = { bin = 'docker' },
    }))

    local result = config.update(dir, function(tbl)
      tbl.languages = { enabled = { 'python' } }
    end)

    assert.is_not_nil(result)
    assert.equals('app', result.container.compose_service)
    assert.same({ 'python' }, result.languages.enabled)

    local reloaded = config.load(dir)
    assert.equals('app', reloaded.container.compose_service)
    assert.same({ 'python' }, reloaded.languages.enabled)
  end)

  it('load() on malformed JSON returns nil and logs an error', function()
    local file = config.path(dir)
    local fd = io.open(file, 'w')
    fd:write('{ not valid json')
    fd:close()

    local log = require('rift.log')
    local original_error = log.error
    local logged = {}
    log.error = function(msg)
      logged[#logged + 1] = msg
    end

    local ok, result = pcall(config.load, dir)

    log.error = original_error

    assert.is_true(ok)
    assert.is_nil(result)
    assert.equals(1, #logged)
    assert.is_true(logged[1]:find(file, 1, true) ~= nil)
  end)

  it('save() stamps the current schema version', function()
    assert.is_true(config.save(dir, { container = { name = 'x' } }))
    local raw = vim.json.decode(table.concat(vim.fn.readfile(config.path(dir)), '\n'))
    assert.equals(config.SCHEMA_VERSION, raw.version)
  end)

  it('load() refuses a file written by a newer rift', function()
    vim.fn.writefile({ '{"version": 99, "container": {"name": "x"}}' }, config.path(dir))
    local notified = {}
    local original = vim.notify
    vim.notify = function(msg, level)
      notified[#notified + 1] = { msg = msg, level = level }
    end
    local loaded = config.load(dir)
    vim.notify = original

    assert.is_nil(loaded)
    assert.equals(1, #notified)
    assert.equals(vim.log.levels.ERROR, notified[1].level)
    assert.is_truthy(notified[1].msg:find('schema version 99', 1, true))
  end)

  it('load() treats a file with no version as the current one', function()
    vim.fn.writefile({ '{"container": {"name": "x"}}' }, config.path(dir))
    local loaded = config.load(dir)
    assert.equals(config.SCHEMA_VERSION, loaded.version)
    assert.equals('x', loaded.container.name)
  end)

  describe('migration of adapters.lsp', function()
    local original_notify
    before_each(function()
      original_notify = vim.notify
      vim.notify = function() end
    end)
    after_each(function()
      vim.notify = original_notify
    end)

    it('moves language keys under servers and keeps overrides where they are', function()
      assert.is_true(config.save(dir, {
        adapters = {
          lsp = {
            python = { 'ty', 'ruff' },
            go = 'gopls',
            overrides = { ty = { version = '0.0.79' } },
          },
        },
      }))

      local loaded = config.load(dir)
      assert.same({ 'ty', 'ruff' }, loaded.adapters.lsp.servers.python)
      assert.equals('gopls', loaded.adapters.lsp.servers.go)
      assert.same({ ty = { version = '0.0.79' } }, loaded.adapters.lsp.overrides)
      assert.is_nil(loaded.adapters.lsp.python)
      assert.is_nil(loaded.adapters.lsp.go)
    end)

    it('is written back in the new shape by the next update()', function()
      assert.is_true(config.save(dir, { adapters = { lsp = { python = 'ty' } } }))
      config.update(dir, function() end)
      local raw = vim.json.decode(table.concat(vim.fn.readfile(config.path(dir)), '\n'))
      assert.same({ servers = { python = 'ty' } }, raw.adapters.lsp)
    end)

    it('leaves a file already in the new shape untouched', function()
      assert.is_true(config.save(dir, {
        adapters = { lsp = { servers = { python = 'ty' }, overrides = { ty = {} } } },
      }))
      local loaded = config.load(dir)
      assert.same({ python = 'ty' }, loaded.adapters.lsp.servers)
      assert.same({ ty = {} }, loaded.adapters.lsp.overrides)
    end)

    it('keeps servers when both shapes are present, and does not move the rest', function()
      assert.is_true(config.save(dir, {
        adapters = { lsp = { servers = { python = 'ty' }, python = 'pyright' } },
      }))
      local loaded = config.load(dir)
      assert.same({ python = 'ty' }, loaded.adapters.lsp.servers)
      assert.equals('pyright', loaded.adapters.lsp.python)
    end)
  end)

  describe('root()', function()
    --- `config.root()` from a buffer on `rel` under `dir`.
    local function root_from(rel)
      local file = dir .. '/' .. rel
      vim.fn.mkdir(vim.fs.dirname(file), 'p')
      vim.fn.writefile({}, file)
      vim.cmd.edit(vim.fn.fnameescape(file))
      local root = config.root()
      vim.cmd('bwipeout!')
      return vim.uv.fs_realpath(root)
    end

    local function touch(rel)
      vim.fn.mkdir(vim.fs.dirname(dir .. '/' .. rel), 'p')
      vim.fn.writefile({}, dir .. '/' .. rel)
    end

    it('takes a compose file nearer than .git, as in a monorepo', function()
      vim.fn.mkdir(dir .. '/.git', 'p')
      touch('backend/compose.yaml')
      assert.equals(vim.uv.fs_realpath(dir .. '/backend'), root_from('backend/app.py'))
    end)

    it('takes .git nearer than a compose file', function()
      touch('compose.yaml')
      vim.fn.mkdir(dir .. '/backend/.git', 'p')
      assert.equals(vim.uv.fs_realpath(dir .. '/backend'), root_from('backend/app.py'))
    end)

    it('takes .rift.json over any nearer marker', function()
      touch('.rift.json')
      touch('backend/compose.yaml')
      assert.equals(vim.uv.fs_realpath(dir), root_from('backend/app.py'))
    end)

    for _, name in ipairs(config.COMPOSE_FILES or {}) do
      it('recognises ' .. name, function()
        touch('backend/' .. name)
        assert.equals(vim.uv.fs_realpath(dir .. '/backend'), root_from('backend/app.py'))
      end)
    end

    it('knows all four compose file names', function()
      assert.same(
        { 'docker-compose.yml', 'docker-compose.yaml', 'compose.yml', 'compose.yaml' },
        config.COMPOSE_FILES
      )
    end)
  end)

  it('pretty-printer output is stable across re-saves (sorted keys)', function()
    local tbl = {
      version = 1,
      docker = { bin = 'docker', args = {} },
      container = { name = 'myapp-dev', compose_service = 'app' },
    }

    assert.is_true(config.save(dir, tbl))
    local first = table.concat(vim.fn.readfile(config.path(dir)), '\n')

    assert.is_true(config.save(dir, tbl))
    local second = table.concat(vim.fn.readfile(config.path(dir)), '\n')

    assert.equals(first, second)

    -- top-level keys appear alphabetically: container, docker, version
    local container_pos = first:find('"container"', 1, true)
    local docker_pos = first:find('"docker"', 1, true)
    local version_pos = first:find('"version"', 1, true)
    assert.is_true(container_pos < docker_pos)
    assert.is_true(docker_pos < version_pos)
  end)
end)
