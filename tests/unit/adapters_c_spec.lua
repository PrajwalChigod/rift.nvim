--- The clangd adapter and the `release_dir` delivery kind it needs: a server
--- that cannot be separated from the directory it ships in, and that is
--- published for exactly one Linux platform.
local adapters = require('rift.adapters.lsp')
local lsp = require('rift.lsp')
local provision = require('rift.provision')
local release_dir = require('rift.provision.release_dir')
local run = require('rift.run')
local H = require('tests.helpers')
local static_binary = require('rift.provision.static_binary')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'build-1',
  image = 'sha256:' .. string.rep('a', 64),
  image_ref = 'gcc:14',
  running = true,
  user = '',
  env = { 'PATH=/usr/bin:/bin' },
  workdir = '/src',
  mounts = {},
  platform = 'linux/amd64',
}

local ROOT = '/Users/me/proj'
local DESC = require('rift.adapters.lsp.clangd').provision

local cfg = H.cfg

---@param info table?
local function inject(info)
  local adapter = assert(adapters.get('clangd'))
  local resolved = { language = 'c', env = {}, workdir = ROOT, info = info or {} }
  local mounts, state = lsp.mounts(resolved, adapter)
  return adapter.inject({
    cfg = cfg(),
    app = APP,
    root = ROOT,
    resolved = resolved,
    server_bin = '/opt/rift/clangd/bin/clangd',
    name = run.name(ROOT, 'clangd'),
    bin_mount = '/cache/bin/linux-amd64',
    extra_mounts = mounts,
    state_dir = state,
  })
end

local function binds(argv)
  local out = {}
  for i, a in ipairs(argv) do
    if a == '-v' then
      out[#out + 1] = argv[i + 1]
    end
  end
  return out
end

--- Inject with the app's mount table replaced, to exercise how the project is
--- mounted in the container. Everything else matches `inject`.
---@param mounts table[]
local function inject_mounts(mounts)
  local adapter = assert(adapters.get('clangd'))
  local resolved = { language = 'c', env = {}, workdir = ROOT, info = {} }
  local m, state = lsp.mounts(resolved, adapter)
  return adapter.inject({
    cfg = cfg(),
    app = vim.tbl_extend('force', APP, { mounts = mounts }),
    root = ROOT,
    resolved = resolved,
    server_bin = '/opt/rift/clangd/bin/clangd',
    name = run.name(ROOT, 'clangd'),
    bin_mount = '/cache/bin/linux-amd64',
    extra_mounts = m,
    state_dir = state,
  })
end

--- The value of clangd's `--path-mappings=` flag in an argv, or nil.
---@param argv string[]
local function path_mapping(argv)
  for _, a in ipairs(argv) do
    local v = a:match('^%-%-path%-mappings=(.+)$')
    if v then
      return v
    end
  end
  return nil
end

---@param arch string
---@param libc string
local function asset(arch, libc)
  local platform = assert(provision.platform({ platform = arch }))
  return static_binary.asset_name(
    DESC,
    vim.tbl_extend('force', platform, { libc = libc }),
    '22.1.6'
  )
end

describe('rift.adapters.lsp.clangd', function()
  local cache, original_cache_dir, original_system

  before_each(function()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
    original_system = vim.system
  end)

  after_each(function()
    vim.system = original_system
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
  end)

  describe('registration', function()
    it('serves both languages from one adapter', function()
      assert.is_true(vim.tbl_contains(adapters.candidates('c'), 'clangd'))
      assert.is_true(vim.tbl_contains(adapters.candidates('cpp'), 'clangd'))
      assert.same({ 'clangd' }, adapters.for_language(cfg(), 'c'))
      assert.same({ 'clangd' }, adapters.for_language(cfg(), 'cpp'))
    end)

    it('resolves against C, and covers the C-family filetypes', function()
      local adapter = assert(adapters.get('clangd'))
      -- `lsp.attach` resolves the first language; the two differ only in
      -- which compiler they ask the image about.
      assert.equals('c', adapter.languages[1])
      for _, ft in ipairs({ 'c', 'cpp', 'objc', 'objcpp', 'cuda' }) do
        assert.is_true(vim.tbl_contains(adapter.filetypes, ft), 'missing ' .. ft)
      end
    end)

    it('declares the compiler it needs from the image', function()
      local requires = assert(adapters.get('clangd')).requires
      assert.equals('cc', requires[1].bin)
      assert.is_truthy(requires[1].why:match('headers'))
    end)
  end)

  describe('the release asset', function()
    it('names the version, because there is only one Linux build', function()
      assert.equals('clangd-linux-22.1.6.zip', asset('linux/amd64', 'gnu'))
    end)

    it('refuses arm64, which upstream does not publish', function()
      local name, err = asset('linux/arm64', 'gnu')
      assert.is_nil(name)
      assert.is_truthy(err:match('aarch64'), err)
      assert.is_truthy(err:match('linux/amd64'), err)
    end)

    it('refuses a musl image, because the build is glibc-linked', function()
      local name, err = asset('linux/amd64', 'musl')
      assert.is_nil(name)
      assert.is_truthy(err:match('glibc'), err)
      assert.is_truthy(err:match('Alpine'), err)
    end)
  end)

  describe('delivery(), the choice by host and image (RIFT-11 P1)', function()
    local clangd = require('rift.adapters.lsp.clangd')
    local P = {
      amd64 = { arch = 'amd64', arch_name = 'x86_64' },
      arm64 = { arch = 'arm64', arch_name = 'aarch64' },
    }
    local function image(arch, libc)
      return vim.tbl_extend('force', P[arch], { libc = libc })
    end

    -- Every row of "what changes for whom" in the native clangd plan.
    local rows = {
      { 'amd64', 'amd64', 'gnu', 'zip' },
      { 'amd64', 'amd64', 'musl', nil, 'Alpine' },
      { 'amd64', 'arm64', 'gnu', nil, 'aarch64' },
      { 'amd64', 'arm64', 'musl', nil, 'aarch64' },
      { 'arm64', 'amd64', 'gnu', 'llvm' },
      { 'arm64', 'amd64', 'musl', 'llvm' },
      { 'arm64', 'arm64', 'gnu', 'llvm' },
      { 'arm64', 'arm64', 'musl', 'llvm' },
      -- An engine that did not say keeps today's choice, by the image alone.
      { nil, 'amd64', 'gnu', 'zip' },
      { nil, 'arm64', 'gnu', nil, 'aarch64' },
      { nil, 'amd64', 'musl', nil, 'glibc' },
    }
    for _, row in ipairs(rows) do
      local engine, arch, libc, want, says = unpack(row, 1, 5)
      local name = string.format('%s engine, %s %s image', engine or 'unknown', arch, libc)
      it(name .. ': ' .. (want or 'refused'), function()
        local got, err = clangd.delivery(engine, image(arch, libc))
        assert.equals(want, got)
        if says then
          assert.is_truthy(err and err:match(says), err)
        else
          assert.is_nil(err)
        end
      end)
    end
  end)

  describe('on an arm64 engine (RIFT-11 P4)', function()
    local clangd = require('rift.adapters.lsp.clangd')
    local docker = require('rift.docker')
    local llvm = require('rift.provision.llvm_clangd')
    local original_engine_arch

    before_each(function()
      original_engine_arch = docker.engine_arch
    end)

    after_each(function()
      docker.engine_arch = original_engine_arch
    end)

    it("hands provisioning LLVM's clangd, and the zip anywhere else", function()
      docker.engine_arch = function()
        return 'arm64'
      end
      assert.same(llvm.DESCRIPTOR, clangd.provision_for(cfg(), APP))

      docker.engine_arch = function()
        return 'amd64'
      end
      assert.is_nil(clangd.provision_for(cfg(), APP))

      docker.engine_arch = function()
        return nil
      end
      assert.is_nil(clangd.provision_for(cfg(), APP))
    end)

    it('says in checkhealth which clangd runs, and whether it is emulated', function()
      local amd64, arm64 = APP, vim.tbl_extend('force', APP, { platform = 'linux/arm64' })
      local launch = llvm.launch('22.1.6', '/c/llvm/22.1.6', '/c/rt/x')

      docker.engine_arch = function()
        return 'arm64'
      end
      local d = clangd.describe(cfg(), amd64, ROOT, launch)
      assert.is_truthy(d:find("LLVM's arm64 build 22.1.6", 1, true), d)
      assert.is_truthy(d:find('(option D)', 1, true), d)
      d = clangd.describe(cfg(), arm64, ROOT, launch)
      assert.is_truthy(d:find('(option A)', 1, true), d)
      d = clangd.describe(cfg(), amd64, ROOT, {})
      assert.is_truthy(d:find('emulated', 1, true), d)

      docker.engine_arch = function()
        return 'amd64'
      end
      d = clangd.describe(cfg(), amd64, ROOT, {})
      assert.is_truthy(d:find('zip, native', 1, true), d)
    end)

    it("names the image's own clangd and its version", function()
      docker.engine_arch = function()
        return 'arm64'
      end
      local original_probe = run.probe
      run.probe = function(_, _, _, entrypoint, args)
        assert.equals('/usr/bin/clangd-18', entrypoint)
        assert.same({ '--version' }, args)
        return 'Ubuntu clangd version 18.1.3 (1ubuntu1)\n', nil, 0
      end
      local d = clangd.describe(
        cfg(),
        APP,
        ROOT,
        { from_image = true, container_bin = '/usr/bin/clangd-18' }
      )
      run.probe = original_probe

      assert.is_truthy(d:find('/usr/bin/clangd-18 (18.1.3), emulated', 1, true), d)
    end)

    it('starts clangd through the runtime loader, its own flags after the launcher', function()
      local launch = llvm.launch('22.1.6', '/cache/llvm/22.1.6', '/cache/rt/2c7d65beae86')
      local adapter = assert(adapters.get('clangd'))
      local resolved = { language = 'c', env = {}, workdir = ROOT, info = {} }
      local mounts = lsp.mounts(resolved, adapter)
      vim.list_extend(mounts, launch.mounts)

      local conf = adapter.inject({
        cfg = cfg(),
        app = APP,
        root = ROOT,
        resolved = resolved,
        server_bin = launch.container_bin,
        name = run.name(ROOT, 'clangd'),
        bin_mount = '/cache/bin/linux-amd64',
        extra_mounts = mounts,
        launch = launch.args,
      })

      local cmd = conf.cmd
      local entry = vim.fn.index(cmd, '--entrypoint') + 1
      assert.equals('/opt/rift-rt/ld-linux-aarch64.so.1', cmd[entry + 1])
      local first = vim.fn.index(cmd, '--library-path') + 1
      assert.is_true(first > entry, 'the launcher is not after the entrypoint')
      local after_image = vim.list_slice(cmd, first, first + 7)
      assert.same({
        '--library-path',
        '/opt/rift-rt',
        '/opt/rift-llvm/bin/clangd',
        '--resource-dir=/opt/rift-llvm/lib/clang/22',
        '--query-driver=/**',
        '--background-index',
        '--clang-tidy',
        '--header-insertion=iwyu',
      }, after_image)
      -- Both arm64 directories read-only, beside the image's own /opt/rift.
      local bound = binds(cmd)
      assert.is_true(vim.tbl_contains(bound, '/cache/llvm/22.1.6:/opt/rift-llvm:ro'))
      assert.is_true(vim.tbl_contains(bound, '/cache/rt/2c7d65beae86:/opt/rift-rt:ro'))
      assert.is_true(vim.tbl_contains(bound, '/cache/bin/linux-amd64:/opt/rift:ro'))
    end)
  end)

  describe('the argv', function()
    it('enters through the package directory, not a bare binary', function()
      local conf = inject()
      assert.equals(
        '/opt/rift/clangd/bin/clangd',
        conf.cmd[vim.fn.index(conf.cmd, '--entrypoint') + 2]
      )
      assert.equals(ROOT, H.root_for(conf, ROOT .. '/a'))
    end)

    it('passes the indexing flags', function()
      local cmd = inject().cmd
      for _, flag in ipairs({ '--background-index', '--clang-tidy', '--header-insertion=iwyu' }) do
        assert.is_true(vim.tbl_contains(cmd, flag), 'missing ' .. flag)
      end
    end)

    it('points at the compilation database only when there is one', function()
      local with = inject({ compile_commands = ROOT .. '/build' })
      assert.is_true(vim.tbl_contains(with.cmd, '--compile-commands-dir=' .. ROOT .. '/build'))

      -- Pointing clangd at a directory with no database in it is worse than
      -- letting it search.
      for _, a in ipairs(inject().cmd) do
        assert.is_nil(a:match('^%-%-compile%-commands%-dir='), a)
      end
    end)

    it('mounts the index directory over the path clangd insists on', function()
      local host = cache .. '/index/proj-abc'
      local conf = inject({
        extra_mounts = { { source = host, dst = ROOT .. '/.cache/clangd' } },
      })
      assert.is_true(vim.tbl_contains(binds(conf.cmd), host .. ':' .. ROOT .. '/.cache/clangd'))
    end)

    it('does not null processId: clangd has no pid watchdog', function()
      -- Measured against 22.1.6: it keeps running with a foreign processId.
      assert.is_nil(inject().before_init)
    end)
  end)

  describe('the path mappings', function()
    it('re-roots a foreign-mounted project onto its host path', function()
      -- The app mounts the project at /src, not at its own host path, so a
      -- database generated in the image names /src/... clangd is told how to
      -- translate: client (editor, host) = server (on-disk, container).
      local cmd = inject_mounts({
        { type = 'bind', source = ROOT, destination = '/src', rw = true },
      }).cmd
      assert.equals(ROOT .. '=/src', path_mapping(cmd))
    end)

    it('maps through the mount that covers the project, keeping the subpath', function()
      -- A compose service mounts the whole checkout a level up; the longest
      -- covering mount is what clangd needs, and the subpath rides along.
      local cmd = inject_mounts({
        { type = 'bind', source = '/Users/me', destination = '/workspace', rw = true },
      }).cmd
      assert.equals('/Users/me=/workspace', path_mapping(cmd))
    end)

    it('adds no mapping under path parity', function()
      -- The common case: the project is mounted at its own host path, so every
      -- path the server reports already matches the editor's.
      local cmd = inject_mounts({
        { type = 'bind', source = ROOT, destination = ROOT, rw = true },
      }).cmd
      assert.is_nil(path_mapping(cmd))
    end)

    it('adds no mapping when no bind mount covers the project', function()
      assert.is_nil(path_mapping(inject_mounts({}).cmd))
    end)
  end)

  describe('release_dir', function()
    --- The asset pages the last `stub` was asked for.
    local fetched = {}

    it('climbs out of the binary to find the package root', function()
      assert.equals(
        '/x/clangd_22.1.6',
        release_dir.package_root('/x/clangd_22.1.6/bin/clangd', 'bin')
      )
      -- A multi-segment subdir climbs once per segment, so a descriptor
      -- never has to name the versioned directory.
      assert.equals('/x/pkg', release_dir.package_root('/x/pkg/a/b/clangd', 'a/b'))
    end)

    it('reports the in-container and host paths from the layout', function()
      assert.equals('/opt/rift/clangd/bin/clangd', release_dir.server_bin(DESC))
      assert.equals('/c/bin/clangd/bin/clangd', release_dir.host_bin('/c/bin', DESC))
    end)

    --- A real zip shaped like clangd's: everything under `clangd_<ver>/`,
    --- with the builtin headers that must travel with the binary.
    ---@return string archive
    local function fixture_zip()
      local src = vim.fn.tempname()
      vim.fn.mkdir(src .. '/clangd_22.1.6/bin', 'p')
      vim.fn.mkdir(src .. '/clangd_22.1.6/lib/clang/22/include', 'p')
      vim.fn.writefile({ '#!/bin/sh' }, src .. '/clangd_22.1.6/bin/clangd')
      vim.fn.writefile({ 'typedef int x;' }, src .. '/clangd_22.1.6/lib/clang/22/include/stddef.h')
      local archive = vim.fn.tempname() .. '.zip'
      assert.equals(
        0,
        original_system({ 'zip', '-qr', archive, 'clangd_22.1.6' }, { cwd = src }):wait().code
      )
      vim.fn.delete(src, 'rf')
      return archive
    end

    --- The sha256 of `path`, as GitHub would list it.
    ---@param path string
    ---@return string
    local function sha256(path)
      return original_system({ 'shasum', '-a', '256', path }):wait().stdout:match('^(%x+)')
    end

    --- The release's asset page as GitHub serves it, reduced to what rift
    --- reads: each asset's link followed by its digest. `hex` is the zip's;
    --- a neighbour on either side, one whose name extends the zip's, carries
    --- a different digest that must never be taken for it.
    ---@param hex string? nil: the zip is listed with no digest
    ---@return string
    local function release_page(hex)
      local function entry(name, digest)
        return string.format(
          '<a href="/clangd/clangd/releases/download/22.1.6/%s" rel="nofollow">'
            .. '<span class="text-bold">%s</span></a>%s',
          name,
          name,
          digest
              and string.format(
                '<span class="Truncate-text">sha256:%s</span>'
                  .. '<clipboard-copy value="sha256:%s"></clipboard-copy>',
                digest,
                digest
              )
            or ''
        )
      end
      return table.concat({
        entry('clangd-debug-symbols-windows-22.1.6.7z', string.rep('1', 64)),
        entry('clangd-linux-22.1.6.zip', hex),
        entry('clangd-linux-22.1.6.zip.sig', string.rep('2', 64)),
      }, '\n')
    end

    --- Stub the network (release lookup, asset page, download) and the one
    --- docker call provisioning makes -- the musl loader probe behind
    --- `provision.libc`. The asset page lists `page_hex`, the archive's own
    --- digest unless given.
    ---@param archive string
    ---@param loader_code integer 127 when the image has no musl loader
    ---@param page_hex string|false? false: the page lists no digest for it
    local function stub(archive, loader_code, page_hex)
      if page_hex == nil then
        page_hex = sha256(archive)
      end
      fetched = {}
      vim.system = function(argv, ...)
        if argv[1] == 'docker' then
          return {
            wait = function()
              return { code = loader_code, stdout = '', stderr = '' }
            end,
          }
        end
        if argv[1] ~= 'curl' then
          return original_system(argv, ...)
        end
        local dest
        for i, a in ipairs(argv) do
          if a == '-o' then
            dest = argv[i + 1]
          end
        end
        if argv[#argv]:match('/releases/expanded_assets/') then
          fetched[#fetched + 1] = argv[#argv]
          return {
            wait = function()
              return { code = 0, stdout = release_page(page_hex or nil), stderr = '' }
            end,
          }
        end
        -- `-I` is the release lookup, which also names `-o /dev/null`.
        if dest and not vim.tbl_contains(argv, '-I') then
          vim.fn.mkdir(vim.fs.dirname(dest), 'p')
          vim.uv.fs_copyfile(archive, dest)
          return {
            wait = function()
              return { code = 0, stdout = '', stderr = '' }
            end,
          }
        end
        return {
          wait = function()
            return {
              code = 0,
              stdout = '302 https://github.com/clangd/clangd/releases/tag/22.1.6',
              stderr = '',
            }
          end,
        }
      end
    end

    it('extracts a versioned package and links the directory, not the file', function()
      local archive = fixture_zip()
      stub(archive, 127) -- no musl loader: a glibc image

      local bin, err = provision.ensure(cfg(), APP, assert(adapters.get('clangd')), { root = ROOT })

      assert.is_nil(err)
      assert.equals('/opt/rift/clangd/bin/clangd', bin)

      local bin_dir = cache .. '/bin/linux-amd64'
      local target = vim.uv.fs_readlink(bin_dir .. '/clangd')
      -- The C library is part of the path, not just of the asset name.
      assert.equals('versions/clangd/gnu/22.1.6/clangd_22.1.6', target)
      assert.is_nil(target:match('^/'), 'the link is resolved inside the container')

      -- The whole point of this kind: the headers came along, beside the
      -- binary, through the same link.
      assert.equals(1, vim.fn.executable(bin_dir .. '/clangd/bin/clangd'))
      assert.equals(1, vim.fn.filereadable(bin_dir .. '/clangd/lib/clang/22/include/stddef.h'))

      vim.fn.delete(archive)
    end)

    it('does not hand a cached glibc build to a musl image', function()
      local archive = fixture_zip()
      stub(archive, 127)

      -- Install for a glibc image first, exactly as a developer's other
      -- project would have.
      assert.is_truthy(
        provision.ensure(cfg(), APP, assert(adapters.get('clangd')), { root = ROOT })
      )
      assert.equals(1, vim.fn.executable(cache .. '/bin/linux-amd64/clangd/bin/clangd'))

      -- Now the same platform, same cache, a musl image. The hot path is a
      -- stat on that link; without the libc check it would be reused and
      -- exec straight into a 127.
      stub(archive, 0) -- the musl loader is present
      local musl = vim.tbl_extend('force', APP, { image = 'sha256:' .. string.rep('b', 64) })
      local bin, err =
        provision.ensure(cfg(), musl, assert(adapters.get('clangd')), { root = ROOT })

      assert.is_nil(bin)
      assert.is_truthy(err:match('glibc'), err)

      vim.fn.delete(archive)
    end)

    describe('verification', function()
      -- clangd publishes no checksum file; the zip is checked against the
      -- sha256 GitHub lists for it on the release's asset page.
      it('checks the zip against the digest on the release page', function()
        local archive = fixture_zip()
        stub(archive, 127)

        local bin, err =
          provision.ensure(cfg(), APP, assert(adapters.get('clangd')), { root = ROOT })

        assert.is_nil(err)
        assert.equals('/opt/rift/clangd/bin/clangd', bin)
        assert.same({ 'https://github.com/clangd/clangd/releases/expanded_assets/22.1.6' }, fetched)
        vim.fn.delete(archive)
      end)

      it('rejects a zip whose digest does not match, and links nothing', function()
        local archive = fixture_zip()
        stub(archive, 127, string.rep('0', 64))

        local bin, err =
          provision.ensure(cfg(), APP, assert(adapters.get('clangd')), { root = ROOT })

        assert.is_nil(bin)
        assert.is_truthy(err:find('sha256 mismatch', 1, true), err)
        assert.equals(nil, vim.uv.fs_lstat(cache .. '/bin/linux-amd64/clangd'))
        vim.fn.delete(archive)
      end)

      it('refuses, rather than installing unverified, when the page lists no digest', function()
        local archive = fixture_zip()
        stub(archive, 127, false)

        local bin, err =
          provision.ensure(cfg(), APP, assert(adapters.get('clangd')), { root = ROOT })

        assert.is_nil(bin)
        assert.is_truthy(err:find('cannot verify clangd-linux-22.1.6.zip', 1, true), err)
        assert.equals(nil, vim.uv.fs_lstat(cache .. '/bin/linux-amd64/clangd'))
        vim.fn.delete(archive)
      end)
    end)
  end)
end)
