--- LLVM's arm64 clangd (RIFT-11, P3): the asset and members, the digest from
--- the API or the release page, and the stream, run for real against a small
--- tarball on disk.
local llvm = require('rift.provision.llvm_clangd')
local provision = require('rift.provision')
local run = require('rift.run')

local H = require('tests.helpers')
local HEX = string.rep('ab', 32)

describe('rift.provision.llvm_clangd', function()
  local cache, original_cache_dir, original_fetch, original_url

  before_each(function()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir, original_fetch, original_url = run.cache_dir, provision.fetch, llvm.url
    run.cache_dir = function()
      return cache
    end
  end)

  after_each(function()
    run.cache_dir, provision.fetch, llvm.url = original_cache_dir, original_fetch, original_url
    vim.fn.delete(cache, 'rf')
  end)

  describe('names', function()
    it('takes the arm64 tarball of the llvmorg tag, by exact name', function()
      assert.equals('LLVM-22.1.6-Linux-ARM64.tar.xz', llvm.asset('22.1.6'))
      assert.equals(
        'https://github.com/llvm/llvm-project/releases/download/llvmorg-22.1.6/'
          .. 'LLVM-22.1.6-Linux-ARM64.tar.xz',
        llvm.url('22.1.6')
      )
    end)

    it('keeps only clangd and its headers', function()
      assert.same({
        'LLVM-22.1.6-Linux-ARM64/bin/clangd',
        'LLVM-22.1.6-Linux-ARM64/lib/clang/22/include',
      }, llvm.members('22.1.6'))
      assert.is_nil(llvm.major('latest'))
    end)

    it('lives under bin/linux-arm64, whatever the image', function()
      assert.equals(cache .. '/bin/linux-arm64/versions/clangd/llvm/22.1.6', llvm.dir('22.1.6'))
    end)
  end)

  describe('digest()', function()
    local function api_body(digest)
      return vim.json.encode({
        assets = {
          {
            name = 'LLVM-22.1.6-Linux-ARM64.tar.xz.jsonl',
            digest = 'sha256:' .. string.rep('0', 64),
          },
          { name = 'LLVM-22.1.6-Linux-ARM64.tar.xz', digest = digest },
        },
      })
    end

    it("reads the exact asset's digest from the REST API", function()
      local asked = {}
      provision.fetch = function(url)
        asked[#asked + 1] = url
        return api_body('sha256:' .. HEX:upper())
      end

      assert.equals(HEX, llvm.digest('22.1.6'))
      assert.same(
        { 'https://api.github.com/repos/llvm/llvm-project/releases/tags/llvmorg-22.1.6' },
        asked
      )
    end)

    it('falls back to the release page when the API refuses', function()
      provision.fetch = function(url)
        if url:match('api%.github%.com') then
          return nil, 'fetching failed: The requested URL returned error: 403'
        end
        return '<a href="/llvm/llvm-project/releases/download/llvmorg-22.1.6/'
          .. 'LLVM-22.1.6-Linux-ARM64.tar.xz">x</a> sha256:'
          .. HEX
      end

      assert.equals(HEX, llvm.digest('22.1.6'))
    end)

    it('refuses when neither gives one', function()
      provision.fetch = function(url)
        if url:match('api%.github%.com') then
          return api_body(nil)
        end
        return '<html>reshaped</html>'
      end

      local hex, err = llvm.digest('22.1.6')
      assert.is_nil(hex)
      assert.is_truthy(err:match('cannot verify LLVM%-22%.1%.6%-Linux%-ARM64%.tar%.xz'), err)
    end)

    it('does not take a neighbour for the asset', function()
      local hex, err = llvm.parse_api_digest(api_body(nil), 'LLVM-22.1.6-Linux-ARM64.tar.xz')
      assert.is_nil(hex)
      assert.is_truthy(err:match('no sha256'), err)
    end)
  end)

  describe('the stream', function()
    local tools_ok = vim.fn.executable('curl') == 1
      and vim.fn.executable('tar') == 1
      and vim.fn.executable('xz') == 1
      and llvm.sha_command() ~= nil

    --- A miniature release tarball on disk, served as a file:// URL.
    local function fake_release(tag, opts)
      opts = opts or {}
      local src = vim.fn.tempname()
      local top = src .. '/' .. llvm.top(tag)
      vim.fn.mkdir(top .. '/bin', 'p')
      vim.fn.mkdir(top .. '/lib/clang/22/include', 'p')
      vim.fn.mkdir(top .. '/lib/libLLVM', 'p')
      vim.fn.writefile({ '#!/bin/sh' }, top .. '/bin/clangd')
      vim.fn.writefile({ '#!/bin/sh' }, top .. '/bin/clang')
      vim.fn.writefile({ 'typedef int x;' }, top .. '/lib/clang/22/include/stddef.h')
      vim.fn.writefile({ 'big' }, top .. '/lib/libLLVM/libLLVM.a')
      local tarball = src .. '/' .. llvm.asset(tag)
      vim.fn.system({ 'tar', '-cJf', tarball, '-C', src, llvm.top(tag) })
      local sha = vim.fn.system(vim.list_extend(vim.deepcopy(llvm.sha_command()), { tarball }))
      llvm.url = function()
        return 'file://' .. tarball
      end
      provision.fetch = function()
        return vim.json.encode({
          assets = {
            { name = llvm.asset(tag), digest = 'sha256:' .. (opts.digest or sha:match('^(%x+)')) },
          },
        })
      end
      return src
    end

    it('keeps only clangd and its headers, verified, under the version dir', function()
      if not tools_ok then
        pending('needs curl, tar, xz and shasum or sha256sum')
        return
      end
      local src = fake_release('22.1.6')

      local dir, err = llvm.ensure_version('22.1.6')

      assert.is_nil(err)
      assert.equals(llvm.dir('22.1.6'), dir)
      assert.equals(1, vim.fn.executable(dir .. '/bin/clangd'))
      assert.equals(1, vim.fn.filereadable(dir .. '/lib/clang/22/include/stddef.h'))
      assert.equals(0, vim.fn.filereadable(dir .. '/bin/clang'))
      assert.equals(0, vim.fn.isdirectory(dir .. '/lib/libLLVM'))
      -- Nothing left behind: no staging directory, digest or FIFO.
      assert.same({ '22.1.6' }, vim.fn.readdir(vim.fs.dirname(dir)))
      assert.same({ 'bin', 'lib' }, vim.fn.readdir(dir))
      vim.fn.delete(src, 'rf')
    end)

    it('discards everything when the digest does not match', function()
      if not tools_ok then
        pending('needs curl, tar, xz and shasum or sha256sum')
        return
      end
      local src = fake_release('22.1.6', { digest = HEX })

      local dir, err = llvm.ensure_version('22.1.6')

      assert.is_nil(dir)
      assert.is_truthy(err:match('rejected'), err)
      assert.same({}, vim.fn.readdir(vim.fs.dirname(llvm.dir('22.1.6'))))
      vim.fn.delete(src, 'rf')
    end)

    it('is one stat once installed, and a dry run starts nothing', function()
      vim.fn.mkdir(llvm.dir('22.1.6') .. '/bin', 'p')
      vim.fn.writefile({}, llvm.dir('22.1.6') .. '/bin/clangd')
      provision.fetch = function()
        error('no network on the hot path')
      end

      assert.equals(llvm.dir('22.1.6'), llvm.ensure_version('22.1.6'))
      local dir, err = llvm.ensure_version('23.1.0', { dry_run = true })
      assert.is_nil(dir)
      assert.is_truthy(err:match('23%.1%.0'), err)
    end)

    it('passes the URL, directories and members as arguments, not in the script', function()
      local argv = llvm.stream_argv('22.1.6', '/s t/x', '/s t/x.sha256', {
        xz = true,
        sha = { 'sha256sum' },
      })
      assert.equals('sh', argv[1])
      assert.equals('-c', argv[2])
      assert.is_nil(argv[3]:find('/s t/', 1, true))
      assert.is_truthy(argv[3]:find('xz -dc -T0', 1, true))
      assert.same({
        llvm.url('22.1.6'),
        '/s t/x',
        '/s t/x.sha256',
        'LLVM-22.1.6-Linux-ARM64/bin/clangd',
        'LLVM-22.1.6-Linux-ARM64/lib/clang/22/include',
      }, vim.list_slice(argv, 5))

      local plain = llvm.stream_argv('22.1.6', '/t', '/t.sha', { xz = false, sha = { 'shasum' } })
      assert.is_truthy(plain[3]:find('tar -xJ', 1, true))
    end)
  end)
end)

describe('rift.provision.llvm_clangd as a delivery kind (P4)', function()
  local runtime = require('rift.provision.runtime')
  local cache, saved

  local APP = {
    id = 'x',
    name = 'app',
    image = 'sha256:' .. string.rep('a', 64),
    image_ref = 'gcc:14',
    running = true,
    user = '',
    env = {},
    workdir = '/src',
    mounts = {},
    platform = 'linux/amd64',
  }
  local ADAPTER = {
    name = 'clangd',
    languages = { 'c' },
    provision = { kind = 'release_dir', repo = 'clangd/clangd', bin = 'clangd' },
    provision_for = function()
      return llvm.DESCRIPTOR
    end,
  }

  before_each(function()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    saved = {
      cache_dir = run.cache_dir,
      ensure_version = llvm.ensure_version,
      runtime_ensure = runtime.ensure,
      github_latest = provision.github_latest,
    }
    run.cache_dir = function()
      return cache
    end
    -- A version "installed" by writing its marker, as the stream would.
    llvm.ensure_version = function(tag, opts)
      local dir = llvm.dir(tag)
      if not vim.uv.fs_stat(dir .. '/bin/clangd') then
        if opts and opts.dry_run then
          return nil, 'no clangd ' .. tag
        end
        vim.fn.mkdir(dir .. '/bin', 'p')
        vim.fn.writefile({}, dir .. '/bin/clangd')
      end
      return dir
    end
    runtime.ensure = function()
      return cache .. '/bin/linux-arm64/rt/2c7d65beae86'
    end
  end)

  after_each(function()
    run.cache_dir = saved.cache_dir
    llvm.ensure_version = saved.ensure_version
    runtime.ensure = saved.runtime_ensure
    provision.github_latest = saved.github_latest
    vim.fn.delete(cache, 'rf')
  end)

  it('returns the loader as the entrypoint, with the launcher and mounts', function()
    provision.github_latest = function(repo)
      assert.equals('clangd/clangd', repo)
      return '22.1.6'
    end

    local bin, err, extra = provision.ensure(H.cfg(), APP, ADAPTER, { root = '/proj' })

    assert.is_nil(err)
    assert.equals('/opt/rift-rt/ld-linux-aarch64.so.1', bin)
    assert.equals('/opt/rift-llvm/bin/clangd', extra.args[3])
    assert.equals('--resource-dir=/opt/rift-llvm/lib/clang/22', extra.args[4])
    assert.same({
      { source = llvm.dir('22.1.6'), dst = '/opt/rift-llvm', readonly = true },
      {
        source = cache .. '/bin/linux-arm64/rt/2c7d65beae86',
        dst = '/opt/rift-rt',
        readonly = true,
      },
    }, extra.mounts)
    -- `latest` moved the shared link, so the next start asks nothing.
    assert.equals(llvm.dir('22.1.6'), vim.uv.fs_realpath(llvm.link()))
  end)

  it('answers from the shared link without the network', function()
    llvm.ensure_version('22.1.6')
    vim.uv.fs_symlink('versions/clangd/llvm/22.1.6', llvm.link())
    provision.github_latest = function()
      error('no network on the hot path')
    end

    local bin, err, extra = provision.ensure(H.cfg(), APP, ADAPTER, { root = '/proj' })

    assert.is_nil(err)
    assert.equals('/opt/rift-rt/ld-linux-aarch64.so.1', bin)
    assert.equals(llvm.dir('22.1.6'), extra.mounts[1].source)
  end)

  it('runs a pin from its own directory and leaves the shared link alone', function()
    provision.github_latest = function()
      error('a pin needs no lookup')
    end

    local _, err, extra =
      provision.ensure(H.cfg(), APP, ADAPTER, { root = '/proj', version = '21.1.8' })

    assert.is_nil(err)
    assert.equals(llvm.dir('21.1.8'), extra.mounts[1].source)
    assert.equals('--resource-dir=/opt/rift-llvm/lib/clang/21', extra.args[4])
    assert.is_nil(vim.uv.fs_lstat(llvm.link()))
  end)

  it('says it is missing on a dry run, and fetches nothing', function()
    provision.github_latest = function()
      error('a dry run asks nothing')
    end

    local bin, err = provision.ensure(H.cfg(), APP, ADAPTER, { root = '/proj', dry_run = true })

    assert.is_nil(bin)
    assert.is_truthy(err:match('linux/arm64'), err)
  end)

  it('moves the shared link on :RiftUpdate', function()
    llvm.ensure_version('22.1.6')
    vim.uv.fs_symlink('versions/clangd/llvm/22.1.6', llvm.link())
    provision.github_latest = function(_, _, opts)
      assert.is_true(opts.force)
      return '23.1.0'
    end

    local update, err = provision.update(H.cfg(), APP, ADAPTER, {})

    assert.is_nil(err)
    assert.same({ changed = true, tag = '23.1.0' }, update)
    assert.equals(llvm.dir('23.1.0'), vim.uv.fs_realpath(llvm.link()))
  end)
end)
