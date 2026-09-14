local docker = require('rift.docker')

--- Replace `vim.system` for the duration of one test; returns a restorer.
---@param fn function
---@return function restore
local function stub_system(fn)
  local original = vim.system
  vim.system = fn
  return function()
    vim.system = original
  end
end

--- Build a `vim.system(...)` result object stubbing `:wait()`.
---@param result { code: integer, stdout: string?, stderr: string? }
local function system_result(result)
  return {
    wait = function()
      return { code = result.code, stdout = result.stdout or '', stderr = result.stderr or '' }
    end,
  }
end

describe('rift.docker', function()
  it('argv() respects docker.bin and docker.args', function()
    local cfg = { docker = { bin = 'podman', args = { '--context', 'remote' } } }
    local argv = docker.argv(cfg, 'inspect', 'abc123')
    assert.same({ 'podman', '--context', 'remote', 'inspect', 'abc123' }, argv)
  end)

  it('argv() with no extra docker.args', function()
    local cfg = { docker = { bin = 'docker', args = {} } }
    local argv = docker.argv(cfg, 'version')
    assert.same({ 'docker', 'version' }, argv)
  end)

  it('run() never throws when the docker binary cannot be spawned', function()
    local restore = stub_system(function()
      error('ENOENT: no such file or directory')
    end)
    local cfg = { docker = { bin = 'docker', args = {} } }

    local ok, stdout, code, stderr = pcall(docker.run, cfg, { 'version' })
    restore()

    assert.is_true(ok)
    assert.equals('', stdout)
    assert.equals(1, code)
    assert.is_true(stderr ~= nil and stderr ~= '')
  end)

  it('json() parses a single JSON array', function()
    local restore = stub_system(function()
      return system_result({ code = 0, stdout = '[{"a":1},{"a":2}]' })
    end)
    local cfg = { docker = { bin = 'docker', args = {} } }

    local decoded, err = docker.json(cfg, { 'compose', 'ps', '--format', 'json' })
    restore()

    assert.is_nil(err)
    assert.equals(2, #decoded)
    assert.equals(1, decoded[1].a)
    assert.equals(2, decoded[2].a)
  end)

  it('json() parses newline-delimited JSON objects', function()
    local restore = stub_system(function()
      return system_result({ code = 0, stdout = '{"a":1}\n{"a":2}\n' })
    end)
    local cfg = { docker = { bin = 'docker', args = {} } }

    local decoded, err = docker.json(cfg, { 'compose', 'ps', '--format', 'json' })
    restore()

    assert.is_nil(err)
    assert.equals(2, #decoded)
    assert.equals(1, decoded[1].a)
    assert.equals(2, decoded[2].a)
  end)

  it('json() returns nil, err on non-zero exit', function()
    local restore = stub_system(function()
      return system_result({ code = 1, stderr = 'no such container' })
    end)
    local cfg = { docker = { bin = 'docker', args = {} } }

    local decoded, err = docker.json(cfg, { 'inspect', 'missing' })
    restore()

    assert.is_nil(decoded)
    assert.equals('no such container', err)
  end)

  it('json() returns nil, err on undecodable output', function()
    local restore = stub_system(function()
      return system_result({ code = 0, stdout = 'not json at all' })
    end)
    local cfg = { docker = { bin = 'docker', args = {} } }

    local decoded, err = docker.json(cfg, { 'inspect', 'x' })
    restore()

    assert.is_nil(decoded)
    assert.is_not_nil(err)
  end)

  describe('ps()', function()
    local cfg = { docker = { bin = 'docker', args = {} } }

    it('builds the filters and a tab-joined template, and splits the rows', function()
      local seen
      local restore = stub_system(function(argv)
        seen = argv
        return system_result({ code = 0, stdout = 'abc\t42\trift-proj-ty-42\ndef\t\tother\n' })
      end)

      local rows = docker.ps(cfg, {
        filters = { 'label=rift.project=/p' },
        fields = { '.ID', '.Label "rift.session"', '.Names' },
      })
      restore()

      assert.same({
        'docker',
        'ps',
        '--filter',
        'label=rift.project=/p',
        '--format',
        '{{.ID}}\t{{.Label "rift.session"}}\t{{.Names}}',
      }, seen)
      -- An empty field is `''`, never nil, so callers index without guards.
      assert.same({ { 'abc', '42', 'rift-proj-ty-42' }, { 'def', '', 'other' } }, rows)
    end)

    it('passes -a through and is empty when docker fails', function()
      local seen
      local restore = stub_system(function(argv)
        seen = argv
        return system_result({ code = 1, stderr = 'no daemon' })
      end)
      local rows = docker.ps(cfg, { all = true, fields = { '.ID' } })
      restore()

      assert.same({}, rows)
      assert.is_true(vim.tbl_contains(seen, '-a'))
    end)
  end)

  it('describe() renders an argv as one line and anything else as a string', function()
    assert.equals('docker run --rm', docker.describe({ 'docker', 'run', '--rm' }))
    assert.equals('nil', docker.describe(nil))
    assert.is_truthy(docker.describe(function() end):find('^function'))
  end)

  it('available() reflects the exit code of `docker version`', function()
    local restore = stub_system(function()
      return system_result({ code = 0, stdout = '27.0.0' })
    end)
    local cfg = { docker = { bin = 'docker', args = {} } }

    local ok = docker.available(cfg)
    restore()

    assert.is_true(ok)
  end)
end)
