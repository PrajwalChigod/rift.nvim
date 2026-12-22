--- rift's own arm64 runtime (RIFT-11, P2): the builder that copies it out
--- of a digest-pinned image, its staging and commit, and the one-stat hot
--- path.
local run = require('rift.run')
local runtime = require('rift.provision.runtime')
local H = require('tests.helpers')

local cfg = H.cfg
local index_of = H.index_of

---@param argv string[]
---@param flag string
---@return string?
local function value_of(argv, flag)
  local i = index_of(argv, flag)
  return i and argv[i + 1] or nil
end

describe('rift.provision.runtime', function()
  local cache, original_cache_dir, restore, _

  before_each(function()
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

  --- Fake `vim.system`: what `-v <dir>:/out` names is where `cp` would write.
  ---@param opts { files: string[]?, code: integer?, stderr: string? }
  local function stub_cp(opts)
    local original = vim.system
    local argvs = {}
    vim.system = function(argv)
      argvs[#argvs + 1] = argv
      for i, a in ipairs(argv) do
        local dir = a == '-v' and argv[i + 1]:match('^(.*):/out$')
        if dir then
          for _, file in ipairs(opts.files or runtime.files(opts.arch or 'arm64')) do
            vim.fn.writefile({ 'elf' }, dir .. '/' .. file)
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

  describe('the builder', function()
    it('copies the loader and libraries out of the digest-pinned image', function()
      local argv = runtime.builder_argv(cfg(), '/proj', '/stage')

      assert.equals('linux/arm64', value_of(argv, '--platform'))
      assert.equals('cp', value_of(argv, '--entrypoint'))
      local image_at = index_of(argv, runtime.reference())
      assert.is_truthy(image_at, vim.inspect(argv))
      assert.is_truthy(runtime.reference():match('^debian:bookworm%-slim@sha256:%x+$'))

      -- `cp -L <six files> /out/`, following the image's own symlinks.
      local args = vim.list_slice(argv, image_at + 1)
      assert.equals('-L', args[1])
      assert.equals('/out/', args[#args])
      assert.same(
        vim.tbl_map(function(f)
          return '/usr/lib/aarch64-linux-gnu/' .. f
        end, runtime.files('arm64')),
        vim.list_slice(args, 2, #args - 1)
      )
      assert.equals('ld-linux-aarch64.so.1', runtime.files('arm64')[1])
      for _, lib in ipairs({ 'libstdc++.so.6', 'libz.so.1', 'libdl.so.2', 'libpthread.so.0' }) do
        assert.is_true(vim.tbl_contains(runtime.files('arm64'), lib), lib)
      end

      assert.equals('/stage:/out', value_of(argv, '-v'))
      assert.is_truthy(vim.tbl_contains(argv, 'rift.kind=build'))
      -- As the developer: a root-owned file in the cache is one rift cannot
      -- replace or remove.
      assert.equals(
        string.format('%d:%d', vim.uv.getuid(), vim.uv.getgid()),
        value_of(argv, '--user')
      )
    end)
  end)

  describe('ensure()', function()
    it('lands under bin/linux-arm64/rt/<digest prefix>, whatever the image', function()
      local argvs
      argvs, restore = stub_cp({})

      local dir, err = runtime.ensure(cfg(), '/proj')

      assert.is_nil(err)
      local prefix = runtime.DIGEST:match('^sha256:(%x+)$'):sub(1, 12)
      assert.equals(cache .. '/bin/linux-arm64/rt/' .. prefix, dir)
      assert.equals(1, #argvs)
      for _, file in ipairs(runtime.files('arm64')) do
        assert.is_truthy(vim.uv.fs_stat(dir .. '/' .. file), file)
      end
      assert.is_truthy(vim.uv.fs_stat(dir .. '/node'))
      assert.is_truthy(vim.uv.fs_stat(dir .. '/execpath.js'))
      -- Nothing left behind but the runtime itself.
      assert.same({ prefix }, vim.fn.readdir(cache .. '/bin/linux-arm64/rt'))
    end)

    it('makes the loader executable and every file read-only', function()
      _, restore = stub_cp({})

      local dir = assert(runtime.ensure(cfg(), '/proj'))

      local loader = assert(vim.uv.fs_stat(dir .. '/' .. runtime.loader('arm64'))).mode
      assert.equals(365, bit.band(loader, 511)) -- 0555
      local libc = assert(vim.uv.fs_stat(dir .. '/libc.so.6')).mode
      assert.equals(292, bit.band(libc, 511)) -- 0444
    end)

    it('is one stat once it is there: no container', function()
      _, restore = stub_cp({})
      local first = assert(runtime.ensure(cfg(), '/proj'))
      restore()

      local argvs
      argvs, restore = stub_cp({})
      local second = runtime.ensure(cfg(), '/other')

      assert.equals(first, second)
      assert.equals(0, #argvs)
    end)

    it("builds amd64's for an amd64 image's Node, from the same pinned index", function()
      local argvs
      argvs, restore = stub_cp({ arch = 'amd64' })

      local dir, err = runtime.ensure(cfg(), '/proj', { arch = 'amd64' })

      assert.is_nil(err)
      assert.equals(runtime.dir('amd64'), dir)
      assert.is_truthy(dir:find('/bin/linux-amd64/rt/', 1, true))
      assert.equals('linux/amd64', value_of(argvs[1], '--platform'))
      assert.is_true(vim.tbl_contains(argvs[1], '/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2'))
      local wrapper = 'exec /opt/rift-rt/ld-linux-x86-64.so.2 --library-path /opt/rift-rt '
        .. '/opt/rift/node-gnu "$@"'
      assert.same({ '#!/bin/sh', wrapper }, vim.fn.readfile(dir .. '/node'))
      assert.same(
        { "process.execPath = '/opt/rift-rt/node';" },
        vim.fn.readfile(dir .. '/execpath.js')
      )
      assert.equals(365, bit.band(assert(vim.uv.fs_stat(dir .. '/node')).mode, 511))
    end)

    it('says it is missing on a dry run, and starts nothing', function()
      local argvs
      argvs, restore = stub_cp({})

      local dir, err = runtime.ensure(cfg(), '/proj', { dry_run = true })

      assert.is_nil(dir)
      assert.is_truthy(err:match('runtime'), err)
      assert.equals(0, #argvs)
    end)

    it('refuses, keeping nothing, when the image lacks a file', function()
      _, restore = stub_cp({ files = { 'ld-linux-aarch64.so.1', 'libc.so.6' } })

      local dir, err = runtime.ensure(cfg(), '/proj')

      assert.is_nil(dir)
      assert.is_truthy(err:match('libstdc%+%+%.so%.6'), err)
      assert.is_nil(vim.uv.fs_stat(runtime.dir('arm64')))
      assert.same({}, vim.fn.readdir(cache .. '/bin/linux-arm64/rt'))
    end)

    it('passes on why the copy failed, keeping nothing', function()
      _, restore = stub_cp({ files = {}, code = 125, stderr = 'manifest unknown\n' })

      local dir, err = runtime.ensure(cfg(), '/proj')

      assert.is_nil(dir)
      assert.is_truthy(err:match('manifest unknown'), err)
      assert.same({}, vim.fn.readdir(cache .. '/bin/linux-arm64/rt'))
    end)
  end)
end)
