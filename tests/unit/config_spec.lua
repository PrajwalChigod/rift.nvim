local config = require('rift.config')

--- A fresh scratch directory, deleted after the test.
---@return string
local function scratch_dir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, 'p')
  return dir
end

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
