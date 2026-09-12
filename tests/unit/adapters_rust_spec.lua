--- The rust-analyzer adapter's `inject()` output, its release-asset choice,
--- and the build-directory mount it passes through.
local adapters = require('rift.adapters.lsp')
local lsp = require('rift.lsp')
local provision = require('rift.provision')
local run = require('rift.run')
local static_binary = require('rift.provision.static_binary')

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

local function cfg()
  return { docker = { bin = 'docker', args = {} }, run = { extra_args = {} } }
end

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
    assert.equals(ROOT, conf.root_dir)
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

  it('mounts nothing extra when the app already set CARGO_TARGET_DIR', function()
    local conf = inject({ env = {}, extra_mounts = {} })
    for _, bind in ipairs(binds(conf.cmd)) do
      assert.is_nil(bind:match('rift%-target'), bind)
    end
  end)

  describe('the release asset', function()
    local desc = require('rift.adapters.lsp.rust_analyzer').provision

    it('takes the musl build where the project publishes one', function()
      local platform = assert(provision.platform({ platform = 'linux/amd64' }))
      assert.equals(
        'rust-analyzer-x86_64-unknown-linux-musl.gz',
        static_binary.asset_name(desc, platform, '2026-09-07')
      )
    end)

    it('falls back to glibc on aarch64, where there is no musl build', function()
      local platform = assert(provision.platform({ platform = 'linux/arm64' }))
      assert.equals(
        'rust-analyzer-aarch64-unknown-linux-gnu.gz',
        static_binary.asset_name(desc, platform, '2026-09-07')
      )
    end)
  end)
end)
