--- The `npm_binary` delivery kind: a native binary published on npm, linked
--- together with the data files it reads from beside itself.
local npm_binary = require('rift.provision.npm_binary')
local provision = require('rift.provision')
local run = require('rift.run')
local H = require('tests.helpers')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'web-app-1',
  image = 'sha256:' .. string.rep('a', 64),
  image_ref = 'web:latest',
  running = true,
  user = '',
  env = { 'PATH=/usr/bin:/bin' },
  workdir = '/app',
  mounts = {},
  platform = 'linux/arm64',
}

local DESC = {
  kind = 'npm_binary',
  npm = '@typescript/typescript-linux-%s',
  version_from = 'typescript',
  dir = 'ts',
  subdir = 'lib',
  bin = 'tsc',
}

local ADAPTER = {
  name = 'tsc',
  languages = { 'javascript' },
  filetypes = { 'typescript' },
  requires = {},
  provision = DESC,
}

local ARM =
  { id = 'linux/arm64', os = 'linux', arch = 'arm64', arch_name = 'aarch64', arch_npm = 'arm64' }
local AMD =
  { id = 'linux/amd64', os = 'linux', arch = 'amd64', arch_name = 'x86_64', arch_npm = 'x64' }

local cfg = H.cfg

describe('rift.provision.npm_binary', function()
  describe('package_name()', function()
    it('uses the npm spelling of the architecture', function()
      assert.equals('@typescript/typescript-linux-arm64', npm_binary.package_name(DESC, ARM))
      assert.equals('@typescript/typescript-linux-x64', npm_binary.package_name(DESC, AMD))
    end)
  end)

  describe('server_bin()', function()
    it('puts the binary inside its directory, not at the mount root', function()
      -- The whole reason this kind exists: `tsc` reads bundled `.d.ts` files
      -- from beside itself and panics when they are missing, so the package
      -- directory is the mount point.
      assert.equals('/opt/rift/ts/tsc', npm_binary.server_bin(DESC))
    end)
  end)
end)

describe('rift.provision.ensure(npm_binary)', function()
  local cache, original_cache_dir, original_exec, restore

  --- Stub the registry lookup `js_bundle.resolve` performs through
  --- `provision.exec`, answering with a version and a tarball URL.
  ---@param version string
  local function stub_registry(version)
    provision.exec = function(argv)
      local url = argv[#argv]
      return vim.json.encode({
        version = version,
        dist = { tarball = url .. '/-/pkg-' .. version .. '.tgz' },
      }),
        0,
        ''
    end
  end

  --- Stub the download/extract pair so a real package appears on disk.
  ---@param opts { produce: boolean? }
  local function stub_fetch(opts)
    local original_download, original_extract = provision.download, provision.extract
    local extracted

    provision.download = function(_, dest)
      vim.fn.mkdir(vim.fs.dirname(dest), 'p')
      vim.fn.writefile({ 'tarball' }, dest)
      return true, nil
    end

    provision.extract = function(_, dir)
      extracted = dir
      if opts.produce then
        vim.fn.mkdir(dir .. '/lib', 'p')
        vim.fn.writefile({ 'binary' }, dir .. '/lib/tsc')
        -- The data files the binary refuses to start without.
        vim.fn.writefile({ 'declare var x: any;' }, dir .. '/lib/lib.d.ts')
      else
        vim.fn.mkdir(dir, 'p')
      end
      return true, nil
    end

    return function()
      provision.download, provision.extract = original_download, original_extract
      return extracted
    end
  end

  before_each(function()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
    original_exec = provision.exec
    stub_registry('7.0.2')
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

  it('installs the package and returns the in-container path', function()
    restore = stub_fetch({ produce = true })

    local server_bin, err = provision.ensure(cfg(), APP, ADAPTER)

    assert.is_nil(err)
    assert.equals('/opt/rift/ts/tsc', server_bin)
  end)

  it('links the package directory, relatively, so it resolves in the container', function()
    restore = stub_fetch({ produce = true })

    provision.ensure(cfg(), APP, ADAPTER)

    local link = cache .. '/bin/linux-arm64/ts'
    assert.equals('versions/tsc/7.0.2/lib', vim.uv.fs_readlink(link))

    -- The binary and its data files are siblings through the link, which is
    -- the arrangement the binary insists on.
    assert.equals(1, vim.fn.filereadable(link .. '/tsc'))
    assert.equals(1, vim.fn.filereadable(link .. '/lib.d.ts'))
  end)

  it('extracts into a directory of its own, then moves it into place', function()
    local finish = stub_fetch({ produce = true })

    local server_bin = provision.ensure(cfg(), APP, ADAPTER)
    local extracted = finish()

    assert.equals('/opt/rift/ts/tsc', server_bin)
    assert.equals(
      string.format('%s/bin/linux-arm64/versions/tsc/.7.0.2.%d', cache, vim.fn.getpid()),
      extracted
    )
    assert.same({ '7.0.2' }, vim.fn.readdir(cache .. '/bin/linux-arm64/versions/tsc'))
  end)

  it('checks the tarball against the sha1 the registry publishes', function()
    provision.exec = function(argv)
      return vim.json.encode({
        version = '7.0.2',
        dist = { tarball = argv[#argv] .. '/-/pkg.tgz', shasum = 'feed' },
      }),
        0,
        ''
    end
    local sums
    local original_download = provision.download
    restore = stub_fetch({ produce = true })
    local stubbed = provision.download
    provision.download = function(url, dest, opts)
      sums = opts and opts.checksum
      return stubbed(url, dest, opts)
    end

    provision.ensure(cfg(), APP, ADAPTER)

    provision.download = original_download
    assert.same({ sha1 = 'feed' }, sums)
  end)

  it('asks the wrapper package for `latest`, not the platform package', function()
    local asked = {}
    provision.exec = function(argv)
      asked[#asked + 1] = argv[#argv]
      return vim.json.encode({
        version = '7.0.2',
        dist = { tarball = 'https://registry.npmjs.org/x/-/x-7.0.2.tgz' },
      }),
        0,
        ''
    end
    restore = stub_fetch({ produce = true })

    provision.ensure(cfg(), APP, ADAPTER)

    -- Nobody pins `@typescript/typescript-linux-arm64`; they pin
    -- `typescript`, and the platform packages ship in lockstep with it.
    assert.is_truthy(asked[1]:match('/typescript/latest$'), asked[1])
    assert.is_truthy(asked[2]:match('typescript%-linux%-arm64/7%.0%.2$'), asked[2])
  end)

  it('installs a pinned version into its own directory, leaving the link alone', function()
    restore = stub_fetch({ produce = true })
    provision.ensure(cfg(), APP, ADAPTER)

    local server_bin, err = provision.ensure(cfg(), APP, ADAPTER, { version = '7.0.1' })

    assert.is_nil(err)
    assert.equals('/opt/rift/versions/tsc/7.0.1/lib/tsc', server_bin)
    -- What every other project on this machine runs.
    assert.equals('versions/tsc/7.0.2/lib', vim.uv.fs_readlink(cache .. '/bin/linux-arm64/ts'))
  end)

  it('does not fetch again once the binary is cached', function()
    restore = stub_fetch({ produce = true })
    provision.ensure(cfg(), APP, ADAPTER)

    local downloads = 0
    provision.download = function()
      downloads = downloads + 1
      return true, nil
    end

    assert.equals('/opt/rift/ts/tsc', provision.ensure(cfg(), APP, ADAPTER))
    assert.equals(0, downloads, 'the hot path hit the network')
  end)

  it('runs a pinned version already extracted, without the registry', function()
    restore = stub_fetch({ produce = true })
    provision.ensure(cfg(), APP, ADAPTER)
    local dir = cache .. '/bin/linux-arm64/versions/tsc/7.0.1/lib'
    vim.fn.mkdir(dir, 'p')
    vim.fn.writefile({ 'binary' }, dir .. '/tsc')

    local downloads = 0
    provision.download = function()
      downloads = downloads + 1
      return true, nil
    end

    assert.equals(
      '/opt/rift/versions/tsc/7.0.1/lib/tsc',
      provision.ensure(cfg(), APP, ADAPTER, { version = '7.0.1' })
    )
    assert.equals(0, downloads)
    assert.equals('versions/tsc/7.0.2/lib', vim.uv.fs_readlink(cache .. '/bin/linux-arm64/ts'))
  end)

  describe('update()', function()
    it('downloads and relinks when the registry has a newer version', function()
      restore = stub_fetch({ produce = true })
      local dir = cache .. '/bin/linux-arm64/versions/tsc/7.0.1/lib'
      vim.fn.mkdir(dir, 'p')
      vim.fn.writefile({ 'binary' }, dir .. '/tsc')
      assert(provision.link(cache .. '/bin/linux-arm64/ts', 'versions/tsc/7.0.1/lib'))

      local result, err = provision.update(cfg(), APP, ADAPTER)

      assert.is_nil(err)
      assert.is_true(result.changed)
      assert.equals('7.0.2', result.tag)
      assert.equals('versions/tsc/7.0.2/lib', vim.uv.fs_readlink(cache .. '/bin/linux-arm64/ts'))
    end)

    it('downloads nothing when the link is already on the newest version', function()
      restore = stub_fetch({ produce = true })
      provision.ensure(cfg(), APP, ADAPTER)

      local downloads = 0
      provision.download = function()
        downloads = downloads + 1
        return true, nil
      end

      local result, err = provision.update(cfg(), APP, ADAPTER)

      assert.is_nil(err)
      assert.is_false(result.changed)
      assert.equals('7.0.2', result.tag)
      assert.equals(0, downloads)
    end)
  end)

  it('refuses a package that does not contain the binary it declares', function()
    restore = stub_fetch({ produce = false })

    local server_bin, err = provision.ensure(cfg(), APP, ADAPTER)

    assert.is_nil(server_bin)
    assert.is_truthy(err:match('does not contain lib/tsc'), err)
    assert.equals(0, vim.fn.filereadable(cache .. '/bin/linux-arm64/ts/tsc'))
  end)

  it('refuses an incomplete descriptor', function()
    restore = stub_fetch({ produce = true })

    local adapter = vim.deepcopy(ADAPTER)
    adapter.provision.subdir = nil

    local server_bin, err = provision.ensure(cfg(), APP, adapter)

    assert.is_nil(server_bin)
    assert.is_truthy(err:match('incomplete npm_binary'), err)
  end)
end)
