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
  local curls, tools, probes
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

  ---@param path string
  ---@param bits string
  ---@return string
  local function digest(path, bits)
    return original_system({ 'shasum', '-a', bits, path }):wait().stdout:match('^(%x+)')
  end

  --- A `SHASUMS256.txt` as nodejs.org publishes it, listing `archive`'s hash
  --- under the name of every Node tarball rift could ask for.
  ---@param archive string
  ---@return string
  local function node_sums(archive)
    local hash = digest(archive, '256')
    local lines = {}
    for _, platform in ipairs({ ARM, AMD }) do
      for _, musl in ipairs({ false, true }) do
        lines[#lines + 1] = hash .. '  ' .. vim.fs.basename(node.url(platform, musl))
      end
    end
    return table.concat(lines, '\n') .. '\n'
  end

  --- Serve `curl` from fixtures: a registry lookup answers JSON, Node's
  --- `SHASUMS256.txt` answers `sums` or the archive's real hash, a download
  --- copies the archive into place. Everything else runs for real, and is
  --- recorded in `tools`.
  --- A `docker run` (the probe of rift's Node) answers `opts.probe`, or
  --- exits 0, and is recorded in `probes`.
  ---@param opts { registry: table?, archive: string?, fail: boolean?, sums: string?,
  ---  probe: table? }
  local function stub_curl(opts)
    vim.system = function(argv, ...)
      if argv[1] == 'docker' then
        probes[#probes + 1] = argv
        local r = opts.probe or {}
        return {
          wait = function()
            return { code = r.code or 0, stdout = r.stdout or '', stderr = r.stderr or '' }
          end,
        }
      end
      if argv[1] ~= 'curl' then
        tools[#tools + 1] = argv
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
      elseif argv[#argv]:match('/SHASUMS256%.txt$') and (opts.sums or opts.archive) then
        stdout = opts.sums or node_sums(opts.archive)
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
    curls, tools, probes = {}, {}, {}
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
    it('extracts the tarball and links node at the mount root, per C library', function()
      stub_curl({ archive = node_tarball('arm64') })

      local bin, err = node.ensure(ctx())

      assert.is_nil(err)
      assert.equals(cache .. '/bin/linux-arm64/node-gnu', bin)
      -- relative, because the link is read inside the container where the
      -- host cache path does not exist
      assert.equals(
        'versions/node/gnu/' .. node.VERSION .. '/bin/node',
        vim.uv.fs_readlink(cache .. '/bin/linux-arm64/node-gnu')
      )
      assert.equals(1, vim.fn.filereadable(cache .. '/bin/linux-arm64/node-gnu'))
    end)

    it('takes the musl build when the image has a musl loader, keyed by libc', function()
      libc = 'musl'
      stub_curl({ archive = node_tarball('arm64') })

      local bin, err = node.ensure(ctx())

      assert.is_nil(err)
      assert.equals(cache .. '/bin/linux-arm64/node-musl', bin)
      assert.is_truthy(curls[1][#curls[1]]:find('unofficial-builds.nodejs.org', 1, true))
      assert.equals(
        'versions/node/musl/' .. node.VERSION .. '/bin/node',
        vim.uv.fs_readlink(cache .. '/bin/linux-arm64/node-musl')
      )
    end)

    it('does not hand a cached glibc node to a musl image', function()
      -- Install for a glibc image first, as a developer's other project
      -- would have. Then the same platform, same cache, a musl image.
      stub_curl({ archive = node_tarball('arm64') })
      node.ensure(ctx())
      local before = #curls

      libc = 'musl'
      local bin, err = node.ensure(ctx())

      assert.is_nil(err)
      assert.equals(cache .. '/bin/linux-arm64/node-musl', bin)
      -- SHASUMS256.txt and the tarball.
      assert.equals(before + 2, #curls)
    end)

    it("leaves the other C library's link alone", function()
      -- A glibc project's server restarted after a musl project connected
      -- runs what its link points at: that must still be the glibc build.
      stub_curl({ archive = node_tarball('arm64') })
      node.ensure(ctx())
      libc = 'musl'
      node.ensure(ctx())

      assert.equals(
        'versions/node/gnu/' .. node.VERSION .. '/bin/node',
        vim.uv.fs_readlink(cache .. '/bin/linux-arm64/node-gnu')
      )
      assert.equals(
        'versions/node/musl/' .. node.VERSION .. '/bin/node',
        vim.uv.fs_readlink(cache .. '/bin/linux-arm64/node-musl')
      )
    end)

    it('is a stat on either link once both are there, downloading nothing', function()
      stub_curl({ archive = node_tarball('arm64') })
      node.ensure(ctx())
      libc = 'musl'
      node.ensure(ctx())
      local before_curls, before_tools = #curls, #tools

      libc = 'gnu'
      assert.equals(cache .. '/bin/linux-arm64/node-gnu', node.ensure(ctx()))
      libc = 'musl'
      assert.equals(cache .. '/bin/linux-arm64/node-musl', node.ensure(ctx()))

      assert.equals(before_curls, #curls)
      assert.equals(before_tools, #tools)
    end)

    it('links a build already unpacked by an older rift, downloading nothing', function()
      -- Before the links were per C library there was one `node` link; the
      -- builds it pointed at are still on disk.
      stub_curl({ archive = node_tarball('arm64') })
      node.ensure(ctx())
      vim.uv.fs_unlink(cache .. '/bin/linux-arm64/node-gnu')
      local before = #curls

      local bin, err = node.ensure(ctx())

      assert.is_nil(err)
      assert.equals(cache .. '/bin/linux-arm64/node-gnu', bin)
      assert.equals(before, #curls)
    end)

    it('neither downloads nor links in a dry run', function()
      stub_curl({ archive = node_tarball('arm64') })
      node.ensure(ctx())
      libc = 'musl'

      local bin, err = node.ensure(ctx({ dry_run = true }))

      assert.is_nil(bin)
      assert.is_truthy(err:find('no node in the cache', 1, true), err)
      assert.is_nil(vim.uv.fs_readlink(cache .. '/bin/linux-arm64/node-musl'))
    end)

    it('makes it executable for whatever user the container runs as', function()
      stub_curl({ archive = node_tarball('arm64') })
      node.ensure(ctx())

      local stat = vim.uv.fs_stat(cache .. '/bin/linux-arm64/node-gnu')
      assert.equals(493, bit.band(stat.mode, 511)) -- 0755
    end)

    it('is a single stat on the second call: no network', function()
      stub_curl({ archive = node_tarball('arm64') })
      node.ensure(ctx())
      local before = #curls

      node.ensure(ctx())
      assert.equals(before, #curls)
    end)

    it('extracts into a directory of its own, then moves it into place', function()
      stub_curl({ archive = node_tarball('arm64') })

      node.ensure(ctx())

      -- The checksum runs first; the extraction is the `tar`.
      local tar = vim.tbl_filter(function(argv)
        return argv[1] == 'tar'
      end, tools)[1]
      assert.equals(
        string.format(
          '%s/bin/linux-arm64/versions/node/gnu/.%s.%d',
          cache,
          node.VERSION,
          vim.fn.getpid()
        ),
        tar[H.index_of(tar, '-C') + 1]
      )
      assert.same({ node.VERSION }, vim.fn.readdir(cache .. '/bin/linux-arm64/versions/node/gnu'))
    end)

    it('checks the tarball against SHASUMS256.txt beside it', function()
      stub_curl({ archive = node_tarball('arm64') })

      node.ensure(ctx())

      assert.equals(
        string.format('https://nodejs.org/dist/v%s/SHASUMS256.txt', node.VERSION),
        curls[1][#curls[1]]
      )
    end)

    it('rejects a tarball SHASUMS256.txt disagrees with, and links nothing', function()
      local archive = node_tarball('arm64')
      stub_curl({
        archive = archive,
        sums = node_sums(archive):gsub('%x+  ', string.rep('0', 64) .. '  '),
      })

      local bin, err = node.ensure(ctx())

      assert.is_nil(bin)
      assert.is_truthy(err:find('sha256 mismatch', 1, true), err)
      assert.equals(0, vim.fn.filereadable(cache .. '/bin/linux-arm64/node-musl'))
      assert.equals(0, vim.fn.isdirectory(cache .. '/bin/linux-arm64/versions/node/gnu'))
    end)

    it('refuses a tarball SHASUMS256.txt does not list', function()
      stub_curl({ archive = node_tarball('arm64'), sums = 'abc  something-else.tar.xz\n' })

      local bin, err = node.ensure(ctx())

      assert.is_nil(bin)
      assert.is_truthy(err:find('SHASUMS256.txt', 1, true), err)
    end)

    it('reports a failed download rather than leaving a broken link', function()
      stub_curl({ fail = true, sums = node_sums(node_tarball('arm64')) })

      local bin, err = node.ensure(ctx())

      assert.is_nil(bin)
      assert.is_truthy(err:find('download failed', 1, true))
      assert.equals(0, vim.fn.filereadable(cache .. '/bin/linux-arm64/node-musl'))
    end)
  end)

  describe('a musl image without the C++ runtime', function()
    -- What musl's loader prints when the image has neither library; it
    -- stops at the first.
    local LOADER = table.concat({
      'Error loading shared library libgcc_s.so.1: No such file or directory '
        .. '(needed by /opt/rift/node-musl)',
      'Error relocating /opt/rift/node-musl: _Unwind_SetIP: symbol not found',
    }, '\n')
    local ROOT = '/Users/me/api'

    local function musl_ctx(over)
      return ctx(vim.tbl_extend('force', {
        root = ROOT,
        app = vim.tbl_extend('force', APP, { name = 'api-1', image_ref = 'python:3.13-alpine' }),
      }, over or {}))
    end

    before_each(function()
      libc = 'musl'
    end)

    --- rift's runtime for the image's architecture, as if already copied.
    local function stub_runtime(dir_or_err)
      local runtime = require('rift.provision.runtime')
      local original = runtime.ensure
      runtime.ensure = function(_, _, opts)
        assert.equals('arm64', opts.arch)
        if dir_or_err:sub(1, 1) == '/' then
          return dir_or_err
        end
        return nil, dir_or_err
      end
      return function()
        runtime.ensure = original
      end
    end

    it("serves the server on rift's glibc Node through rift's runtime (RIFT-52)", function()
      stub_curl({
        archive = node_tarball('arm64'),
        probe = { code = 127, stderr = LOADER },
      })
      local unstub = stub_runtime('/cache/rt/e67eeead736f')

      local bin, err, extra = node.ensure(musl_ctx())
      unstub()

      assert.is_nil(err)
      -- The glibc build, installed beside the musl one.
      assert.equals(cache .. '/bin/linux-arm64/node-gnu', bin)
      assert.equals(1, vim.fn.filereadable(cache .. '/bin/linux-arm64/node-gnu'))
      -- Started through the wrapper, with execPath pointed at it so forks
      -- go through the loader too.
      assert.equals('/opt/rift-rt/node', extra.container_bin)
      assert.same({ '--require', '/opt/rift-rt/execpath.js' }, extra.args)
      assert.same(
        { { source = '/cache/rt/e67eeead736f', dst = '/opt/rift-rt', readonly = true } },
        extra.mounts
      )
      -- What the argv never names, recorded for :RiftCleanup (RIFT-62).
      assert.same({ cache .. '/bin/linux-arm64/node-gnu' }, extra.uses)
      -- It asked rift's musl Node first, through the mount, in a probe.
      assert.equals(1, #probes)
      assert.equals('/opt/rift/node-musl', H.entrypoint(probes[1]))
    end)

    it('asks the image once: the answer is saved for it', function()
      stub_curl({ archive = node_tarball('arm64'), probe = { code = 127, stderr = LOADER } })
      local unstub = stub_runtime('/cache/rt/e67eeead736f')
      node.ensure(musl_ctx())

      local _, err, extra = node.ensure(musl_ctx())
      unstub()

      assert.is_nil(err)
      assert.equals('/opt/rift-rt/node', extra.container_bin)
      assert.equals(1, #probes)
    end)

    it('still refuses, with the 0.1.15 sentence, when the runtime cannot be had', function()
      stub_curl({ archive = node_tarball('arm64'), probe = { code = 127, stderr = LOADER } })
      local unstub = stub_runtime("rift: copying rift's arm64 runtime failed: offline")

      local bin, err = node.ensure(musl_ctx())
      unstub()

      assert.is_nil(bin)
      assert.is_truthy(err:find('pyright cannot run in container `api-1`', 1, true), err)
      assert.is_truthy(err:find('python:3.13-alpine has no libgcc_s.so.1', 1, true), err)
      assert.is_truthy(err:find('apk add --no-cache libstdc++', 1, true), err)
      assert.is_truthy(err:find('offline', 1, true), err)
    end)

    it('runs when the image has them, and saves that too', function()
      stub_curl({ archive = node_tarball('arm64'), probe = { stdout = 'v' .. node.VERSION } })

      local bin, err = node.ensure(musl_ctx())
      assert.is_nil(err)
      assert.equals(cache .. '/bin/linux-arm64/node-musl', bin)

      bin, err = node.ensure(musl_ctx())
      assert.is_nil(err)
      assert.equals(cache .. '/bin/linux-arm64/node-musl', bin)
      assert.equals(1, #probes)
    end)

    it('does not refuse on an answer docker could not give, nor save it', function()
      stub_curl({ archive = node_tarball('arm64'), probe = { code = 125, stderr = 'daemon' } })

      local bin = node.ensure(musl_ctx())
      assert.equals(cache .. '/bin/linux-arm64/node-musl', bin)

      node.ensure(musl_ctx())
      assert.equals(2, #probes)
    end)

    it('does not take any 127 for a missing library', function()
      stub_curl({
        archive = node_tarball('arm64'),
        probe = { code = 127, stderr = 'exec: "/opt/rift/node-musl": no such file or directory' },
      })

      local bin = node.ensure(musl_ctx())
      assert.equals(cache .. '/bin/linux-arm64/node-musl', bin)
    end)

    it('names no server when there is none, as for a language probe', function()
      stub_curl({ archive = node_tarball('arm64'), probe = { code = 127, stderr = LOADER } })

      local c = musl_ctx()
      c.adapter = nil

      local _, err = node.ensure(c)

      assert.is_truthy(err:find("rift: rift's Node cannot run", 1, true), err)
    end)

    it('asks nothing of a glibc image', function()
      libc = 'gnu'
      stub_curl({ archive = node_tarball('arm64'), probe = { code = 127, stderr = LOADER } })

      local bin = node.ensure(musl_ctx())

      assert.equals(cache .. '/bin/linux-arm64/node-gnu', bin)
      assert.equals(0, #probes)
    end)

    it('asks nothing in a dry run', function()
      stub_curl({ archive = node_tarball('arm64'), probe = { code = 127, stderr = LOADER } })
      -- Installed by an attach without a project, which asks nothing.
      local c = musl_ctx()
      c.root = nil
      node.ensure(c)

      local bin = node.ensure(musl_ctx({ dry_run = true }))

      assert.equals(cache .. '/bin/linux-arm64/node-musl', bin)
      assert.equals(0, #probes)
    end)
  end)

  describe('provision.node()', function()
    -- For a language probe in an image that has no `node`: rift's own,
    -- without an adapter to provision it through.
    it("hands back rift's Node by its in-container path, installing it first", function()
      stub_curl({ archive = node_tarball('arm64') })

      local bin, err = provision.node(cfg(), APP, '/Users/me/web')

      assert.is_nil(err)
      assert.equals('/opt/rift/node-gnu', bin)
      assert.equals(1, vim.fn.filereadable(cache .. '/bin/linux-arm64/node-gnu'))
    end)

    it('says why when it cannot have one', function()
      stub_curl({})

      local bin, err = provision.node(cfg(), APP, '/Users/me/web')

      assert.is_nil(bin)
      assert.is_truthy(err)
    end)
  end)

  describe('resolve()', function()
    it('says when the registry cannot be reached', function()
      vim.system = function(argv, ...)
        if argv[1] ~= 'curl' then
          return original_system(argv, ...)
        end
        return {
          wait = function()
            return {
              code = 6,
              stdout = '',
              stderr = 'curl: (6) Could not resolve host: registry.npmjs.org',
            }
          end,
        }
      end

      local version, _, err = js_bundle.resolve('pyright', 'latest')

      assert.is_nil(version)
      assert.is_truthy(err:find('npm lookup failed', 1, true), err)
      assert.is_truthy(err:find('could not reach registry.npmjs.org', 1, true), err)
      assert.is_truthy(err:find('network', 1, true), err)
    end)

    it('reads the version and tarball out of the registry', function()
      stub_curl({
        registry = {
          version = '1.1.414',
          dist = { tarball = 'https://x/pyright-1.1.414.tgz', shasum = 'abc' },
        },
      })

      local version, dist, err = js_bundle.resolve('pyright', 'latest')

      assert.is_nil(err)
      assert.equals('1.1.414', version)
      assert.equals('https://x/pyright-1.1.414.tgz', dist.tarball)
      assert.is_truthy(curls[1][#curls[1]]:find('registry.npmjs.org/pyright/latest', 1, true))
      assert.equals('abc', dist.shasum)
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
    --- `shasum` is what the registry publishes for the npm tarball.
    ---@param npm string?
    ---@param shasum string?
    local function stub_both(npm, shasum)
      local node_archive = node_tarball('arm64')
      local registry = {
        version = '1.1.414',
        dist = { tarball = 'https://x/pyright.tgz', shasum = shasum },
      }

      vim.system = function(argv, ...)
        if argv[1] ~= 'curl' then
          tools[#tools + 1] = argv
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
        elseif url:match('/SHASUMS256%.txt$') then
          stdout = node_sums(node_archive)
        else
          -- The registry answers with the version that was asked for; only
          -- `latest` is resolved to something else.
          local asked = url:match('/([^/]+)$')
          stdout = vim.json.encode(
            vim.tbl_extend('force', registry, asked ~= 'latest' and { version = asked } or {})
          )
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
      assert.equals(cache .. '/bin/linux-arm64/node-gnu', bin)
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

    it('extracts the bundle into a directory of its own, then moves it into place', function()
      stub_both(npm_tarball('langserver.index.js'))

      js_bundle.ensure(ctx())

      local tar = tools[#tools]
      assert.equals(
        string.format('%s/bin/linux-arm64/versions/pyright/.1.1.414.%d', cache, vim.fn.getpid()),
        tar[H.index_of(tar, '-C') + 1]
      )
      assert.same({ '1.1.414' }, vim.fn.readdir(cache .. '/bin/linux-arm64/versions/pyright'))
    end)

    it('installs a tarball whose sha1 matches dist.shasum', function()
      local archive = npm_tarball('langserver.index.js')
      stub_both(archive, digest(archive, '1'))

      local bin, err = js_bundle.ensure(ctx())

      assert.is_nil(err)
      assert.is_truthy(bin)
    end)

    it('rejects a tarball whose sha1 does not match dist.shasum, and links nothing', function()
      stub_both(npm_tarball('langserver.index.js'), string.rep('0', 40))

      local bin, err = js_bundle.ensure(ctx())

      assert.is_nil(bin)
      assert.is_truthy(err:find('sha1 mismatch', 1, true), err)
      assert.equals(0, vim.fn.isdirectory(cache .. '/bin/linux-arm64/lib/js/pyright'))
      assert.equals(0, vim.fn.isdirectory(cache .. '/bin/linux-arm64/versions/pyright'))
      assert.same({}, vim.fn.glob(cache .. '/downloads/*.tgz', false, true))
    end)

    describe('a pinned descriptor', function()
      local TARBALL = 'https://registry.npmjs.org/pyright/-/pyright-1.1.414.tgz'

      ---@param sha512 string
      ---@return table desc
      local function pinned(sha512)
        return vim.tbl_extend('force', PKG, {
          pin = { version = '1.1.414', tarball = TARBALL, sha512 = sha512 },
        })
      end

      ---@param desc table
      ---@param version string?
      local function pinned_ctx(desc, version)
        return ctx({
          adapter = { name = 'pyright', provision = desc },
          descriptor = desc,
          version = version or desc.pin.version,
        })
      end

      --- Every curl that was not a download and not Node's checksum list:
      --- a registry lookup.
      local function registry_calls()
        return vim.tbl_filter(function(argv)
          return not vim.tbl_contains(argv, '-o') and not argv[#argv]:match('SHASUMS256%.txt$')
        end, curls)
      end

      it(
        'installs from its own tarball, checked against its sha512, without the registry',
        function()
          local archive = npm_tarball('langserver.index.js')
          stub_both(archive)
          local desc = pinned(digest(archive, '512'))

          local bin, err, extra = js_bundle.ensure(pinned_ctx(desc))

          assert.is_nil(err)
          assert.is_truthy(bin)
          assert.equals('/opt/rift/versions/pyright/1.1.414/langserver.index.js', extra.entry)
          assert.same({}, registry_calls(), 'a pin needs nothing from the registry')
          local npm = vim.tbl_filter(function(argv)
            return argv[#argv] == TARBALL
          end, curls)
          assert.equals(1, #npm, 'the tarball should come from the pinned URL')
        end
      )

      it('rejects a tarball whose sha512 does not match, and leaves nothing behind', function()
        stub_both(npm_tarball('langserver.index.js'))

        local bin, err = js_bundle.ensure(pinned_ctx(pinned(string.rep('0', 128))))

        assert.is_nil(bin)
        assert.is_truthy(err:find('sha512 mismatch', 1, true), err)
        assert.equals(0, vim.fn.isdirectory(cache .. '/bin/linux-arm64/versions/pyright'))
        assert.same({}, vim.fn.glob(cache .. '/downloads/*.tgz', false, true))
      end)

      it('refuses any other version, rather than download one it cannot check', function()
        stub_both(npm_tarball('langserver.index.js'))

        local bin, err = js_bundle.ensure(pinned_ctx(pinned(string.rep('0', 128)), '1.1.400'))

        assert.is_nil(bin)
        assert.is_truthy(err:find('pins pyright to 1.1.414', 1, true), err)
        assert.same({}, registry_calls())
      end)

      it('makes no network call once installed', function()
        local archive = npm_tarball('langserver.index.js')
        stub_both(archive)
        local desc = pinned(digest(archive, '512'))
        js_bundle.ensure(pinned_ctx(desc))
        local before = #curls

        assert.is_truthy(js_bundle.ensure(pinned_ctx(desc)))
        assert.equals(before, #curls)
      end)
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

    it('runs a pinned version already extracted, without the registry', function()
      stub_both(npm_tarball('langserver.index.js'))
      js_bundle.ensure(ctx())

      -- A second version in the cache, as switching between pins leaves it.
      local pinned = cache .. '/bin/linux-arm64/versions/pyright/1.1.400'
      vim.fn.mkdir(pinned, 'p')
      vim.fn.writefile({ 'bundle' }, pinned .. '/langserver.index.js')
      local before = #curls

      local bin, err, extra = js_bundle.ensure(ctx({ version = '1.1.400' }))

      assert.is_nil(err)
      assert.equals(cache .. '/bin/linux-arm64/node-gnu', bin)
      assert.equals('/opt/rift/versions/pyright/1.1.400/langserver.index.js', extra.entry)
      assert.equals(before, #curls)
      -- What every other project on this machine runs.
      assert.equals(
        '../../versions/pyright/1.1.414',
        vim.uv.fs_readlink(cache .. '/bin/linux-arm64/lib/js/pyright')
      )
    end)

    it('hands back the shared link for `latest`', function()
      stub_both(npm_tarball('langserver.index.js'))

      local bin, err, extra = js_bundle.ensure(ctx())

      assert.is_nil(err)
      assert.equals(cache .. '/bin/linux-arm64/node-gnu', bin)
      assert.equals('/opt/rift/lib/js/pyright/langserver.index.js', extra.entry)
    end)

    it('downloads a pinned version into its own directory, leaving the link alone', function()
      stub_both(npm_tarball('langserver.index.js'))
      js_bundle.ensure(ctx())

      local bin, err, extra = js_bundle.ensure(ctx({ version = '1.1.400' }))

      assert.is_nil(err)
      assert.is_truthy(bin)
      assert.equals('/opt/rift/versions/pyright/1.1.400/langserver.index.js', extra.entry)
      assert.equals(
        '../../versions/pyright/1.1.414',
        vim.uv.fs_readlink(cache .. '/bin/linux-arm64/lib/js/pyright')
      )
    end)

    it('reports what is missing in a dry run, without reaching the registry', function()
      stub_both(npm_tarball('langserver.index.js'))
      local before = #curls

      local bin, err = js_bundle.ensure(ctx({ dry_run = true }))

      assert.is_nil(bin)
      assert.is_truthy(err:find('no node in the cache', 1, true), err)
      assert.equals(before, #curls)
    end)

    describe('update()', function()
      it('downloads and relinks when the registry has a newer version', function()
        stub_both(npm_tarball('langserver.index.js'))
        -- An older version in the cache, linked as a first install left it.
        local old = cache .. '/bin/linux-arm64/versions/pyright/1.1.400'
        vim.fn.mkdir(old, 'p')
        vim.fn.writefile({ 'bundle' }, old .. '/langserver.index.js')
        assert(
          provision.link(
            cache .. '/bin/linux-arm64/lib/js/pyright',
            '../../versions/pyright/1.1.400'
          )
        )

        local result, err = js_bundle.update(ctx())

        assert.is_nil(err)
        assert.is_true(result.changed)
        assert.equals('1.1.414', result.tag)
        assert.equals(
          '../../versions/pyright/1.1.414',
          vim.uv.fs_readlink(cache .. '/bin/linux-arm64/lib/js/pyright')
        )
      end)

      it('downloads nothing when the link is already on the newest version', function()
        stub_both(npm_tarball('langserver.index.js'))
        js_bundle.ensure(ctx())
        local before = #curls

        local result, err = js_bundle.update(ctx())

        assert.is_nil(err)
        assert.is_false(result.changed)
        assert.equals('1.1.414', result.tag)
        assert.equals(before + 1, #curls, 'only the registry lookup')
      end)
    end)
  end)
end)
