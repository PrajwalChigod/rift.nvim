--- The `js_bundle` delivery kind and the static Node it rests on.
---
--- Only `curl` is stubbed: `tar` runs for real against fixture archives, so
--- the layout these tests assert is the layout a container would see.
local js_bundle = require('rift.provision.js_bundle')
local node = require('rift.provision.node')
local provision = require('rift.provision')
local run = require('rift.run')
local H = require('tests.helpers')

local ARM =
  { id = 'linux/arm64', os = 'linux', arch = 'arm64', arch_name = 'aarch64', arch_npm = 'arm64' }
local AMD =
  { id = 'linux/amd64', os = 'linux', arch = 'amd64', arch_name = 'x86_64', arch_npm = 'x64' }

local APP = {
  id = '3f2a9c1b7e44',
  image = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  platform = 'linux/arm64',
}

local PKG = {
  kind = 'js_bundle',
  npm = 'pyright',
  entry = 'langserver.index.js',
  bin = 'node',
}

local function cfg()
  return { docker = { bin = 'docker', args = {} } }
end

local scratch = H.scratch

describe('rift.provision js_bundle', function()
  local cache, fixtures, original_system, original_cache_dir, original_libc
  local curls
  --- What `provision.libc` answers for the image: `gnu` unless a test says.
  local libc

  --- A tarball built with the real `tar`. `flag` is `-cJf` for xz.
  ---@param name string
  ---@param flag string
  ---@param top string top-level directory inside the archive
  ---@param files table<string, string> path under `top` -> contents
  ---@return string archive path
  local function tarball(name, flag, top, files)
    local src = scratch()
    for rel, contents in pairs(files) do
      local path = src .. '/' .. top .. '/' .. rel
      vim.fn.mkdir(vim.fs.dirname(path), 'p')
      vim.fn.writefile({ contents }, path)
    end
    local archive = fixtures .. '/' .. name
    local r = original_system({ 'tar', flag, archive, '-C', src, top }):wait()
    assert.equals(0, r.code, r.stderr)
    return archive
  end

  --- Serve `curl` from fixtures: a registry lookup answers JSON, a download
  --- copies the archive into place. Everything else runs for real.
  ---@param opts { registry: table?, archive: string?, fail: boolean? }
  local function stub_curl(opts)
    vim.system = function(argv, ...)
      if argv[1] ~= 'curl' then
        return original_system(argv, ...)
      end
      curls[#curls + 1] = argv

      local dest
      for i, a in ipairs(argv) do
        if a == '-o' then
          dest = argv[i + 1]
        end
      end

      local code, stdout = 0, ''
      if dest then
        if opts.fail or not opts.archive then
          code = 22
        else
          vim.fn.mkdir(vim.fs.dirname(dest), 'p')
          vim.uv.fs_copyfile(opts.archive, dest)
        end
      elseif opts.registry then
        stdout = vim.json.encode(opts.registry)
      else
        code = 22
      end

      return {
        wait = function()
          return { code = code, stdout = stdout, stderr = code == 0 and '' or 'curl: (22)' }
        end,
      }
    end
  end

  ---@param over table?
  ---@return table
  local function ctx(over)
    return vim.tbl_extend('force', {
      cfg = cfg(),
      app = APP,
      adapter = { name = 'pyright', provision = PKG },
      descriptor = PKG,
      platform = ARM,
      bin_dir = cache .. '/bin/linux-arm64',
      version = 'latest',
      downloads = cache .. '/downloads',
    }, over or {})
  end

  before_each(function()
    cache, fixtures = scratch(), scratch()
    vim.fn.mkdir(cache .. '/bin/linux-arm64', 'p')
    curls = {}
    libc = 'gnu'

    original_system = vim.system
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end

    -- Node follows the image's C library, and `provision.libc` is the one
    -- place that is decided (a probe container, which a unit test cannot
    -- run). Stubbed here; its own tests cover the probe.
    original_libc = provision.libc
    provision.libc = function()
      return libc
    end
  end)

  after_each(function()
    vim.system = original_system
    run.cache_dir = original_cache_dir
    provision.libc = original_libc
    vim.fn.delete(cache, 'rf')
    vim.fn.delete(fixtures, 'rf')
  end)

  --- The node tarball for a platform, shaped as nodejs.org ships it.
  local function node_tarball(arch)
    local top = string.format('node-v%s-linux-%s', node.VERSION, arch)
    return tarball(top .. '.tar.xz', '-cJf', top, { ['bin/node'] = '#!/bin/true' })
  end

  describe('node.url()', function()
    it('uses node own spelling of the architecture, not docker', function()
      assert.is_truthy(node.url(AMD, false):find('linux-x64.tar.xz', 1, true))
      assert.is_truthy(node.url(ARM, false):find('linux-arm64.tar.xz', 1, true))
    end)

    it('takes glibc builds from nodejs.org', function()
      local url = node.url(ARM, false)
      assert.is_truthy(url:find('https://nodejs.org/dist/', 1, true))
      assert.is_truthy(url:find(node.VERSION, 1, true))
    end)

    it('takes musl builds from unofficial-builds, which has both arches', function()
      for _, platform in ipairs({ ARM, AMD }) do
        local url = node.url(platform, true)
        assert.is_truthy(url:find('unofficial-builds.nodejs.org', 1, true))
        assert.is_truthy(url:find('-musl.tar.xz', 1, true))
      end
    end)

    it('has no build for an architecture rift cannot deliver', function()
      assert.is_nil(node.url({ id = 'linux/riscv64', arch = 'riscv64' }, false))
    end)
  end)

  describe('node.ensure()', function()
    it('extracts the tarball and links node at the mount root', function()
      stub_curl({ archive = node_tarball('arm64') })

      local bin, err = node.ensure(ctx())

      assert.is_nil(err)
      assert.equals(cache .. '/bin/linux-arm64/node', bin)
      -- relative, because the link is read inside the container where the
      -- host cache path does not exist
      assert.equals(
        'versions/node/gnu/' .. node.VERSION .. '/bin/node',
        vim.uv.fs_readlink(cache .. '/bin/linux-arm64/node')
      )
      assert.equals(1, vim.fn.filereadable(cache .. '/bin/linux-arm64/node'))
    end)

    it('takes the musl build when the image has a musl loader, keyed by libc', function()
      libc = 'musl'
      stub_curl({ archive = node_tarball('arm64') })

      local bin, err = node.ensure(ctx())

      assert.is_nil(err)
      assert.equals(cache .. '/bin/linux-arm64/node', bin)
      assert.is_truthy(curls[1][#curls[1]]:find('unofficial-builds.nodejs.org', 1, true))
      assert.equals(
        'versions/node/musl/' .. node.VERSION .. '/bin/node',
        vim.uv.fs_readlink(cache .. '/bin/linux-arm64/node')
      )
    end)

    it('does not hand a cached glibc node to a musl image', function()
      -- Install for a glibc image first, as a developer's other project
      -- would have. Then the same platform, same cache, a musl image: the
      -- hot path is a stat on that link, and without the libc check it
      -- would be reused and fail to exec in the container.
      stub_curl({ archive = node_tarball('arm64') })
      node.ensure(ctx())
      local before = #curls

      libc = 'musl'
      local bin, err = node.ensure(ctx())

      assert.is_nil(err)
      assert.equals(cache .. '/bin/linux-arm64/node', bin)
      assert.equals(before + 1, #curls)
      assert.equals(
        'versions/node/musl/' .. node.VERSION .. '/bin/node',
        vim.uv.fs_readlink(cache .. '/bin/linux-arm64/node')
      )
      -- The glibc build is still there for the next glibc project.
      assert.equals(
        1,
        vim.fn.filereadable(
          cache .. '/bin/linux-arm64/versions/node/gnu/' .. node.VERSION .. '/bin/node'
        )
      )
    end)

    it('makes it executable for whatever user the container runs as', function()
      stub_curl({ archive = node_tarball('arm64') })
      node.ensure(ctx())

      local stat = vim.uv.fs_stat(cache .. '/bin/linux-arm64/node')
      assert.equals(493, bit.band(stat.mode, 511)) -- 0755
    end)

    it('is a single stat on the second call: no network', function()
      stub_curl({ archive = node_tarball('arm64') })
      node.ensure(ctx())
      local before = #curls

      node.ensure(ctx())
      assert.equals(before, #curls)
    end)

    it('reports a failed download rather than leaving a broken link', function()
      stub_curl({ fail = true })

      local bin, err = node.ensure(ctx())

      assert.is_nil(bin)
      assert.is_truthy(err:find('download failed', 1, true))
      assert.equals(0, vim.fn.filereadable(cache .. '/bin/linux-arm64/node'))
    end)
  end)

  describe('entry_path()', function()
    it('is the in-container path, not a host one', function()
      assert.equals('/opt/rift/lib/js/pyright/langserver.index.js', js_bundle.entry_path(PKG))
    end)
  end)

  describe('resolve()', function()
    it('reads the version and tarball out of the registry', function()
      stub_curl({
        registry = { version = '1.1.414', dist = { tarball = 'https://x/pyright-1.1.414.tgz' } },
      })

      local version, tarball_url, err = js_bundle.resolve('pyright', 'latest')

      assert.is_nil(err)
      assert.equals('1.1.414', version)
      assert.equals('https://x/pyright-1.1.414.tgz', tarball_url)
      assert.is_truthy(curls[1][#curls[1]]:find('registry.npmjs.org/pyright/latest', 1, true))
    end)

    it('reports a registry answer it cannot use', function()
      stub_curl({ registry = { name = 'pyright' } })

      local version, _, err = js_bundle.resolve('pyright', 'latest')

      assert.is_nil(version)
      assert.is_truthy(err:find('no version or tarball', 1, true))
    end)
  end)

  describe('ensure()', function()
    --- An npm tarball: contents wrapped in `package/`, as npm publishes them.
    local function npm_tarball(entry)
      return tarball('pyright-1.1.414.tgz', '-czf', 'package', {
        [entry] = '// server',
        ['package.json'] = '{"name":"pyright"}',
      })
    end

    --- Serve both the node tarball and the npm one from a single stub.
    local function stub_both(npm)
      local node_archive = node_tarball('arm64')
      local registry = { version = '1.1.414', dist = { tarball = 'https://x/pyright.tgz' } }

      vim.system = function(argv, ...)
        if argv[1] ~= 'curl' then
          return original_system(argv, ...)
        end
        curls[#curls + 1] = argv

        local dest, url
        for i, a in ipairs(argv) do
          if a == '-o' then
            dest = argv[i + 1]
          end
        end
        url = argv[#argv]

        local code, stdout = 0, ''
        if dest then
          local src = url:find('nodejs.org', 1, true) and node_archive or npm
          vim.fn.mkdir(vim.fs.dirname(dest), 'p')
          if src then
            vim.uv.fs_copyfile(src, dest)
          else
            code = 22
          end
        else
          stdout = vim.json.encode(registry)
        end

        return {
          wait = function()
            return { code = code, stdout = stdout, stderr = '' }
          end,
        }
      end
    end

    it('installs node and the bundle, and hands back node as the entrypoint', function()
      stub_both(npm_tarball('langserver.index.js'))

      local bin, err = js_bundle.ensure(ctx())

      assert.is_nil(err)
      -- the entrypoint is the runtime; the bundle is its first argument
      assert.equals(cache .. '/bin/linux-arm64/node', bin)
      assert.equals(
        1,
        vim.fn.filereadable(cache .. '/bin/linux-arm64/lib/js/pyright/langserver.index.js')
      )
    end)

    it('links the bundle relatively, so it resolves inside the container', function()
      stub_both(npm_tarball('langserver.index.js'))
      js_bundle.ensure(ctx())

      assert.equals(
        '../../versions/pyright/1.1.414',
        vim.uv.fs_readlink(cache .. '/bin/linux-arm64/lib/js/pyright')
      )
    end)

    it('strips the package/ wrapper every npm tarball has', function()
      stub_both(npm_tarball('langserver.index.js'))
      js_bundle.ensure(ctx())

      assert.equals(
        0,
        vim.fn.isdirectory(cache .. '/bin/linux-arm64/versions/pyright/1.1.414/package')
      )
    end)

    it('refuses a package that does not contain the entry it declares', function()
      stub_both(npm_tarball('somewhere/else.js'))

      local bin, err = js_bundle.ensure(ctx())

      assert.is_nil(bin)
      assert.is_truthy(err:find('does not contain langserver.index.js', 1, true))
      assert.equals(0, vim.fn.isdirectory(cache .. '/bin/linux-arm64/lib/js/pyright'))
    end)

    it('makes no network call once both are in the cache', function()
      stub_both(npm_tarball('langserver.index.js'))
      js_bundle.ensure(ctx())
      local before = #curls

      local bin = js_bundle.ensure(ctx())

      assert.is_truthy(bin)
      assert.equals(before, #curls)
    end)

    it('relinks a pinned version already extracted, without the registry', function()
      stub_both(npm_tarball('langserver.index.js'))
      js_bundle.ensure(ctx())

      -- drop the link but keep the extracted version, as a cache would look
      -- after switching between pins
      vim.fn.delete(cache .. '/bin/linux-arm64/lib/js/pyright')
      local before = #curls

      local bin, err = js_bundle.ensure(ctx({ version = '1.1.414' }))

      assert.is_nil(err)
      assert.is_truthy(bin)
      assert.equals(before, #curls)
      assert.equals(
        1,
        vim.fn.filereadable(cache .. '/bin/linux-arm64/lib/js/pyright/langserver.index.js')
      )
    end)
  end)
end)
