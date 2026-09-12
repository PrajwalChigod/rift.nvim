local languages = require('rift.languages')
local run = require('rift.run')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'myapp-app-1',
  image = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  image_ref = 'myapp:latest',
  running = true,
  user = '',
  env = { 'PATH=/usr/local/go/bin:/usr/bin:/bin', 'GOFLAGS=-mod=vendor' },
  workdir = '/app',
  mounts = {},
  platform = 'linux/arm64',
}

local ROOT = '/Users/me/proj'

local GO_JSON = vim.json.encode({
  GOMODCACHE = '/go/pkg/mod',
  GOPATH = '/go',
  GOROOT = '/usr/local/go',
  GOFLAGS = '-mod=vendor',
  GOVERSION = 'go1.25.1',
})

local function cfg()
  return { docker = { bin = 'docker', args = {} }, run = { extra_args = {} } }
end

local function index_of(argv, flag)
  for i, a in ipairs(argv) do
    if a == flag then
      return i
    end
  end
  return nil
end

local function entrypoint(argv)
  return argv[index_of(argv, '--entrypoint') + 1]
end

--- Fake `vim.system`, answering one entrypoint and exiting 127 for anything
--- else, as docker does when the entrypoint is not in the image.
---@param results table[] `{ entrypoint, code?, stdout?, stderr? }`
local function stub_system(results)
  local original = vim.system
  local calls = {}

  vim.system = function(argv, opts)
    calls[#calls + 1] = { argv = argv, opts = opts }
    for _, r in ipairs(results) do
      if r.entrypoint == entrypoint(argv) then
        return {
          wait = function()
            return { code = r.code or 0, stdout = r.stdout or '', stderr = r.stderr or '' }
          end,
        }
      end
    end
    return {
      wait = function()
        return { code = 127, stdout = '', stderr = 'docker: executable file not found in $PATH' }
      end,
    }
  end

  return calls, function()
    vim.system = original
  end
end

describe('rift.languages.go', function()
  local cache, original_cache_dir, restore, _

  before_each(function()
    -- `resolve` memoises per image for the session; without this each test
    -- after the first would read the previous test's answer.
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

  it('asks the image toolchain for the variables it records', function()
    local calls
    calls, restore = stub_system({ { entrypoint = 'go', stdout = GO_JSON } })

    local resolved = languages.resolve(cfg(), APP, ROOT, 'go')

    assert.equals('go', resolved.info.go)
    assert.equals('/go/pkg/mod', resolved.info.gomodcache)
    assert.equals('/go', resolved.info.gopath)
    assert.equals('/usr/local/go', resolved.info.goroot)
    assert.equals('-mod=vendor', resolved.info.goflags)
    assert.equals('go1.25.1', resolved.info.goversion)

    local argv = calls[1].argv
    assert.equals('go', entrypoint(argv))
    -- `-json` matters: the shell-script form `go env` prints by default
    -- would need parsing rules of its own.
    assert.is_truthy(index_of(argv, '-json'))
    assert.is_truthy(index_of(argv, 'GOMODCACHE'))
    assert.is_truthy(index_of(argv, 'GOROOT'))
  end)

  it('adds no environment of its own: the image env already carries it', function()
    _, restore = stub_system({ { entrypoint = 'go', stdout = GO_JSON } })

    local resolved = languages.resolve(cfg(), APP, ROOT, 'go')

    assert.same({}, resolved.env)
    assert.equals(ROOT, resolved.workdir)
  end)

  it('reports no toolchain without failing when `go` is missing', function()
    _, restore = stub_system({})

    local resolved = languages.resolve(cfg(), APP, ROOT, 'go')

    -- Not an error: the adapter's `requires` preflight is what refuses, and
    -- it can say which server wanted `go` and why.
    assert.is_truthy(resolved)
    assert.is_nil(resolved.info.go)
  end)

  it('treats output that is not `go env -json` as no toolchain', function()
    _, restore = stub_system({ { entrypoint = 'go', stdout = 'go version go1.25.1 linux/arm64' } })

    local resolved = languages.resolve(cfg(), APP, ROOT, 'go')

    assert.is_nil(resolved.info.go)
  end)

  it('rejects JSON that carries no GOROOT', function()
    _, restore =
      stub_system({ { entrypoint = 'go', stdout = vim.json.encode({ GOPATH = '/go' }) } })

    local resolved = languages.resolve(cfg(), APP, ROOT, 'go')

    assert.is_nil(resolved.info.go)
  end)

  it('omits variables the toolchain reports empty', function()
    _, restore = stub_system({
      {
        entrypoint = 'go',
        stdout = vim.json.encode({ GOROOT = '/usr/local/go', GOFLAGS = '' }),
      },
    })

    local resolved = languages.resolve(cfg(), APP, ROOT, 'go')

    assert.equals('/usr/local/go', resolved.info.goroot)
    assert.is_nil(resolved.info.goflags)
  end)
end)
