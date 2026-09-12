--- biome, and the writable scratch mount it exists to prove out: the state
--- directory under the host cache, the seam that merges an adapter's mounts
--- with the language's, and the `run.argv` rule that a writable mount is the
--- one without `:ro`.
local adapters = require('rift.adapters.lsp')
local lsp = require('rift.lsp')
local provision = require('rift.provision')
local run = require('rift.run')
local static_binary = require('rift.provision.static_binary')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'web-app-1',
  image = 'sha256:' .. string.rep('a', 64),
  image_ref = 'web:latest',
  running = true,
  user = '',
  env = { 'PATH=/usr/local/bin:/usr/bin:/bin' },
  workdir = '/app',
  mounts = {},
  platform = 'linux/arm64',
}

local ROOT = '/Users/me/web'

local function cfg()
  return { docker = { bin = 'docker', args = {} }, run = { extra_args = {} } }
end

---@param info table?
---@return table conf
local function inject(info)
  local adapter = assert(adapters.get('biome'))
  local resolved = {
    language = 'javascript',
    env = {},
    workdir = ROOT,
    info = info or {},
  }
  local mounts, state = lsp.mounts(resolved, adapter)
  return adapter.inject({
    cfg = cfg(),
    app = APP,
    root = ROOT,
    resolved = resolved,
    server_bin = '/opt/rift/biome',
    name = run.name(ROOT, 'biome'),
    bin_mount = '/cache/bin/linux-arm64',
    extra_mounts = mounts,
    state_dir = state,
  })
end

--- Every `-v` value on an argv.
local function binds(argv)
  local out = {}
  for i, a in ipairs(argv) do
    if a == '-v' then
      out[#out + 1] = argv[i + 1]
    end
  end
  return out
end

describe('rift.adapters.lsp.biome', function()
  local cache, original_cache_dir

  before_each(function()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
  end)

  after_each(function()
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
  end)

  describe('registration', function()
    it('serves javascript but is never a default', function()
      assert.is_true(vim.tbl_contains(adapters.candidates('javascript'), 'biome'))
      -- A linter is opted into, the way `ruff` is for Python: it attaches
      -- alongside a checker because the developer said so, never instead of
      -- one because rift guessed.
      assert.is_false(vim.tbl_contains(adapters.for_language(cfg(), 'javascript'), 'biome'))
    end)

    it('covers the formats biome owns, not just JS and TS', function()
      local filetypes = assert(adapters.get('biome')).filetypes
      for _, ft in ipairs({ 'typescript', 'typescriptreact', 'json', 'jsonc', 'css' }) do
        assert.is_true(vim.tbl_contains(filetypes, ft), 'biome is missing ' .. ft)
      end
    end)

    it('needs nothing from the image', function()
      assert.same({}, assert(adapters.get('biome')).requires)
    end)
  end)

  describe('the state directory', function()
    it('creates it under the cache and hands back both paths', function()
      local host, mount_at = provision.state_dir('biome')

      assert.equals(cache .. '/state/biome', host)
      assert.equals('/opt/rift-state/biome', mount_at)
      assert.equals(1, vim.fn.isdirectory(host))
      -- Never inside the read-only mount: `/opt/rift` stays read-only, which
      -- is what makes "rift never writes into a container" true.
      assert.is_nil(mount_at:match('^' .. vim.pesc(provision.RIFT_BIN) .. '/'))
    end)

    it('is writable by a container running as another uid', function()
      local host = provision.state_dir('biome')
      local mode = assert(vim.uv.fs_stat(host)).mode

      -- The daemon exits if it cannot write its log, and the app's user need
      -- not be the host's.
      assert.equals(7, bit.band(bit.rshift(mode, 3), 7))
      assert.equals(7, bit.band(mode, 7))
    end)

    it('prunes scratch files a week old, and keeps the rest', function()
      local host = provision.state_dir('biome')

      ---@param name string
      ---@param days_old integer
      local function plant(name, days_old)
        local path = host .. '/' .. name
        vim.fn.writefile({ 'log' }, path)
        local when = os.time() - days_old * 24 * 60 * 60
        assert(vim.uv.fs_utime(path, when, when))
        return path
      end

      local stale = plant('server.log.old', 40)
      local older = plant('server.log.older', 8)
      local fresh = plant('server.log.today', 0)
      local recent = plant('server.log.recent', 6)
      vim.fn.mkdir(host .. '/subdir', 'p')

      -- Nothing that writes here cleans up after itself: biome keeps one log
      -- file per hour of use and prunes none of them.
      provision.state_dir('biome')

      assert.equals(0, vim.fn.filereadable(stale), 'a 40-day-old file survived')
      assert.equals(0, vim.fn.filereadable(older), 'an 8-day-old file survived')
      assert.equals(1, vim.fn.filereadable(fresh), "today's log was pruned")
      assert.equals(1, vim.fn.filereadable(recent), 'a 6-day-old log was pruned')
      -- Structure a server made for itself is not rift's to remove.
      assert.equals(1, vim.fn.isdirectory(host .. '/subdir'), 'a directory was pruned')
    end)

    it('prunes without being able to fail an attach', function()
      -- It runs on the attach path, so a directory that cannot be read is at
      -- worst something to clean up on the next connect.
      assert.has_no.errors(function()
        provision.state_dir('never-used-before')
      end)
    end)

    it('gives each server its own, so two daemons never share a log', function()
      local a = provision.state_dir('biome')
      local b = provision.state_dir('other')
      assert.are_not.equals(a, b)
    end)

    it('exists before the argv is built, or the daemon races the mount', function()
      -- `inject` is called while the config is assembled and the client may
      -- spawn the container immediately; a directory created later is too
      -- late, because biome does not create one and exits instead.
      local conf = inject()
      local host = cache .. '/state/biome'
      assert.equals(1, vim.fn.isdirectory(host))
      assert.is_true(vim.tbl_contains(binds(conf.cmd), host .. ':/opt/rift-state/biome'))
    end)
  end)

  describe('the seam', function()
    it("merges the adapter's mount with the language's", function()
      local nm = { volume = 'web_node_modules', dst = ROOT .. '/node_modules' }
      local conf = inject({ extra_mounts = { nm } })
      local mounted = binds(conf.cmd)

      -- Both sources arrive, because `run.argv` takes one list.
      assert.is_true(
        vim.tbl_contains(mounted, 'web_node_modules:' .. ROOT .. '/node_modules'),
        "the language's node_modules mount was dropped"
      )
      assert.is_true(
        vim.tbl_contains(mounted, cache .. '/state/biome:/opt/rift-state/biome'),
        "the adapter's state mount was dropped"
      )
    end)

    it("leaves the language's list untouched", function()
      local info = { extra_mounts = {} }
      lsp.mounts({ info = info }, assert(adapters.get('biome')))
      -- The resolution is memoised per image; appending to it in place would
      -- grow the list on every attach.
      assert.same({}, info.extra_mounts)
    end)

    it('gives a stateless adapter no scratch directory at all', function()
      local mounts, state = lsp.mounts({ info = {} }, assert(adapters.get('tsc')))

      assert.same({}, mounts)
      assert.is_nil(state)
      assert.equals(0, vim.fn.isdirectory(cache .. '/state/tsc'))
    end)
  end)

  describe('the argv', function()
    it('runs lsp-proxy with --log-path inside the state mount', function()
      local conf = inject()

      assert.equals('docker', conf.cmd[1])
      assert.equals('/opt/rift/biome', conf.cmd[vim.fn.index(conf.cmd, '--entrypoint') + 2])
      assert.equals('lsp-proxy', conf.cmd[#conf.cmd - 1])
      assert.equals('--log-path=/opt/rift-state/biome', conf.cmd[#conf.cmd])
      assert.equals(ROOT, conf.root_dir)
    end)

    it('mounts the scratch space writable and /opt/rift read-only', function()
      local mounted = binds(inject().cmd)

      local state, bin
      for _, b in ipairs(mounted) do
        state = b:match('^(.*):/opt/rift%-state/biome$') and b or state
        bin = b:match(':/opt/rift:ro$') and b or bin
      end

      assert.is_truthy(state, 'no state mount in the argv')
      -- The whole point: no `:ro`, or the daemon cannot write its log.
      assert.is_nil(state:match(':ro$'), 'the state mount is read-only: ' .. state)
      assert.is_truthy(bin, '/opt/rift is no longer read-only')
    end)

    it('does not null processId: it is a Rust binary, not vscode-languageserver', function()
      assert.is_nil(inject().before_init)
    end)
  end)

  describe('the release asset', function()
    local desc = require('rift.adapters.lsp.biome').provision

    it('takes the musl build, spelled the npm way', function()
      -- biome says `x64`/`arm64` where a release tarball would say
      -- `x86_64`/`aarch64`, and publishes musl for both.
      assert.equals(
        'biome-linux-arm64-musl',
        static_binary.asset_name(desc, assert(provision.platform(APP)), 'x')
      )
      assert.equals(
        'biome-linux-x64-musl',
        static_binary.asset_name(
          desc,
          assert(provision.platform({ platform = 'linux/amd64' })),
          'x'
        )
      )
    end)
  end)
end)
