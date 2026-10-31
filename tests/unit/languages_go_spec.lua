local languages = require('rift.languages')
local run = require('rift.run')
local H = require('tests.helpers')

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

local cfg = H.cfg

local index_of = H.index_of

local entrypoint = H.entrypoint

local stub_system = H.stub_system

describe('rift.languages.go', function()
  local cache, original_cache_dir, restore, _

  before_each(function()
    -- `resolve` memoises per container for the session; without this each test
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

  it('asks the image nothing to start a server', function()
    -- gopls finds the toolchain itself, and nothing on the LSP path read the
    -- `go env` answer, which cost a container on every start (~140 ms
    -- measured). `introspect` asks when something does.
    local calls
    calls, restore = stub_system({ { entrypoint = 'go', stdout = GO_JSON } })

    local resolved = languages.resolve(cfg(), APP, ROOT, 'go')

    assert.same({}, calls)
    assert.is_nil(resolved.info.goroot)
  end)

  it('asks the image toolchain for the variables it records', function()
    local calls
    calls, restore = stub_system({ { entrypoint = 'go', stdout = GO_JSON } })

    local resolved = languages.introspect(cfg(), APP, ROOT, 'go')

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

  it('adds no toolchain environment of its own: the image env already carries it', function()
    _, restore = stub_system({ { entrypoint = 'go', stdout = GO_JSON } })

    local resolved = languages.introspect(cfg(), APP, ROOT, 'go')

    -- Only where the caches go; `GOFLAGS` and the rest come from the app.
    assert.same({ 'GOCACHE', 'GOPLSCACHE' }, vim.fn.sort(vim.tbl_keys(resolved.env)))
    assert.equals(ROOT, resolved.workdir)
  end)

  describe('the caches', function()
    local go = require('rift.languages.go')

    local function with_env(env)
      return vim.tbl_extend('force', APP, { env = env })
    end

    it("keeps gopls's file cache and the build cache in rift's host cache", function()
      _, restore = stub_system({})

      local resolved = languages.resolve(cfg(), APP, ROOT, 'go')

      assert.equals(go.CACHE_DIR .. '/gopls', resolved.env.GOPLSCACHE)
      assert.equals(go.CACHE_DIR .. '/go-build', resolved.env.GOCACHE)
      assert.equals(1, #resolved.info.extra_mounts)

      local mount = resolved.info.extra_mounts[1]
      assert.equals(go.CACHE_DIR, mount.dst)
      -- Never the project, never the app container: rift's own cache.
      assert.is_truthy(mount.source:match('^' .. vim.pesc(cache) .. '/gocache/'))
      assert.equals(1, vim.fn.isdirectory(mount.source))
      assert.is_nil(mount.readonly)
    end)

    it('keys the directory by project and platform', function()
      _, restore = stub_system({})

      local mine = languages.resolve(cfg(), APP, ROOT, 'go').info.extra_mounts[1].source
      languages.forget()
      local other =
        languages.resolve(cfg(), APP, '/Users/me/other/proj', 'go').info.extra_mounts[1].source
      languages.forget()
      local amd = languages.resolve(
        cfg(),
        vim.tbl_extend('force', APP, { platform = 'linux/amd64' }),
        ROOT,
        'go'
      ).info.extra_mounts[1].source

      assert.are_not.equals(mine, other)
      assert.are_not.equals(mine, amd)
      assert.is_truthy(mine:match('/proj%-'))
    end)

    it('leaves a cache the app already places where it is', function()
      _, restore = stub_system({})

      local app = with_env({ 'PATH=/usr/bin', 'GOCACHE=/build/cache' })
      local resolved = languages.resolve(cfg(), app, ROOT, 'go')

      assert.is_nil(resolved.env.GOCACHE)
      assert.equals(go.CACHE_DIR .. '/gopls', resolved.env.GOPLSCACHE)
    end)

    it('mounts nothing when the app places both', function()
      _, restore = stub_system({})

      local app = with_env({ 'GOCACHE=/build/cache', 'GOPLSCACHE=/build/gopls' })
      local resolved = languages.resolve(cfg(), app, ROOT, 'go')

      assert.same({}, resolved.env)
      assert.same({}, resolved.info.extra_mounts)
      assert.same({}, vim.fn.glob(cache .. '/gocache/*', true, true))
    end)

    it('is writable by a container running as another uid', function()
      _, restore = stub_system({})

      local source = languages.resolve(cfg(), APP, ROOT, 'go').info.extra_mounts[1].source
      local mode = assert(vim.uv.fs_stat(source)).mode

      assert.equals(7, bit.band(bit.rshift(mode, 3), 7))
      assert.equals(7, bit.band(mode, 7))
    end)
  end)

  it('reports no toolchain without failing when `go` is missing', function()
    _, restore = stub_system({})

    local resolved = languages.introspect(cfg(), APP, ROOT, 'go')

    -- Not an error: the adapter's `requires` preflight is what refuses, and
    -- it can say which server wanted `go` and why.
    assert.is_truthy(resolved)
    assert.is_nil(resolved.info.go)
  end)

  it('treats output that is not `go env -json` as no toolchain', function()
    _, restore = stub_system({ { entrypoint = 'go', stdout = 'go version go1.25.1 linux/arm64' } })

    local resolved = languages.introspect(cfg(), APP, ROOT, 'go')

    assert.is_nil(resolved.info.go)
  end)

  it('rejects JSON that carries no GOROOT', function()
    _, restore =
      stub_system({ { entrypoint = 'go', stdout = vim.json.encode({ GOPATH = '/go' }) } })

    local resolved = languages.introspect(cfg(), APP, ROOT, 'go')

    assert.is_nil(resolved.info.go)
  end)

  it('omits variables the toolchain reports empty', function()
    _, restore = stub_system({
      {
        entrypoint = 'go',
        stdout = vim.json.encode({ GOROOT = '/usr/local/go', GOFLAGS = '' }),
      },
    })

    local resolved = languages.introspect(cfg(), APP, ROOT, 'go')

    assert.equals('/usr/local/go', resolved.info.goroot)
    assert.is_nil(resolved.info.goflags)
  end)
end)
