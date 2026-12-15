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

  describe("the project's modules", function()
    -- What `go mod download` prints, proxy off, for a module the cache lacks.
    local OFFLINE = {
      entrypoint = 'go',
      arg = 'download',
      code = 1,
      stderr = 'go: github.com/pkg/errors@v0.9.1: module lookup disabled by GOPROXY=off\n',
    }
    local GOPATH_APP = vim.tbl_extend('force', APP, {
      env = { 'PATH=/usr/local/go/bin:/usr/bin:/bin', 'GOPATH=/go' },
    })
    local root

    local function go_calls(calls)
      return vim.tbl_filter(function(call)
        return entrypoint(call.argv) == 'go'
      end, calls)
    end

    local function warnings(app)
      return languages.warnings(cfg(), app or GOPATH_APP, root, 'go')
    end

    before_each(function()
      root = H.scratch()
      vim.fn.writefile(
        { 'module example.com/x', '', 'require github.com/pkg/errors v0.9.1' },
        root .. '/go.mod'
      )
    end)

    after_each(function()
      vim.fn.delete(root, 'rf')
    end)

    it('says they are downloaded on every start when the module cache lacks one', function()
      local calls
      calls, restore = stub_system({ OFFLINE })

      local said = warnings()

      assert.equals(1, #said)
      assert.is_truthy(said[1].message:find("gopls downloads this project's modules", 1, true))
      assert.is_truthy(said[1].message:find('/go/pkg/mod is not on a volume', 1, true))
      assert.is_truthy(said[1].advice[1]:find('named volume', 1, true))
      assert.is_truthy(said[1].advice[2]:find(':RiftSnapshot', 1, true))

      -- Offline, on the image's own Go, and never `-mod=vendor` from the app.
      local probe = go_calls(calls)[1].argv
      assert.is_true(vim.tbl_contains(probe, 'mod'))
      local env = vim.fn.readfile(probe[index_of(probe, '--env-file') + 1])
      assert.is_true(vim.tbl_contains(env, 'GOPROXY=off'))
      assert.is_true(vim.tbl_contains(env, 'GOFLAGS=-mod=mod -modfile=/opt/rift-go-modules/go.mod'))
      assert.is_true(vim.tbl_contains(env, 'GOTOOLCHAIN=local'))
    end)

    it('never lets go write the project: it reads copies of go.mod and go.sum', function()
      vim.fn.writefile({ 'github.com/pkg/errors v0.9.1/go.mod h1:x=' }, root .. '/go.sum')
      local calls
      calls, restore = stub_system({ { entrypoint = 'go', arg = 'download' } })

      warnings()

      local probe = go_calls(calls)[1].argv
      local env = vim.fn.readfile(probe[index_of(probe, '--env-file') + 1])
      -- `go mod download` writes go.sum beside the module file it reads, and
      -- go.work.sum in a workspace.
      assert.is_true(vim.tbl_contains(env, 'GOWORK=off'))
      local copies
      for i, arg in ipairs(probe) do
        if probe[i - 1] == '-v' and vim.endswith(arg, ':/opt/rift-go-modules') then
          copies = arg:sub(1, -#':/opt/rift-go-modules' - 1)
        end
      end
      assert.is_truthy(copies, 'the copies are not mounted: ' .. table.concat(probe, ' '))
      assert.is_true(vim.startswith(copies, require('rift.run').cache_dir() .. '/'))
      assert.same(vim.fn.readfile(root .. '/go.mod'), vim.fn.readfile(copies .. '/go.mod'))
      assert.same(vim.fn.readfile(root .. '/go.sum'), vim.fn.readfile(copies .. '/go.sum'))
    end)

    it('names GOMODCACHE when the app sets it', function()
      _, restore = stub_system({ OFFLINE })
      local app = vim.tbl_extend('force', APP, { env = { 'GOMODCACHE=/cache/mod' } })

      assert.is_truthy(warnings(app)[1].message:find('/cache/mod is not on a volume', 1, true))
    end)

    it('says nothing when the cache has them all', function()
      _, restore = stub_system({ { entrypoint = 'go', arg = 'download' } })

      assert.same({}, warnings())
    end)

    it('saves the answer for the image and go.mod', function()
      _, restore = stub_system({ OFFLINE })
      warnings()
      restore()
      languages.forget()

      local calls
      calls, restore = stub_system({ OFFLINE })
      assert.equals(1, #warnings())
      assert.same({}, go_calls(calls))

      -- A new go.sum is a new question.
      restore()
      languages.forget()
      vim.fn.writefile({ 'github.com/pkg/errors v0.9.1 h1:x=' }, root .. '/go.sum')
      calls, restore = stub_system({ OFFLINE })
      warnings()
      assert.equals(1, #go_calls(calls))
    end)

    it('asks nothing when the module cache is on a volume of the app', function()
      local calls
      calls, restore = stub_system({ OFFLINE })
      local app = vim.tbl_extend('force', GOPATH_APP, {
        mounts = { { type = 'volume', name = 'gomod', destination = '/go/pkg/mod' } },
      })

      assert.same({}, warnings(app))
      assert.same({}, go_calls(calls))
    end)

    it('asks nothing for a vendored project, which gopls reads from vendor/', function()
      vim.fn.mkdir(root .. '/vendor', 'p')
      vim.fn.writefile({ '# github.com/pkg/errors v0.9.1' }, root .. '/vendor/modules.txt')
      local calls
      calls, restore = stub_system({ OFFLINE })

      assert.same({}, warnings())
      assert.same({}, go_calls(calls))
    end)

    it('asks nothing without a go.mod', function()
      vim.fn.delete(root .. '/go.mod')
      local calls
      calls, restore = stub_system({ OFFLINE })

      assert.same({}, warnings())
      assert.same({}, go_calls(calls))
    end)

    it('says nothing, and asks once a session, when go fails for another reason', function()
      local old_go = {
        entrypoint = 'go',
        arg = 'download',
        code = 1,
        stderr = 'go: go.mod requires go >= 1.99 (running go 1.25.1; GOTOOLCHAIN=local)\n',
      }
      local calls
      calls, restore = stub_system({ old_go })

      assert.same({}, warnings())
      assert.same({}, warnings())
      assert.equals(1, #go_calls(calls))
    end)
  end)
end)
