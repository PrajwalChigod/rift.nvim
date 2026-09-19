local provision = require('rift.provision')
local run = require('rift.run')
local static_binary = require('rift.provision.static_binary')
local H = require('tests.helpers')

local APP = {
  id = '3f2a9c1b7e44',
  image = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  platform = 'linux/arm64',
}

local ADAPTER = {
  name = 'ty',
  provision = {
    kind = 'static_binary',
    repo = 'astral-sh/ty',
    asset = 'ty-%s-unknown-linux-musl.tar.gz',
    bin = 'ty',
  },
}

local ARM =
  { id = 'linux/arm64', os = 'linux', arch = 'arm64', arch_name = 'aarch64', arch_npm = 'arm64' }
local AMD =
  { id = 'linux/amd64', os = 'linux', arch = 'amd64', arch_name = 'x86_64', arch_npm = 'x64' }

local cfg = H.cfg

local scratch = H.scratch

describe('rift.provision', function()
  local cache, fixtures, original_cache_dir, original_system, calls

  --- Build `<fixtures>/<name>` as a real tarball with `tar`, containing
  --- `<top>/<bin>` so the binary is one level down, as releases ship it.
  ---@param name string archive file name
  ---@param top string top-level directory inside the archive
  ---@param bin string
  ---@return string archive path
  local function fixture_tarball(name, top, bin)
    local src = scratch()
    vim.fn.mkdir(src .. '/' .. top, 'p')
    vim.fn.writefile({ '#!/bin/sh', 'echo ' .. bin }, src .. '/' .. top .. '/' .. bin)
    local archive = fixtures .. '/' .. name
    local r = original_system({ 'tar', '-czf', archive, '-C', src, top }):wait()
    assert.equals(0, r.code, r.stderr)
    return archive
  end

  --- Stub `vim.system` for network calls only: a release lookup answers
  --- `tag`, a download copies `archive` into place. tar/unzip run for real.
  ---@param opts { tag: string?, archive: string?, fail_download: boolean? }
  local function stub_network(opts)
    vim.system = function(argv, ...)
      if argv[1] ~= 'curl' then
        return original_system(argv, ...)
      end
      calls[#calls + 1] = argv
      local code, stdout = 0, ''
      local dest
      for i, a in ipairs(argv) do
        if a == '-o' then
          dest = argv[i + 1]
        end
      end
      if dest then
        if opts.fail_download or not opts.archive then
          code = 22
        else
          vim.fn.mkdir(vim.fs.dirname(dest), 'p')
          vim.uv.fs_copyfile(opts.archive, dest)
        end
      else
        stdout = vim.json.encode({ tag_name = opts.tag or 'v0.0.0' })
      end
      return {
        wait = function()
          return { code = code, stdout = stdout, stderr = code == 0 and '' or 'curl: (22)' }
        end,
      }
    end
  end

  local function curls()
    return calls
  end

  before_each(function()
    cache = scratch()
    fixtures = scratch()
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
    original_system = vim.system
    calls = {}
  end)

  after_each(function()
    vim.system = original_system
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
    vim.fn.delete(fixtures, 'rf')
  end)

  describe('platform() / bin_mount()', function()
    it('maps the two supported platforms', function()
      local p = provision.platform(APP)
      assert.same(ARM, p)
      assert.equals(cache .. '/bin/linux-arm64', provision.bin_mount(APP))

      local amd = vim.tbl_extend('force', APP, { platform = 'linux/amd64' })
      assert.same(AMD, provision.platform(amd))
      assert.equals(cache .. '/bin/linux-amd64', provision.bin_mount(amd))
    end)

    it('refuses an unsupported platform, naming it', function()
      local app = vim.tbl_extend('force', APP, { platform = 'linux/riscv64' })
      local dir, err = provision.bin_mount(app)
      assert.is_nil(dir)
      assert.is_truthy(err:find('linux/riscv64', 1, true))
      assert.is_truthy(err:find('linux/arm64, linux/amd64', 1, true))
    end)

    it('refuses an unknown platform rather than guessing', function()
      local app = vim.deepcopy(APP)
      app.platform = nil
      local dir, err = provision.bin_mount(app)
      assert.is_nil(dir)
      assert.is_truthy(err:find('could not be read', 1, true))
    end)
  end)

  describe('static_binary.asset_name()', function()
    local desc = ADAPTER.provision

    it('formats the arch name into the pattern', function()
      assert.equals(
        'ty-aarch64-unknown-linux-musl.tar.gz',
        static_binary.asset_name(desc, ARM, 'v1')
      )
      assert.equals(
        'ty-x86_64-unknown-linux-musl.tar.gz',
        static_binary.asset_name(desc, AMD, 'v1')
      )
    end)

    it('calls a function asset with the platform and tag', function()
      local fn_desc = {
        asset = function(p)
          return string.format('gopls_%s_%s_%s.zip', p.tag, p.os, p.arch)
        end,
      }
      assert.equals('gopls_v0.16_linux_arm64.zip', static_binary.asset_name(fn_desc, ARM, 'v0.16'))
      assert.equals('gopls_v0.16_linux_amd64.zip', static_binary.asset_name(fn_desc, AMD, 'v0.16'))
    end)
  end)

  describe('project_dirs()', function()
    local ROOT = '/Users/me/proj'

    it("returns every existing directory under the project's key, and no other's", function()
      local key = run.project_key(ROOT)
      local other = run.project_key(ROOT .. '-b')
      for _, dir in ipairs({
        'target/linux-arm64/' .. key,
        'target/linux-amd64/' .. key,
        'target/linux-arm64/' .. other,
        'index/' .. key,
        'index/' .. other,
        'state/dap/' .. key,
        'env/' .. key,
        'bin/linux-arm64',
      }) do
        vim.fn.mkdir(cache .. '/' .. dir, 'p')
      end
      -- A file under the key is not a directory rift made.
      vim.fn.mkdir(cache .. '/state/biome', 'p')
      vim.fn.writefile({}, cache .. '/state/biome/' .. key)

      local dirs = provision.project_dirs(ROOT)
      table.sort(dirs)

      assert.same({
        cache .. '/index/' .. key,
        cache .. '/state/dap/' .. key,
        cache .. '/target/linux-amd64/' .. key,
        cache .. '/target/linux-arm64/' .. key,
      }, dirs)
    end)

    it('is empty when nothing was created', function()
      assert.same({}, provision.project_dirs(ROOT))
    end)

    it('finds what project_dir created', function()
      local target = provision.project_dir('target', ROOT, 'linux-arm64')
      local index = provision.project_dir('index', ROOT)

      local dirs = provision.project_dirs(ROOT)
      table.sort(dirs)

      assert.same({ index, target }, dirs)
    end)
  end)

  describe('ensure()', function()
    it('downloads, extracts a nested binary, links it and returns the container path', function()
      local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
      stub_network({ tag = 'v0.0.79', archive = archive })

      local bin, err = provision.ensure(cfg(), APP, ADAPTER)

      assert.is_nil(err)
      assert.equals('/opt/rift/ty', bin)

      local link = cache .. '/bin/linux-arm64/ty'
      local target = vim.uv.fs_readlink(link)
      assert.equals('versions/ty/v0.0.79/ty-aarch64-unknown-linux-musl/ty', target)
      assert.is_nil(
        target:match('^/'),
        'link target must be relative: it is resolved in the container'
      )
      assert.equals(1, vim.fn.executable(link))
      assert.same({ '#!/bin/sh', 'echo ty' }, vim.fn.readfile(link))

      local stat = vim.uv.fs_stat(link)
      assert.equals(tonumber('755', 8), bit.band(stat.mode, tonumber('777', 8)))

      assert.equals(2, #curls())
      local lookup = curls()[1][#curls()[1]]
      assert.is_truthy(lookup:find('api.github.com/repos/astral-sh/ty/releases/latest', 1, true))
      assert.equals(
        'https://github.com/astral-sh/ty/releases/download/v0.0.79/'
          .. 'ty-aarch64-unknown-linux-musl.tar.gz',
        curls()[2][#curls()[2]]
      )
      -- transient download is gone, no temp link left behind
      assert.same({}, vim.fn.glob(cache .. '/downloads/*.tar.gz', false, true))
      assert.same({}, vim.fn.glob(cache .. '/bin/linux-arm64/.ty.tmp.*', false, true))
    end)

    it('is a single stat on the hot path: no network call', function()
      vim.fn.mkdir(cache .. '/bin/linux-arm64/versions/ty/v1', 'p')
      vim.fn.writefile({ 'bin' }, cache .. '/bin/linux-arm64/versions/ty/v1/ty')
      assert(provision.link(cache .. '/bin/linux-arm64/ty', 'versions/ty/v1/ty'))
      vim.system = function(argv)
        error('unexpected vim.system call: ' .. table.concat(argv, ' '))
      end

      local bin, err = provision.ensure(cfg(), APP, ADAPTER)

      assert.is_nil(err)
      assert.equals('/opt/rift/ty', bin)
    end)

    it('accepts a binary the developer placed by hand', function()
      vim.fn.mkdir(cache .. '/bin/linux-arm64', 'p')
      vim.fn.writefile({ 'bin' }, cache .. '/bin/linux-arm64/ty')
      vim.system = function(argv)
        error('unexpected vim.system call: ' .. table.concat(argv, ' '))
      end

      assert.equals('/opt/rift/ty', provision.ensure(cfg(), APP, ADAPTER))
    end)

    it('relinks a pinned version that is already extracted, without network', function()
      vim.fn.mkdir(cache .. '/bin/linux-arm64/versions/ty/v0.0.70', 'p')
      vim.fn.writefile({ 'old' }, cache .. '/bin/linux-arm64/versions/ty/v0.0.70/ty')
      vim.fn.mkdir(cache .. '/bin/linux-arm64/versions/ty/v0.0.79', 'p')
      vim.fn.writefile({ 'new' }, cache .. '/bin/linux-arm64/versions/ty/v0.0.79/ty')
      assert(provision.link(cache .. '/bin/linux-arm64/ty', 'versions/ty/v0.0.79/ty'))
      vim.system = function(argv)
        error('unexpected vim.system call: ' .. table.concat(argv, ' '))
      end

      assert.equals('/opt/rift/ty', provision.ensure(cfg(), APP, ADAPTER, { version = 'v0.0.70' }))
      assert.equals('versions/ty/v0.0.70/ty', vim.uv.fs_readlink(cache .. '/bin/linux-arm64/ty'))
    end)

    it('uses a pinned tag verbatim and skips the release lookup', function()
      local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
      stub_network({ archive = archive })

      assert.equals('/opt/rift/ty', provision.ensure(cfg(), APP, ADAPTER, { version = 'v0.0.70' }))

      assert.equals(1, #curls())
      assert.is_truthy(curls()[1][#curls()[1]]:find('/download/v0.0.70/', 1, true))
    end)

    it('reuses the cached latest tag within a day', function()
      local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
      vim.fn.mkdir(cache .. '/downloads/astral-sh', 'p')
      vim.fn.writefile({ 'v9.9.9' }, cache .. '/downloads/astral-sh/ty.latest')
      stub_network({ tag = 'SHOULD-NOT-BE-ASKED', archive = archive })

      provision.ensure(cfg(), APP, ADAPTER)

      assert.equals(1, #curls())
      assert.is_truthy(curls()[1][#curls()[1]]:find('/download/v9.9.9/', 1, true))
    end)

    it('replaces an existing link atomically', function()
      vim.fn.mkdir(cache .. '/bin/linux-arm64/versions/ty/old', 'p')
      vim.fn.writefile({ 'old' }, cache .. '/bin/linux-arm64/versions/ty/old/ty')
      local link = cache .. '/bin/linux-arm64/ty'
      assert(provision.link(link, 'versions/ty/old/ty'))

      vim.fn.mkdir(cache .. '/bin/linux-arm64/versions/ty/new', 'p')
      vim.fn.writefile({ 'new' }, cache .. '/bin/linux-arm64/versions/ty/new/ty')
      assert(provision.link(link, 'versions/ty/new/ty'))

      assert.equals('versions/ty/new/ty', vim.uv.fs_readlink(link))
      assert.same({ 'new' }, vim.fn.readfile(link))
      assert.same({ 'ty', 'versions' }, vim.fn.readdir(cache .. '/bin/linux-arm64'))
    end)

    it('reports a failed download with the URL and leaves no link', function()
      stub_network({ tag = 'v0.0.79', fail_download = true })
      local notified = {}
      local original_notify = vim.notify
      vim.notify = function(msg, level)
        notified[#notified + 1] = { msg = msg, level = level }
      end

      local bin, err = provision.ensure(cfg(), APP, ADAPTER)

      vim.notify = original_notify
      assert.is_nil(bin)
      assert.is_truthy(err:find('releases/download/v0.0.79/', 1, true))
      assert.equals(0, vim.fn.filereadable(cache .. '/bin/linux-arm64/ty'))
      assert.equals(vim.log.levels.ERROR, notified[#notified].level)
    end)

    it('reports an archive that lacks the binary', function()
      local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'not-ty')
      stub_network({ tag = 'v1', archive = archive })
      local original_notify = vim.notify
      vim.notify = function() end

      local bin, err = provision.ensure(cfg(), APP, ADAPTER)

      vim.notify = original_notify
      assert.is_nil(bin)
      assert.is_truthy(err:find('did not contain a `ty` binary', 1, true))
    end)

    it('delivers a bare gzipped executable under the name the adapter asked for', function()
      -- rust-analyzer publishes its server this way: one compressed file,
      -- no tarball around it, named for the target triple rather than the
      -- binary.
      local plain = fixtures .. '/rust-analyzer-aarch64-unknown-linux-gnu'
      vim.fn.writefile({ '#!/bin/sh', 'echo ra' }, plain)
      assert.equals(0, original_system({ 'gzip', '-f', plain }):wait().code)
      stub_network({ tag = '2026-09-07', archive = plain .. '.gz' })

      local bin, err = provision.ensure(cfg(), APP, {
        name = 'rust_analyzer',
        provision = {
          kind = 'static_binary',
          repo = 'rust-lang/rust-analyzer',
          asset = 'rust-analyzer-%s-unknown-linux-gnu.gz',
          bin = 'rust-analyzer',
        },
      })

      assert.is_nil(err)
      assert.equals('/opt/rift/rust-analyzer', bin)

      local link = cache .. '/bin/linux-arm64/rust-analyzer'
      assert.equals('versions/rust_analyzer/2026-09-07/rust-analyzer', vim.uv.fs_readlink(link))
      assert.same({ '#!/bin/sh', 'echo ra' }, vim.fn.readfile(link))
      assert.equals(1, vim.fn.executable(link))
      -- The staged `.gz` must not survive beside the binary it produced.
      assert.same({}, vim.fn.glob(cache .. '/bin/linux-arm64/versions/**/*.gz', false, true))
    end)

    it('refuses an unknown kind and an adapter without provision', function()
      local bin, err = provision.ensure(cfg(), APP, {
        name = 'x',
        provision = { kind = 'carrier_pigeon', bin = 'x' },
      })
      assert.is_nil(bin)
      assert.is_truthy(err:find('carrier_pigeon', 1, true))

      bin, err = provision.ensure(cfg(), APP, { name = 'y' })
      assert.is_nil(bin)
      assert.is_truthy(err:find('no provision', 1, true))
    end)
  end)
end)
