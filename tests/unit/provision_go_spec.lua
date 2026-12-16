--- The `go_install` delivery kind and the builder-container argv it rests on.
local go_install = require('rift.provision.go_install')
local provision = require('rift.provision')
local run = require('rift.run')
local H = require('tests.helpers')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'myapp-app-1',
  image = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  image_ref = 'myapp:latest',
  running = true,
  user = '',
  env = { 'PATH=/usr/bin:/bin' },
  workdir = '/app',
  mounts = {},
  platform = 'linux/amd64',
}

local ADAPTER = {
  name = 'gopls',
  languages = { 'go' },
  filetypes = { 'go' },
  requires = { { bin = 'go', why = 'gopls resolves dependencies via `go list`' } },
  provision = {
    kind = 'go_install',
    module = 'golang.org/x/tools/gopls',
    bin = 'gopls',
    builder_image = 'golang:1.25-alpine',
  },
}

local cfg = H.cfg

local index_of = H.index_of

---@param argv string[]
---@param flag string
---@return string?
local function value_of(argv, flag)
  local i = index_of(argv, flag)
  return i and argv[i + 1] or nil
end

--- Every `-e KEY=value` on an argv, as a table.
---@param argv string[]
---@return table<string, string>
local function env_of(argv)
  local env = {}
  for i, a in ipairs(argv) do
    if a == '-e' then
      local k, v = argv[i + 1]:match('^([^=]+)=(.*)$')
      env[k] = v
    end
  end
  return env
end

describe('rift.run.builder_argv', function()
  it('runs an arbitrary image at the target platform, with no app clone', function()
    local argv = run.builder_argv(cfg(), {
      image = 'golang:1.25-alpine',
      platform = 'linux/amd64',
      project = '/Users/me/proj',
      name = 'rift-proj-build-gopls-1',
      entrypoint = 'go',
      kind = 'build',
      args = { 'install', 'golang.org/x/tools/gopls@v0.23.0' },
      env = { GOBIN = '/out' },
      mounts = { { source = '/cache/out', destination = '/out' } },
    })

    assert.equals('docker', argv[1])
    assert.equals('run', argv[2])
    assert.equals('linux/amd64', value_of(argv, '--platform'))
    assert.equals('go', value_of(argv, '--entrypoint'))
    assert.equals('golang:1.25-alpine', argv[#argv - 2])
    assert.equals('install', argv[#argv - 1])
    assert.equals('golang.org/x/tools/gopls@v0.23.0', argv[#argv])

    -- None of the app-clone flags belong on a builder: it is a different
    -- image, and the app's environment could only break the build.
    assert.is_nil(index_of(argv, '--volumes-from'))
    assert.is_nil(index_of(argv, '--network'))
    assert.is_nil(index_of(argv, '--env-file'))
  end)

  it('labels the container so a stray build is reaped', function()
    local argv = run.builder_argv(cfg(), {
      image = 'golang:1.25-alpine',
      project = '/Users/me/proj',
      name = 'rift-proj-build-gopls-1',
      entrypoint = 'go',
      kind = 'build',
    })

    assert.is_truthy(vim.tbl_contains(argv, 'rift.project=/Users/me/proj'))
    assert.is_truthy(vim.tbl_contains(argv, 'rift.session=' .. run.session_label()))
    assert.is_truthy(vim.tbl_contains(argv, 'rift.host=' .. vim.uv.os_gethostname()))
    assert.is_truthy(vim.tbl_contains(argv, 'rift.kind=build'))
    assert.is_truthy(vim.tbl_contains(argv, '--rm'))
    assert.is_truthy(vim.tbl_contains(argv, '--init'))
  end)

  it('runs as the host user so the artifact is not root-owned', function()
    local argv = run.builder_argv(cfg(), {
      image = 'golang:1.25-alpine',
      project = '/Users/me/proj',
      name = 'b',
      entrypoint = 'go',
      kind = 'build',
    })

    assert.equals(
      string.format('%d:%d', vim.uv.getuid(), vim.uv.getgid()),
      value_of(argv, '--user')
    )
  end)

  it('never allocates a TTY', function()
    local argv = run.builder_argv(cfg(), {
      image = 'golang:1.25-alpine',
      project = '/p',
      name = 'b',
      entrypoint = 'go',
      kind = 'build',
    })
    assert.is_nil(index_of(argv, '-t'))
  end)

  it('honours docker.bin and docker.args', function()
    local c = { docker = { bin = 'podman', args = { '--remote' } }, run = { extra_args = {} } }
    local argv = run.builder_argv(c, {
      image = 'golang:1.25-alpine',
      project = '/p',
      name = 'b',
      entrypoint = 'go',
      kind = 'build',
    })

    assert.equals('podman', argv[1])
    assert.equals('--remote', argv[2])
    assert.equals('run', argv[3])
  end)

  it('sorts env so the argv is stable between runs', function()
    local argv = run.builder_argv(cfg(), {
      image = 'x',
      project = '/p',
      name = 'b',
      entrypoint = 'go',
      kind = 'build',
      env = { GOOS = 'linux', CGO_ENABLED = '0', GOBIN = '/out' },
    })

    local order = {}
    for i, a in ipairs(argv) do
      if a == '-e' then
        order[#order + 1] = argv[i + 1]:match('^([^=]+)')
      end
    end
    assert.same({ 'CGO_ENABLED', 'GOBIN', 'GOOS' }, order)
  end)

  it('rejects a spec with no image', function()
    assert.has_error(function()
      run.builder_argv(cfg(), { project = '/p', name = 'b', entrypoint = 'go', kind = 'build' })
    end)
  end)

  it('rejects a spec with no kind, naming the kinds there are', function()
    local ok, err = pcall(run.builder_argv, cfg(), {
      image = 'x',
      project = '/p',
      name = 'b',
      entrypoint = 'go',
    })
    assert.is_false(ok)
    assert.is_truthy(tostring(err):find('lsp, dap, test, probe, build', 1, true))
  end)
end)

describe('rift.provision.go_install', function()
  it('escapes upper case for the module proxy', function()
    assert.equals('golang.org/x/tools/gopls', go_install.escape('golang.org/x/tools/gopls'))
    assert.equals('github.com/!burnt!sushi/toml', go_install.escape('github.com/BurntSushi/toml'))
  end)

  it('takes a pinned version without asking the proxy', function()
    local original = provision.exec
    local called = false
    provision.exec = function()
      called = true
      return '', 0, ''
    end

    local version, err = go_install.resolve('golang.org/x/tools/gopls', 'v0.23.0')

    provision.exec = original
    assert.equals('v0.23.0', version)
    assert.is_nil(err)
    assert.is_false(called, 'a pinned version still queried the proxy')
  end)

  it('resolves `latest` through the module proxy', function()
    local original = provision.exec
    local url
    provision.exec = function(argv)
      url = argv[#argv]
      return vim.json.encode({ Version = 'v0.23.0', Time = '2026-07-07T18:53:34Z' }), 0, ''
    end

    local version = go_install.resolve('golang.org/x/tools/gopls', 'latest')

    provision.exec = original
    assert.equals('v0.23.0', version)
    assert.equals('https://proxy.golang.org/golang.org/x/tools/gopls/@latest', url)
  end)

  it('says when the module proxy cannot be reached', function()
    local original = provision.exec
    provision.exec = function()
      return '', 6, 'curl: (6) Could not resolve host: proxy.golang.org'
    end

    local version, err = go_install.resolve('golang.org/x/tools/gopls', 'latest')

    provision.exec = original
    assert.is_nil(version)
    assert.is_truthy(err:find('module lookup failed', 1, true), err)
    assert.is_truthy(err:find('could not reach proxy.golang.org', 1, true), err)
  end)

  it('reports a proxy answer that carries no version', function()
    local original = provision.exec
    provision.exec = function()
      return '{}', 0, ''
    end

    local version, err = go_install.resolve('golang.org/x/tools/gopls', 'latest')

    provision.exec = original
    assert.is_nil(version)
    assert.is_truthy(err:match('no version'))
  end)
end)

describe('rift.provision.ensure(go_install)', function()
  local cache, original_cache_dir, original_exec, restore, _

  before_each(function()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
    original_exec = provision.exec
    provision.exec = function()
      return vim.json.encode({ Version = 'v0.23.0' }), 0, ''
    end
  end)

  after_each(function()
    if restore then
      restore()
      restore = nil
    end
    provision.exec = original_exec
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
  end)

  --- Fake `vim.system` that writes the binary the build was asked to produce.
  ---@param opts { produce: boolean?, code: integer? }
  local function stub_build(opts)
    local original = vim.system
    local argvs = {}

    vim.system = function(argv)
      argvs[#argvs + 1] = argv
      if opts.produce then
        -- Whatever `-v <dir>:/out` names is where `go install` would write.
        for i, a in ipairs(argv) do
          if a == '-v' then
            local dir = argv[i + 1]:match('^(.*):/out$')
            if dir then
              vim.fn.writefile({ '#!/fake/gopls' }, dir .. '/gopls')
            end
          end
        end
      end
      return {
        wait = function()
          return { code = opts.code or 0, stdout = '', stderr = opts.stderr or '' }
        end,
      }
    end

    return argvs, function()
      vim.system = original
    end
  end

  it('builds the module and returns the in-container path', function()
    local argvs
    argvs, restore = stub_build({ produce = true })

    local server_bin, err = provision.ensure(cfg(), APP, ADAPTER)

    assert.is_nil(err)
    assert.equals('/opt/rift/gopls', server_bin)

    local build = argvs[1]
    assert.equals('go', value_of(build, '--entrypoint'))
    assert.equals('golang:1.25-alpine', build[#build - 2])
    assert.equals('install', build[#build - 1])
    assert.equals('golang.org/x/tools/gopls@v0.23.0', build[#build])
    assert.is_truthy(vim.tbl_contains(build, 'rift.kind=build'))

    -- The image's platform, not the host's: this fixture is amd64.
    assert.equals('linux/amd64', value_of(build, '--platform'))

    local env = env_of(build)
    assert.equals('/out', env.GOBIN)
    assert.equals('0', env.CGO_ENABLED)
    -- Without this the builder image's pinned toolchain caps what can be
    -- built: gopls v0.23 needs Go 1.26 and golang:1.25-alpine sets
    -- GOTOOLCHAIN=local.
    assert.equals('auto', env.GOTOOLCHAIN)
    -- The module cache must not land in the bind mount: a Go module cache
    -- in rift's own cache dir is a 0444 tree the developer cannot delete.
    assert.equals('/tmp/go', env.GOPATH)
  end)

  it('builds into a directory of its own, then moves it into place', function()
    local argvs
    argvs, restore = stub_build({ produce = true })

    provision.ensure(cfg(), APP, ADAPTER)

    local out
    for i, a in ipairs(argvs[1]) do
      if a == '-v' then
        out = argvs[1][i + 1]:match('^(.*):/out$') or out
      end
    end
    assert.equals(
      string.format('%s/bin/linux-amd64/versions/gopls/.v0.23.0.%d', cache, vim.fn.getpid()),
      out
    )
    assert.same({ 'v0.23.0' }, vim.fn.readdir(cache .. '/bin/linux-amd64/versions/gopls'))
  end)

  it('links the built binary into the mount root', function()
    _, restore = stub_build({ produce = true })

    provision.ensure(cfg(), APP, ADAPTER)

    local link = cache .. '/bin/linux-amd64/gopls'
    assert.equals(1, vim.fn.filereadable(link), 'gopls is not at the mount root')
    -- Relative, because it is resolved inside the container where the host
    -- cache path does not exist.
    assert.equals('versions/gopls/v0.23.0/gopls', vim.uv.fs_readlink(link))
  end)

  it('does not build again once the binary is cached', function()
    local argvs
    argvs, restore = stub_build({ produce = true })

    provision.ensure(cfg(), APP, ADAPTER)
    local after_first = #argvs
    provision.ensure(cfg(), APP, ADAPTER)

    assert.equals(after_first, #argvs, 'the hot path started a container')
  end)

  it('looks for the link under the name it links it at', function()
    -- `provision.link_name`, as `install_bin` uses: `<bin>-<libc>` for a
    -- libc-sensitive build. gopls is not one; the next `go_install` server
    -- may be.
    local sensitive = vim.deepcopy(ADAPTER)
    sensitive.provision.libc_sensitive = true
    local original_libc = provision.libc
    provision.libc = function()
      return 'musl'
    end
    local argvs
    argvs, restore = stub_build({ produce = true })

    local first = provision.ensure(cfg(), APP, sensitive)
    local after_first = #argvs
    local second, err = provision.ensure(cfg(), APP, sensitive)
    provision.libc = original_libc

    assert.is_nil(err)
    assert.equals('/opt/rift/gopls-musl', first)
    assert.equals('/opt/rift/gopls-musl', second)
    assert.equals(after_first, #argvs, 'the hot path missed its own link and built again')
  end)

  it('runs a pinned version already in the cache from its own directory', function()
    local argvs
    argvs, restore = stub_build({ produce = true })

    local dir = cache .. '/bin/linux-amd64/versions/gopls/v0.22.0'
    vim.fn.mkdir(dir, 'p')
    vim.fn.writefile({ '#!/fake/gopls' }, dir .. '/gopls')
    -- What every other project on this machine runs.
    vim.fn.mkdir(cache .. '/bin/linux-amd64/versions/gopls/v0.23.0', 'p')
    vim.fn.writefile({ '#!/fake' }, cache .. '/bin/linux-amd64/versions/gopls/v0.23.0/gopls')
    assert(provision.link(cache .. '/bin/linux-amd64/gopls', 'versions/gopls/v0.23.0/gopls'))

    local server_bin = provision.ensure(cfg(), APP, ADAPTER, { version = 'v0.22.0' })

    assert.equals('/opt/rift/versions/gopls/v0.22.0/gopls', server_bin)
    assert.equals(0, #argvs, 'a cached pin still built')
    assert.equals(
      'versions/gopls/v0.23.0/gopls',
      vim.uv.fs_readlink(cache .. '/bin/linux-amd64/gopls')
    )
  end)

  it('builds a pinned version into its own directory, leaving the link alone', function()
    local argvs
    argvs, restore = stub_build({ produce = true })

    vim.fn.mkdir(cache .. '/bin/linux-amd64/versions/gopls/v0.23.0', 'p')
    vim.fn.writefile({ '#!/fake' }, cache .. '/bin/linux-amd64/versions/gopls/v0.23.0/gopls')
    assert(provision.link(cache .. '/bin/linux-amd64/gopls', 'versions/gopls/v0.23.0/gopls'))

    local server_bin, err = provision.ensure(cfg(), APP, ADAPTER, { version = 'v0.22.0' })

    assert.is_nil(err)
    assert.equals('/opt/rift/versions/gopls/v0.22.0/gopls', server_bin)
    assert.equals(1, #argvs, 'a missing pin was not built')
    assert.equals(
      'versions/gopls/v0.23.0/gopls',
      vim.uv.fs_readlink(cache .. '/bin/linux-amd64/gopls')
    )
  end)

  describe('update()', function()
    it('builds and relinks when the proxy has a newer version', function()
      local argvs
      argvs, restore = stub_build({ produce = true })

      vim.fn.mkdir(cache .. '/bin/linux-amd64/versions/gopls/v0.22.0', 'p')
      vim.fn.writefile({ '#!/fake' }, cache .. '/bin/linux-amd64/versions/gopls/v0.22.0/gopls')
      assert(provision.link(cache .. '/bin/linux-amd64/gopls', 'versions/gopls/v0.22.0/gopls'))

      local result, err = provision.update(cfg(), APP, ADAPTER)

      assert.is_nil(err)
      assert.is_true(result.changed)
      assert.equals('v0.23.0', result.tag)
      assert.equals(1, #argvs)
      assert.equals(
        'versions/gopls/v0.23.0/gopls',
        vim.uv.fs_readlink(cache .. '/bin/linux-amd64/gopls')
      )
    end)

    it('builds nothing when the link is already on the newest version', function()
      local argvs
      argvs, restore = stub_build({ produce = true })

      vim.fn.mkdir(cache .. '/bin/linux-amd64/versions/gopls/v0.23.0', 'p')
      vim.fn.writefile({ '#!/fake' }, cache .. '/bin/linux-amd64/versions/gopls/v0.23.0/gopls')
      assert(provision.link(cache .. '/bin/linux-amd64/gopls', 'versions/gopls/v0.23.0/gopls'))

      local result, err = provision.update(cfg(), APP, ADAPTER)

      assert.is_nil(err)
      assert.is_false(result.changed)
      assert.equals('v0.23.0', result.tag)
      assert.equals(0, #argvs, 'an up-to-date server was built again')
    end)
  end)

  it('reports a failed build and leaves no half-built version behind', function()
    _, restore = stub_build({ code = 1, stderr = 'go: module lookup disabled' })

    local server_bin, err = provision.ensure(cfg(), APP, ADAPTER)

    assert.is_nil(server_bin)
    assert.is_truthy(err:match('module lookup disabled'), err)
    assert.same(
      {},
      vim.fn.readdir(cache .. '/bin/linux-amd64/versions/gopls'),
      'a failed build left a directory behind'
    )
  end)

  it('reports a build that exits 0 but produces nothing', function()
    _, restore = stub_build({ produce = false })

    local server_bin, err = provision.ensure(cfg(), APP, ADAPTER)

    assert.is_nil(server_bin)
    assert.is_truthy(err:match('produced no `gopls`'), err)
  end)

  it('refuses a descriptor with no module', function()
    _, restore = stub_build({ produce = true })

    local adapter = vim.deepcopy(ADAPTER)
    adapter.provision.module = nil

    local server_bin, err = provision.ensure(cfg(), APP, adapter)

    assert.is_nil(server_bin)
    assert.is_truthy(err:match('incomplete go_install'), err)
  end)
end)
