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
  local cache, fixtures, original_cache_dir, original_system, calls, options, tools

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
  --- GitHub's redirect to `tag`, or `lookup` verbatim; a `.sha256` fetch
  --- answers `sha256`; a download copies `archive` into place and then runs
  --- `during`, standing in for whatever another process does meanwhile.
  --- tar/unzip run for real, and are recorded too.
  ---@param opts { tag: string?, archive: string?, fail_download: boolean?,
  ---  sha256: string?, during: fun()?,
  ---  lookup: { code: integer?, stdout: string?, stderr: string? }? }
  local function stub_network(opts)
    vim.system = function(argv, sopts, ...)
      if argv[1] ~= 'curl' then
        tools[#tools + 1] = argv
        return original_system(argv, sopts, ...)
      end
      calls[#calls + 1] = argv
      options[#options + 1] = sopts or {}
      local code, stdout, stderr = 0, '', nil
      local dest
      for i, a in ipairs(argv) do
        if a == '-o' then
          dest = argv[i + 1]
        end
      end
      if vim.tbl_contains(argv, '-I') then
        local lookup = opts.lookup or {}
        code = lookup.code or 0
        stdout = lookup.stdout
          or ('302 ' .. argv[#argv]:gsub('/latest$', '/tag/' .. (opts.tag or 'v0.0.0')))
        stderr = lookup.stderr
      elseif dest then
        if opts.fail_download or not opts.archive then
          code = 22
        else
          vim.fn.mkdir(vim.fs.dirname(dest), 'p')
          vim.uv.fs_copyfile(opts.archive, dest)
          if opts.during then
            opts.during()
          end
        end
      elseif argv[#argv]:match('%.sha256$') then
        if opts.sha256 then
          stdout = opts.sha256
        else
          code = 22
        end
      end
      return {
        wait = function()
          return {
            code = code,
            stdout = stdout,
            stderr = stderr or (code == 0 and '' or 'curl: (22)'),
          }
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
    calls, options, tools = {}, {}, {}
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

  describe('when a host does not answer', function()
    --- Every curl answers `code` with `stderr`; nothing else is stubbed.
    local function stub_curl_exit(code, stderr)
      vim.system = function(argv, sopts, ...)
        if argv[1] ~= 'curl' then
          return original_system(argv, sopts, ...)
        end
        calls[#calls + 1] = argv
        return {
          wait = function()
            return { code = code, stdout = '', stderr = stderr }
          end,
        }
      end
    end

    it('names the host, keeps what curl said, and says what to check', function()
      local msg = provision.unreachable(
        'https://registry.npmjs.org/pyright/latest',
        6,
        'curl: (6) Could not resolve host: registry.npmjs.org\n'
      )

      assert.equals(
        'could not reach registry.npmjs.org (curl: (6) Could not resolve host: '
          .. 'registry.npmjs.org); check the network connection, proxy or VPN, '
          .. 'then run :RiftConnect',
        msg
      )
    end)

    it('covers the ways a connection fails before any answer', function()
      for _, code in ipairs({ 5, 6, 7, 35, 52, 55, 56 }) do
        local msg = provision.unreachable('https://h.example/x', code, 'curl: (' .. code .. ')')
        assert.is_truthy(msg and msg:find('could not reach h.example', 1, true), tostring(code))
      end
    end)

    it('calls a timeout or a stall what it is', function()
      local msg = provision.unreachable(
        'https://github.com/o/r/releases/download/v1/a.tar.gz',
        28,
        'curl: (28) Operation too slow.'
      )

      assert.is_truthy(msg:find('the connection to github.com stalled or timed out', 1, true))
      assert.is_truthy(msg:find('Operation too slow', 1, true))
      assert.is_truthy(msg:find('network', 1, true))
    end)

    it('leaves an answer that came back to the caller', function()
      -- 22 is `-f` on an HTTP error: the host answered, just not with a file.
      assert.is_nil(provision.unreachable('https://h.example/x', 22, 'curl: (22) 404'))
      -- 1 is how `exec` reports a curl it could not start.
      assert.is_nil(provision.unreachable('https://h.example/x', 1, 'ENOENT'))
      -- curl 8 over HTTP/2 reports `-f`'s HTTP error as 56, not 22: seen
      -- against a real 404 from github.com, 2026-09-19.
      assert.is_nil(
        provision.unreachable(
          'https://github.com/o/r/releases/download/v1/a.sha256',
          56,
          'curl: (56) The requested URL returned error: 404'
        )
      )
    end)

    it('says so for a download', function()
      stub_curl_exit(7, 'curl: (7) Failed to connect to github.com port 443')

      local ok, err = provision.download(
        'https://github.com/o/r/releases/download/v1/a.tar.gz',
        cache .. '/downloads/1-a.tar.gz'
      )

      assert.is_false(ok)
      assert.is_truthy(err:find('download failed (https://github.com/o/r/', 1, true), err)
      assert.is_truthy(err:find('could not reach github.com', 1, true), err)
      assert.is_truthy(err:find('Failed to connect', 1, true), err)
    end)

    it('says so for a checksum fetch', function()
      stub_curl_exit(6, 'curl: (6) Could not resolve host: nodejs.org')

      local body, err = provision.fetch('https://nodejs.org/dist/v24.21.0/SHASUMS256.txt')

      assert.is_nil(body)
      assert.is_truthy(err:find('SHASUMS256.txt', 1, true), err)
      assert.is_truthy(err:find('could not reach nodejs.org', 1, true), err)
    end)

    it('keeps the HTTP error for a host that answered', function()
      stub_curl_exit(22, 'curl: (22) The requested URL returned error: 404')

      local _, err = provision.fetch('https://github.com/o/r/releases/download/v1/a.sha256')

      assert.is_nil(err:find('could not reach', 1, true), err)
      assert.is_truthy(err:find('404', 1, true), err)
    end)
  end)

  describe('parse_github_digest()', function()
    local A, B, C = string.rep('a', 64), string.rep('b', 64), string.rep('c', 64)

    --- A release's asset page reduced to what is read: each asset's link,
    --- then its digest (GitHub shows it twice: the text and a copy button).
    local function page(assets)
      local out = {}
      for _, a in ipairs(assets) do
        out[#out + 1] = string.format(
          '<a href="/o/r/releases/download/v1/%s" rel="nofollow">%s</a>%s',
          a[1],
          a[1],
          a[2] and string.format('<span>sha256:%s</span><b value="sha256:%s"></b>', a[2], a[2])
            or ''
        )
      end
      return table.concat(out, '\n')
    end

    it("takes the asset's own digest, not a neighbour's", function()
      local html = page({ { 'a.zip.sig', A }, { 'a.zip', B }, { 'b.zip', C } })
      assert.equals(B, provision.parse_github_digest(html, 'o/r', 'v1', 'a.zip'))
    end)

    it('does not match an asset whose name extends this one', function()
      local html = page({ { 'a.tar.xz.sig', A }, { 'a.tar.xz', B } })
      assert.equals(B, provision.parse_github_digest(html, 'o/r', 'v1', 'a.tar.xz'))
      assert.equals(A, provision.parse_github_digest(html, 'o/r', 'v1', 'a.tar.xz.sig'))
    end)

    it('refuses an asset the page does not list', function()
      local hex, err = provision.parse_github_digest(page({ { 'b.zip', A } }), 'o/r', 'v1', 'a.zip')
      assert.is_nil(hex)
      assert.is_truthy(err:find('not on the release page', 1, true), err)
    end)

    it('refuses an asset listed with no digest, without reading the next one', function()
      local html = page({ { 'a.zip', nil }, { 'b.zip', A } })
      local hex, err = provision.parse_github_digest(html, 'o/r', 'v1', 'a.zip')
      assert.is_nil(hex)
      assert.is_truthy(err:find('no sha256', 1, true), err)
      -- Most often a release from before GitHub recorded digests: say so.
      assert.is_truthy(err:find('pin a newer version', 1, true), err)
    end)

    it('refuses two different digests for one asset', function()
      local html =
        page({ { 'a.zip', A } }):gsub('<b value="sha256:%x+">', '<b value="sha256:' .. B .. '">')
      local hex, err = provision.parse_github_digest(html, 'o/r', 'v1', 'a.zip')
      assert.is_nil(hex)
      assert.is_truthy(err:find('more than one', 1, true), err)
    end)

    it('refuses a release_checksum for a URL that is not a release asset', function()
      local sums, err =
        provision.release_checksum({ checksum = 'github_digest' }, 'https://example.com/a.zip')
      assert.is_nil(sums)
      assert.is_truthy(err:find('not a GitHub release asset', 1, true), err)
    end)
  end)

  describe('host_tools()', function()
    --- `{ tool = { servers } }`, for asserting without caring about order.
    local function by_tool(list)
      local out = {}
      for _, tool in ipairs(list) do
        out[tool.bin] = tool.servers
      end
      return out
    end

    it('derives each tool from the kind and the asset it downloads', function()
      local tools_needed = by_tool(provision.host_tools({
        {
          name = 'ty',
          provision = vim.tbl_extend('force', ADAPTER.provision, { checksum = 'sha256_file' }),
        },
        {
          name = 'clangd',
          provision = {
            kind = 'release_dir',
            repo = 'clangd/clangd',
            asset = function(p)
              return 'clangd-linux-' .. p.tag .. '.zip'
            end,
            dir = 'clangd',
            subdir = 'bin',
            bin = 'clangd',
          },
        },
        {
          name = 'rust_analyzer',
          provision = { kind = 'static_binary', repo = 'r/r', asset = 'ra-%s.gz', bin = 'ra' },
        },
        {
          name = 'biome',
          provision = { kind = 'static_binary', repo = 'b/b', asset = 'biome-%s', bin = 'biome' },
        },
        {
          name = 'pyright',
          provision = { kind = 'js_bundle', npm = 'pyright', entry = 'x.js', bin = 'node' },
        },
        {
          name = 'gopls',
          provision = { kind = 'go_install', module = 'm', bin = 'gopls', builder_image = 'g' },
        },
      }))

      assert.same(
        { 'biome', 'clangd', 'gopls', 'pyright', 'rust_analyzer', 'ty' },
        tools_needed.curl
      )
      assert.same({ 'pyright', 'ty' }, tools_needed.tar)
      -- Node is a `.tar.xz`: GNU tar hands that to `xz`.
      assert.same({ 'pyright' }, tools_needed.xz)
      assert.same({ 'clangd' }, tools_needed.unzip)
      assert.same({ 'rust_analyzer' }, tools_needed.gzip)
      assert.same({ 'pyright', 'ty' }, tools_needed.shasum)
    end)

    it('marks xz as needed on Linux only', function()
      local list = provision.host_tools({
        {
          name = 'pyright',
          provision = { kind = 'js_bundle', npm = 'pyright', entry = 'x.js', bin = 'node' },
        },
      })
      for _, tool in ipairs(list) do
        assert.equals(tool.bin == 'xz', tool.linux_only == true, tool.bin)
      end
    end)

    it('covers every adapter rift ships without failing on one', function()
      local all = {}
      for _, name in ipairs(require('rift.adapters.lsp').names()) do
        all[#all + 1] = require('rift.adapters.lsp').get(name)
      end
      local needed = by_tool(provision.host_tools(all))
      assert.is_true(vim.tbl_contains(needed.unzip, 'clangd'))
      assert.is_false(vim.tbl_contains(needed.unzip, 'biome'))
      assert.is_true(vim.tbl_contains(needed.gzip, 'rust_analyzer'))
      assert.is_false(vim.tbl_contains(needed.tar or {}, 'gopls'))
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
        'gocache/linux-arm64/' .. key,
        'gocache/linux-arm64/' .. other,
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
        cache .. '/gocache/linux-arm64/' .. key,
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
      assert.equals('https://github.com/astral-sh/ty/releases/latest', lookup)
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

    it("links a libc-sensitive build per C library, never moving the other's link", function()
      -- rust-analyzer's builds are libc-specific. A musl project's link, and
      -- the one link an older rift kept for both, stay where they are: a
      -- musl server that starts again must still find its own build.
      local sensitive = vim.deepcopy(ADAPTER)
      sensitive.provision.libc_sensitive = true
      local bin_dir = cache .. '/bin/linux-arm64'
      for _, libc in ipairs({ 'gnu', 'musl' }) do
        vim.fn.mkdir(bin_dir .. '/versions/ty/' .. libc .. '/v1', 'p')
        vim.fn.writefile({ libc }, bin_dir .. '/versions/ty/' .. libc .. '/v1/ty')
      end
      assert(provision.link(bin_dir .. '/ty-musl', 'versions/ty/musl/v1/ty'))
      assert(provision.link(bin_dir .. '/ty', 'versions/ty/musl/v1/ty'))
      local original_libc = provision.libc
      provision.libc = function()
        return 'gnu'
      end
      stub_network({ tag = 'v1' })

      local bin, err = provision.ensure(cfg(), APP, sensitive)
      provision.libc = original_libc

      assert.is_nil(err)
      assert.equals('/opt/rift/ty-gnu', bin)
      assert.equals('versions/ty/gnu/v1/ty', vim.uv.fs_readlink(bin_dir .. '/ty-gnu'))
      assert.equals('versions/ty/musl/v1/ty', vim.uv.fs_readlink(bin_dir .. '/ty-musl'))
      assert.equals('versions/ty/musl/v1/ty', vim.uv.fs_readlink(bin_dir .. '/ty'))
      -- The release lookup, and no download.
      assert.equals(1, #curls())
      assert.is_true(vim.tbl_contains(curls()[1], '-I'))
    end)

    it("keeps the release an older rift's shared link had, for its C library", function()
      -- An upgrade must not move the server to a newer release: only
      -- :RiftUpdate does that.
      local sensitive = vim.deepcopy(ADAPTER)
      sensitive.provision.libc_sensitive = true
      local bin_dir = cache .. '/bin/linux-arm64'
      vim.fn.mkdir(bin_dir .. '/versions/ty/gnu/v1', 'p')
      vim.fn.writefile({ 'gnu' }, bin_dir .. '/versions/ty/gnu/v1/ty')
      assert(provision.link(bin_dir .. '/ty', 'versions/ty/gnu/v1/ty'))
      local original_libc = provision.libc
      provision.libc = function()
        return 'gnu'
      end
      vim.system = function(argv)
        error('unexpected vim.system call: ' .. table.concat(argv, ' '))
      end

      local dry = provision.ensure(cfg(), APP, sensitive, { dry_run = true })
      local linked_by_dry_run = vim.uv.fs_lstat(bin_dir .. '/ty-gnu')
      local bin, err = provision.ensure(cfg(), APP, sensitive)
      provision.libc = original_libc

      assert.equals('/opt/rift/ty', dry)
      assert.is_nil(linked_by_dry_run)
      assert.is_nil(err)
      assert.equals('/opt/rift/ty-gnu', bin)
      assert.equals('versions/ty/gnu/v1/ty', vim.uv.fs_readlink(bin_dir .. '/ty-gnu'))
    end)

    it("runs a libc-sensitive build from its own C library's link with no network", function()
      local sensitive = vim.deepcopy(ADAPTER)
      sensitive.provision.libc_sensitive = true
      local bin_dir = cache .. '/bin/linux-arm64'
      vim.fn.mkdir(bin_dir .. '/versions/ty/musl/v1', 'p')
      vim.fn.writefile({ 'musl' }, bin_dir .. '/versions/ty/musl/v1/ty')
      assert(provision.link(bin_dir .. '/ty-musl', 'versions/ty/musl/v1/ty'))
      local original_libc = provision.libc
      provision.libc = function()
        return 'musl'
      end
      vim.system = function(argv)
        error('unexpected vim.system call: ' .. table.concat(argv, ' '))
      end

      local bin, err = provision.ensure(cfg(), APP, sensitive)
      provision.libc = original_libc

      assert.is_nil(err)
      assert.equals('/opt/rift/ty-musl', bin)
    end)

    it("never runs a binary placed by hand at a libc-sensitive server's plain name", function()
      -- rift owns `bin/<platform>/`; a pin is how to choose a version. A
      -- regular file names no C library, so it is not adopted either.
      local sensitive = vim.deepcopy(ADAPTER)
      sensitive.provision.libc_sensitive = true
      vim.fn.mkdir(cache .. '/bin/linux-arm64', 'p')
      vim.fn.writefile({ 'bin' }, cache .. '/bin/linux-arm64/ty')
      local original_libc = provision.libc
      provision.libc = function()
        return 'gnu'
      end
      vim.system = function(argv)
        error('unexpected vim.system call: ' .. table.concat(argv, ' '))
      end

      local bin, err = provision.ensure(cfg(), APP, sensitive, { dry_run = true })
      provision.libc = original_libc

      assert.is_nil(bin)
      assert.is_truthy(err)
      assert.is_nil(vim.uv.fs_lstat(cache .. '/bin/linux-arm64/ty-gnu'))
    end)

    it('runs a pinned version already extracted from its own directory, without network', function()
      vim.fn.mkdir(cache .. '/bin/linux-arm64/versions/ty/v0.0.70', 'p')
      vim.fn.writefile({ 'old' }, cache .. '/bin/linux-arm64/versions/ty/v0.0.70/ty')
      vim.fn.mkdir(cache .. '/bin/linux-arm64/versions/ty/v0.0.79', 'p')
      vim.fn.writefile({ 'new' }, cache .. '/bin/linux-arm64/versions/ty/v0.0.79/ty')
      assert(provision.link(cache .. '/bin/linux-arm64/ty', 'versions/ty/v0.0.79/ty'))
      vim.system = function(argv)
        error('unexpected vim.system call: ' .. table.concat(argv, ' '))
      end

      assert.equals(
        '/opt/rift/versions/ty/v0.0.70/ty',
        provision.ensure(cfg(), APP, ADAPTER, { version = 'v0.0.70' })
      )
      -- The link is what every other project on this machine runs.
      assert.equals('versions/ty/v0.0.79/ty', vim.uv.fs_readlink(cache .. '/bin/linux-arm64/ty'))
    end)

    it('uses a pinned tag verbatim, skips the release lookup and leaves the link alone', function()
      local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
      vim.fn.mkdir(cache .. '/bin/linux-arm64/versions/ty/v0.0.79', 'p')
      vim.fn.writefile({ 'new' }, cache .. '/bin/linux-arm64/versions/ty/v0.0.79/ty')
      assert(provision.link(cache .. '/bin/linux-arm64/ty', 'versions/ty/v0.0.79/ty'))
      stub_network({ archive = archive })

      assert.equals(
        '/opt/rift/versions/ty/v0.0.70/ty-aarch64-unknown-linux-musl/ty',
        provision.ensure(cfg(), APP, ADAPTER, { version = 'v0.0.70' })
      )

      assert.equals(1, #curls())
      assert.is_truthy(curls()[1][#curls()[1]]:find('/download/v0.0.70/', 1, true))
      assert.equals('versions/ty/v0.0.79/ty', vim.uv.fs_readlink(cache .. '/bin/linux-arm64/ty'))
      assert.equals(
        1,
        vim.fn.executable(
          cache .. '/bin/linux-arm64/versions/ty/v0.0.70/ty-aarch64-unknown-linux-musl/ty'
        )
      )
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

    it('reports a failed download with the URL, leaves no link and logs nothing', function()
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
      -- The error is returned, and the caller logs it: logging here too is
      -- what showed every provisioning failure twice.
      assert.same(
        {},
        vim.tbl_filter(function(n)
          return n.level == vim.log.levels.ERROR
        end, notified)
      )
    end)

    it('downloads and extracts into paths of its own, with a stall timeout', function()
      local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
      stub_network({ tag = 'v0.0.79', archive = archive })
      local pid = tostring(vim.fn.getpid())

      assert.equals('/opt/rift/ty', provision.ensure(cfg(), APP, ADAPTER))

      local download = calls[2]
      local dest = download[H.index_of(download, '-o') + 1]
      assert.is_truthy(vim.fs.basename(dest):find(pid, 1, true), dest)
      assert.equals('30', download[H.index_of(download, '--speed-time') + 1])
      assert.equals('1024', download[H.index_of(download, '--speed-limit') + 1])
      assert.equals(900000, options[2].timeout)

      local tar = tools[1]
      assert.equals('tar', tar[1])
      assert.equals(
        cache .. '/bin/linux-arm64/versions/ty/.v0.0.79.' .. pid,
        tar[H.index_of(tar, '-C') + 1]
      )
      assert.same({ 'v0.0.79' }, vim.fn.readdir(cache .. '/bin/linux-arm64/versions/ty'))
    end)

    it('keeps a version another process finished first, and removes its own', function()
      local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
      local theirs = cache .. '/bin/linux-arm64/versions/ty/v0.0.79/ty-aarch64-unknown-linux-musl'
      stub_network({
        tag = 'v0.0.79',
        archive = archive,
        during = function()
          vim.fn.mkdir(theirs, 'p')
          vim.fn.writefile({ 'theirs' }, theirs .. '/ty')
        end,
      })

      local bin, err = provision.ensure(cfg(), APP, ADAPTER)

      assert.is_nil(err)
      assert.equals('/opt/rift/ty', bin)
      local link = cache .. '/bin/linux-arm64/ty'
      assert.equals(
        'versions/ty/v0.0.79/ty-aarch64-unknown-linux-musl/ty',
        vim.uv.fs_readlink(link)
      )
      assert.same({ 'theirs' }, vim.fn.readfile(link))
      assert.same({ 'v0.0.79' }, vim.fn.readdir(cache .. '/bin/linux-arm64/versions/ty'))
    end)

    it('replaces a version directory an earlier failure left without the binary', function()
      local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
      local broken = cache .. '/bin/linux-arm64/versions/ty/v0.0.79'
      vim.fn.mkdir(broken .. '/half', 'p')
      stub_network({ tag = 'v0.0.79', archive = archive })

      local bin, err = provision.ensure(cfg(), APP, ADAPTER)

      assert.is_nil(err)
      assert.equals('/opt/rift/ty', bin)
      assert.same({ '#!/bin/sh', 'echo ty' }, vim.fn.readfile(cache .. '/bin/linux-arm64/ty'))
      assert.equals(0, vim.fn.isdirectory(broken .. '/half'))
      assert.same({ 'v0.0.79' }, vim.fn.readdir(cache .. '/bin/linux-arm64/versions/ty'))
    end)

    describe('with a published .sha256', function()
      local checked = vim.tbl_extend('force', ADAPTER, {
        provision = vim.tbl_extend('force', ADAPTER.provision, { checksum = 'sha256_file' }),
      })

      local function sha256(path)
        return original_system({ 'shasum', '-a', '256', path }):wait().stdout:match('^(%x+)')
      end

      it('installs an asset whose checksum matches', function()
        local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
        stub_network({
          tag = 'v0.0.79',
          archive = archive,
          sha256 = sha256(archive) .. '  ty-aarch64-unknown-linux-musl.tar.gz\n',
        })

        local bin, err = provision.ensure(cfg(), APP, checked)

        assert.is_nil(err)
        assert.equals('/opt/rift/ty', bin)
        assert.equals(
          'https://github.com/astral-sh/ty/releases/download/v0.0.79/'
            .. 'ty-aarch64-unknown-linux-musl.tar.gz.sha256',
          calls[2][#calls[2]]
        )
      end)

      it('rejects an asset whose checksum does not match, and links nothing', function()
        local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
        stub_network({
          tag = 'v0.0.79',
          archive = archive,
          sha256 = string.rep('0', 64) .. '  ty-aarch64-unknown-linux-musl.tar.gz\n',
        })

        local bin, err = provision.ensure(cfg(), APP, checked)

        assert.is_nil(bin)
        assert.is_truthy(err:find('sha256 mismatch', 1, true), err)
        assert.equals(0, vim.fn.filereadable(cache .. '/bin/linux-arm64/ty'))
        assert.same({}, vim.fn.glob(cache .. '/downloads/*.tar.gz', false, true))
        assert.equals(0, vim.fn.isdirectory(cache .. '/bin/linux-arm64/versions/ty/v0.0.79'))
      end)

      it('refuses when the checksum cannot be fetched', function()
        local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
        stub_network({ tag = 'v0.0.79', archive = archive })

        local bin, err = provision.ensure(cfg(), APP, checked)

        assert.is_nil(bin)
        assert.is_truthy(err:find('.sha256', 1, true), err)
        assert.equals(0, vim.fn.filereadable(cache .. '/bin/linux-arm64/ty'))
      end)
    end)

    describe('the latest release', function()
      it('is read from the redirect github.com answers, not the rate-limited API', function()
        stub_network({ tag = 'v0.0.79' })

        provision.ensure(cfg(), APP, ADAPTER)

        local lookup = calls[1]
        assert.equals('https://github.com/astral-sh/ty/releases/latest', lookup[#lookup])
        -- A HEAD request that does not follow the redirect: the tag is in it.
        assert.is_true(vim.tbl_contains(lookup, '-I'))
        assert.is_false(vim.tbl_contains(lookup, '-L'))
        for _, argv in ipairs(calls) do
          assert.is_nil(table.concat(argv, ' '):find('api.github.com', 1, true))
        end
        assert.is_truthy(calls[2][#calls[2]]:find('/releases/download/v0.0.79/', 1, true))
      end)

      it('keeps a tag that contains slashes whole', function()
        -- biome tags its releases `@biomejs/biome@<version>`.
        stub_network({
          lookup = {
            stdout = '302 https://github.com/biomejs/biome/releases/tag/@biomejs/biome@2.5.14',
          },
        })

        assert.equals(
          '@biomejs/biome@2.5.14',
          provision.github_latest('biomejs/biome', cache .. '/downloads')
        )
      end)

      it('decodes a percent-encoded tag', function()
        stub_network({
          lookup = {
            stdout = '302 https://github.com/biomejs/biome/releases/tag/'
              .. '%40biomejs%2Fbiome%402.5.14',
          },
        })

        assert.equals(
          '@biomejs/biome@2.5.14',
          provision.github_latest('biomejs/biome', cache .. '/downloads')
        )
      end)

      it('says when github.com cannot be reached, with what curl said', function()
        stub_network({
          lookup = {
            code = 6,
            stdout = '000 ',
            stderr = 'curl: (6) Could not resolve host: github.com',
          },
        })

        local bin, err = provision.ensure(cfg(), APP, ADAPTER)

        assert.is_nil(bin)
        assert.is_truthy(err:find('could not reach github.com', 1, true), err)
        assert.is_truthy(err:find('Could not resolve host: github.com', 1, true), err)
        assert.is_truthy(err:find('network', 1, true), err)
        -- Nothing was downloaded, and a failed lookup is not cached.
        assert.equals(1, #calls)
        assert.equals(0, vim.fn.filereadable(cache .. '/downloads/astral-sh/ty.latest'))
      end)

      it('says when the repository does not exist', function()
        stub_network({ lookup = { stdout = '404 ' } })

        local _, err = provision.github_latest('astral-sh/nope', cache .. '/downloads')

        assert.is_truthy(err:find('not found', 1, true), err)
        assert.is_truthy(err:find('github.com/astral-sh/nope', 1, true), err)
      end)

      it('says when the repository has published no release', function()
        -- GitHub sends `latest` to the releases page when there is none.
        stub_network({ lookup = { stdout = '302 https://github.com/o/r/releases' } })

        local _, err = provision.github_latest('o/r', cache .. '/downloads')

        assert.is_truthy(err:find('no published release', 1, true), err)
      end)

      it('reports any other answer with its status', function()
        stub_network({ lookup = { stdout = '429 ' } })

        local _, err = provision.github_latest('o/r', cache .. '/downloads')

        assert.is_truthy(err:find('429', 1, true), err)
      end)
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

    describe('dry_run', function()
      it('answers from the cache and never reaches the network', function()
        vim.fn.mkdir(cache .. '/bin/linux-arm64/versions/ty/v1', 'p')
        vim.fn.writefile({ 'bin' }, cache .. '/bin/linux-arm64/versions/ty/v1/ty')
        assert(provision.link(cache .. '/bin/linux-arm64/ty', 'versions/ty/v1/ty'))
        vim.system = function(argv)
          error('unexpected vim.system call: ' .. table.concat(argv, ' '))
        end

        local bin, err = provision.ensure(cfg(), APP, ADAPTER, { dry_run = true })

        assert.is_nil(err)
        assert.equals('/opt/rift/ty', bin)
      end)

      it("answers a pin with the version's own path", function()
        vim.fn.mkdir(cache .. '/bin/linux-arm64/versions/ty/v0.0.70', 'p')
        vim.fn.writefile({ 'old' }, cache .. '/bin/linux-arm64/versions/ty/v0.0.70/ty')
        vim.system = function(argv)
          error('unexpected vim.system call: ' .. table.concat(argv, ' '))
        end

        assert.equals(
          '/opt/rift/versions/ty/v0.0.70/ty',
          provision.ensure(cfg(), APP, ADAPTER, { version = 'v0.0.70', dry_run = true })
        )
      end)

      it('reports what is missing instead of downloading it', function()
        stub_network({ tag = 'v0.0.79' })

        local bin, err = provision.ensure(cfg(), APP, ADAPTER, { dry_run = true })

        assert.is_nil(bin)
        assert.is_truthy(err:find('no ty in the cache', 1, true), err)
        assert.equals(0, #curls())
      end)
    end)
  end)

  describe('update()', function()
    --- A cache holding `tag`, linked, as a first install leaves it.
    ---@param tag string
    local function installed(tag)
      local dir = cache .. '/bin/linux-arm64/versions/ty/' .. tag
      vim.fn.mkdir(dir, 'p')
      vim.fn.writefile({ tag }, dir .. '/ty')
      assert(provision.link(cache .. '/bin/linux-arm64/ty', 'versions/ty/' .. tag .. '/ty'))
    end

    it('downloads and relinks when github has a newer tag', function()
      installed('v0.0.70')
      local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
      stub_network({ tag = 'v0.0.79', archive = archive })

      local result, err = provision.update(cfg(), APP, ADAPTER)

      assert.is_nil(err)
      assert.is_true(result.changed)
      assert.equals('v0.0.79', result.tag)
      assert.equals(
        'versions/ty/v0.0.79/ty-aarch64-unknown-linux-musl/ty',
        vim.uv.fs_readlink(cache .. '/bin/linux-arm64/ty')
      )
    end)

    it('ignores the day-old cached answer', function()
      installed('v0.0.70')
      vim.fn.mkdir(cache .. '/downloads/astral-sh', 'p')
      vim.fn.writefile({ 'v0.0.70' }, cache .. '/downloads/astral-sh/ty.latest')
      local archive = fixture_tarball('ty.tar.gz', 'ty-aarch64-unknown-linux-musl', 'ty')
      stub_network({ tag = 'v0.0.79', archive = archive })

      local result, err = provision.update(cfg(), APP, ADAPTER)

      assert.is_nil(err)
      assert.is_true(result.changed)
      assert.equals('v0.0.79', result.tag)
      -- and the fresh answer replaces the stale one
      assert.same({ 'v0.0.79' }, vim.fn.readfile(cache .. '/downloads/astral-sh/ty.latest'))
    end)

    it('downloads nothing when the link already resolves into the latest tag', function()
      installed('v0.0.79')
      stub_network({ tag = 'v0.0.79' })

      local result, err = provision.update(cfg(), APP, ADAPTER)

      assert.is_nil(err)
      assert.is_false(result.changed)
      assert.equals('v0.0.79', result.tag)
      assert.equals(1, #curls(), 'only the release lookup')
      assert.equals('versions/ty/v0.0.79/ty', vim.uv.fs_readlink(cache .. '/bin/linux-arm64/ty'))
    end)

    it('skips a server the caller named a version for', function()
      installed('v0.0.70')
      vim.system = function(argv)
        error('unexpected vim.system call: ' .. table.concat(argv, ' '))
      end

      local result, err = provision.update(cfg(), APP, ADAPTER, { version = 'v0.0.70' })

      assert.is_nil(err)
      assert.is_false(result.changed)
      assert.is_true(result.pinned)
      assert.equals('v0.0.70', result.tag)
    end)
  end)
end)
