--- The rust-analyzer adapter's `inject()` output, its release-asset choice,
--- and the build-directory mount it passes through.
local adapters = require('rift.adapters.lsp')
local lsp = require('rift.lsp')
local provision = require('rift.provision')
local run = require('rift.run')
local static_binary = require('rift.provision.static_binary')
local H = require('tests.helpers')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'svc-app-1',
  image = 'sha256:' .. string.rep('a', 64),
  image_ref = 'svc:latest',
  running = true,
  user = '',
  env = { 'PATH=/usr/local/cargo/bin:/usr/bin:/bin' },
  workdir = '/app',
  mounts = {},
  platform = 'linux/arm64',
}

local ROOT = '/Users/me/svc'
local TARGET = '/opt/rift-target'

local cfg = H.cfg

---@param info table?
---@return table conf
local function inject(info)
  local adapter = assert(adapters.get('rust_analyzer'))
  local resolved = {
    language = 'rust',
    env = info and info.env or {},
    workdir = ROOT,
    info = info or { extra_mounts = {} },
  }
  local mounts, state = lsp.mounts(resolved, adapter)
  return adapter.inject({
    cfg = cfg(),
    app = APP,
    root = ROOT,
    resolved = resolved,
    server_bin = '/opt/rift/rust-analyzer',
    name = run.name(ROOT, 'rust_analyzer'),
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

describe('rift.adapters.lsp.rust_analyzer', function()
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

  it('registers under the name Neovim knows it by', function()
    -- With a hyphen, rift's server and the one a user enabled in their own
    -- config would be two different servers and both would attach.
    assert.is_true(vim.tbl_contains(adapters.candidates('rust'), 'rust_analyzer'))
    assert.same({ 'rust_analyzer' }, adapters.for_language(cfg(), 'rust'))
    assert.same({ 'rust' }, assert(adapters.get('rust_analyzer')).filetypes)
  end)

  it('runs the binary from the mount with no subcommand', function()
    local conf = inject()

    assert.equals('docker', conf.cmd[1])
    assert.equals('/opt/rift/rust-analyzer', conf.cmd[vim.fn.index(conf.cmd, '--entrypoint') + 2])
    -- The image id is the last word: nothing follows it, so the server is
    -- started with no arguments at all.
    assert.equals(APP.image, conf.cmd[#conf.cmd])
    assert.equals(ROOT, H.root_for(conf, ROOT .. '/a'))
  end)

  it('does not null processId: `lsp-server` has no pid watchdog', function()
    assert.is_nil(inject().before_init)
  end)

  it('declares cargo, because that is what resolves the crate graph', function()
    local requires = assert(adapters.get('rust_analyzer')).requires
    assert.equals(1, #requires)
    assert.equals('cargo', requires[1].bin)
    assert.is_truthy(requires[1].why:match('cargo metadata'))
  end)

  it('mounts the build directory and names it in the environment', function()
    local host = cache .. '/target/linux-arm64/svc-abc123'
    local conf = inject({
      env = { CARGO_TARGET_DIR = TARGET },
      extra_mounts = { { source = host, dst = TARGET } },
    })

    assert.is_true(vim.tbl_contains(binds(conf.cmd), host .. ':' .. TARGET))

    -- The env reaches the server through the env file, never argv: it may
    -- sit beside secrets from `.Config.Env` and argv is visible in `ps`.
    local envfile = conf.cmd[vim.fn.index(conf.cmd, '--env-file') + 2]
    assert.is_true(vim.tbl_contains(vim.fn.readfile(envfile), 'CARGO_TARGET_DIR=' .. TARGET))
  end)

  -- The file is read when the container starts, which is later than this:
  -- on the first `.rs` buffer, and again on every restart. Anything that
  -- runs a container in between must leave it alone.
  it('keeps CARGO_TARGET_DIR through another server and a probe', function()
    local conf = inject({
      env = { CARGO_TARGET_DIR = TARGET },
      extra_mounts = { { source = cache .. '/target', dst = TARGET } },
    })
    local envfile = conf.cmd[vim.fn.index(conf.cmd, '--env-file') + 2]

    local ty = assert(adapters.get('ty'))
    ty.inject({
      cfg = cfg(),
      app = APP,
      root = ROOT,
      resolved = { language = 'python', env = {}, workdir = ROOT, info = {} },
      server_bin = '/opt/rift/ty',
      name = run.name(ROOT, 'ty'),
      bin_mount = '/cache/bin/linux-arm64',
      extra_mounts = {},
    })
    local _, restore = H.stub_system({ { entrypoint = 'rustc' } })
    local ok, err = pcall(run.probe, cfg(), APP, ROOT, 'rustc', { '--print', 'sysroot' })
    restore()
    assert.is_true(ok, err)

    assert.is_true(vim.tbl_contains(vim.fn.readfile(envfile), 'CARGO_TARGET_DIR=' .. TARGET))
  end)

  it('mounts nothing extra when the app already set CARGO_TARGET_DIR', function()
    local conf = inject({ env = {}, extra_mounts = {} })
    for _, bind in ipairs(binds(conf.cmd)) do
      assert.is_nil(bind:match('rift%-target'), bind)
    end
  end)

  describe('the release asset', function()
    local desc = require('rift.adapters.lsp.rust_analyzer').provision

    ---@param arch string `linux/amd64` or `linux/arm64`
    ---@param libc string `gnu` or `musl`
    local function asset(arch, libc)
      local platform = assert(provision.platform({ platform = arch }))
      return static_binary.asset_name(
        desc,
        vim.tbl_extend('force', platform, { libc = libc }),
        '2026-09-07'
      )
    end

    -- None of these assets is static, so the libc has to match the image:
    -- the wrong one cannot be exec'd at all and comes back as a bare 127.
    it('follows the image C library, not the architecture', function()
      assert.equals('rust-analyzer-x86_64-unknown-linux-gnu.gz', asset('linux/amd64', 'gnu'))
      assert.equals('rust-analyzer-x86_64-unknown-linux-musl.gz', asset('linux/amd64', 'musl'))
      assert.equals('rust-analyzer-aarch64-unknown-linux-gnu.gz', asset('linux/arm64', 'gnu'))
    end)

    it('refuses the one combination the project does not publish', function()
      -- aarch64 musl. A clear sentence beats a binary that exits 127 before
      -- running any of its own code.
      local name, err = asset('linux/arm64', 'musl')
      assert.is_nil(name)
      assert.is_truthy(err:match('no musl build'), err)
      assert.is_truthy(err:match('aarch64'), err)
      assert.is_truthy(err:match('rust:1'), err)
    end)
  end)

  describe('provision.libc()', function()
    --- Answer `code` for the musl loader probe and 0 for anything else.
    ---
    --- Each case uses its own image id: `libc` memoises per image, which is
    --- what keeps it to one container per session.
    ---@param code integer
    ---@return table app
    local function image_answering(code, id)
      local original = vim.system
      vim.system = function(argv)
        local entry
        for i, a in ipairs(argv) do
          if a == '--entrypoint' then
            entry = argv[i + 1]
          end
        end
        local answer = entry and entry:match('ld%-musl') and code or 0
        return {
          wait = function()
            return { code = answer, stdout = '', stderr = '' }
          end,
        }
      end
      return vim.tbl_extend('force', APP, { image = 'sha256:' .. string.rep(id, 64) }),
        function()
          vim.system = original
        end
    end

    it('reads musl from the loader being there, not from it succeeding', function()
      -- musl's loader exits 1 on `--version`. Treating success as the signal
      -- would report every Alpine image as glibc.
      local app, restore = image_answering(1, 'b')
      assert.equals('musl', provision.libc(cfg(), app, ROOT))
      restore()
    end)

    it('reads glibc from docker 127: the loader is not in the image', function()
      local app, restore = image_answering(127, 'c')
      assert.equals('gnu', provision.libc(cfg(), app, ROOT))
      restore()
    end)

    it('falls back to glibc when docker could not run the probe at all', function()
      -- 125 is docker itself failing. A broken daemon is not evidence of an
      -- Alpine image, and glibc is what every mainstream base ships.
      local app, restore = image_answering(125, 'd')
      assert.equals('gnu', provision.libc(cfg(), app, ROOT))
      restore()
    end)

    it('treats a probe that timed out as could not tell', function()
      -- 124 is the timeout's code, not the loader's: no evidence of musl.
      local app, restore = image_answering(124, 'f')
      assert.equals('gnu', provision.libc(cfg(), app, ROOT))
      restore()
    end)

    it('saves its answer, and a later session asks the image nothing', function()
      local app, restore = image_answering(1, '1')
      assert.equals('musl', provision.libc(cfg(), app, ROOT))
      restore()

      provision.forget() -- a new Neovim: no memo, the same cache
      local calls, restore_stub = H.stub_system({})
      assert.equals('musl', provision.libc(cfg(), app, ROOT))
      restore_stub()
      assert.same({}, calls)
    end)

    it('saves nothing it could not tell', function()
      local app, restore = image_answering(125, '2')
      assert.equals('gnu', provision.libc(cfg(), app, ROOT))
      restore()

      provision.forget()
      local calls, restore_stub = H.stub_system({})
      provision.libc(cfg(), app, ROOT)
      restore_stub()
      assert.equals(1, #calls)
    end)

    it('asks once per image, then answers from memory', function()
      local app, restore = image_answering(1, 'e')
      assert.equals('musl', provision.libc(cfg(), app, ROOT))
      restore()
      -- With `vim.system` restored, a second probe would really run docker.
      assert.equals('musl', provision.libc(cfg(), app, ROOT))
    end)
  end)
end)
