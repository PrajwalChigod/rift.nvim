--- The Python adapters beyond `ty`: two JS bundles and one static binary.
local basedpyright = require('rift.adapters.lsp.basedpyright')
local js_bundle = require('rift.provision.js_bundle')
local provision = require('rift.provision')
local pyright = require('rift.adapters.lsp.pyright')
local ruff = require('rift.adapters.lsp.ruff')
local run = require('rift.run')
local static_binary = require('rift.provision.static_binary')
local H = require('tests.helpers')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'myapp-app-1',
  image = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  image_ref = 'myapp:latest',
  running = true,
  user = '',
  env = { 'PATH=/usr/local/bin:/usr/bin:/bin' },
  workdir = '/app',
  mounts = {},
  platform = 'linux/arm64',
}

local ROOT = '/Users/me/proj'
local ARM = { id = 'linux/arm64', os = 'linux', arch = 'arm64', arch_name = 'aarch64' }

local cfg = H.cfg

local index_of = H.index_of

--- The arguments after the image, which is what the container actually runs.
---@param argv string[]
---@param image string
---@return string[]
local function args_after_image(argv, image)
  local out = {}
  local seen = false
  for _, a in ipairs(argv) do
    if seen then
      out[#out + 1] = a
    end
    if a == image then
      seen = true
    end
  end
  return out
end

describe('rift python adapters', function()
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

  ---@param adapter table
  ---@param conf table?
  ---@return table
  local function ctx(adapter, conf, entry)
    return {
      cfg = conf or cfg(),
      app = APP,
      root = ROOT,
      resolved = { language = 'python', env = {}, workdir = ROOT, info = {} },
      -- what `provision.ensure` hands back for this adapter's kind
      server_bin = '/opt/rift/' .. adapter.provision.bin,
      entry = entry or js_bundle.host_entry(provision.RIFT_BIN, adapter.provision),
      name = 'rift-proj-' .. adapter.name .. '-1',
      bin_mount = cache .. '/bin/linux-arm64',
    }
  end

  describe('pyright', function()
    it('is a js bundle delivered with its own node', function()
      assert.equals('js_bundle', pyright.provision.kind)
      assert.equals('pyright', pyright.provision.npm)
      -- what the package's own bin map calls the language server
      assert.equals('langserver.index.js', pyright.provision.entry)
      -- the entrypoint is the runtime, not the bundle
      assert.equals('node', pyright.provision.bin)
      assert.same({}, pyright.requires)
    end)

    it('runs node with the bundle and --stdio', function()
      local conf = pyright.inject(ctx(pyright))

      assert.equals('/opt/rift/node', conf.cmd[index_of(conf.cmd, '--entrypoint') + 1])
      assert.same(
        { '/opt/rift/lib/js/pyright/langserver.index.js', '--stdio' },
        args_after_image(conf.cmd, APP.image)
      )
    end)

    it('nulls processId, or the server exits as soon as it starts', function()
      -- pyright watches the client pid, and the host pid is not in the
      -- container's namespace.
      local conf = pyright.inject(ctx(pyright))
      local params = { processId = vim.fn.getpid() }

      conf.before_init(params, {})

      assert.equals(vim.NIL, params.processId)
    end)

    it('roots the server at the host path, like every other adapter', function()
      local conf = pyright.inject(ctx(pyright))
      assert.equals(ROOT, H.root_for(conf, ROOT .. '/a'))
      assert.is_true(vim.tbl_contains(conf.cmd, ROOT .. ':' .. ROOT))
      assert.same({ 'python' }, conf.filetypes)
    end)

    it('takes settings from the user override block', function()
      local conf = cfg({
        adapters = {
          lsp = { overrides = { pyright = { settings = { python = { venvPath = '/v' } } } } },
        },
      })
      assert.same({ python = { venvPath = '/v' } }, pyright.inject(ctx(pyright, conf)).settings)
    end)
  end)

  describe('basedpyright', function()
    it('is the same bundle shape with its own package', function()
      assert.equals('js_bundle', basedpyright.provision.kind)
      assert.equals('basedpyright', basedpyright.provision.npm)
      assert.equals('langserver.index.js', basedpyright.provision.entry)
    end)

    it("points node at its own bundle, not pyright's", function()
      local conf = basedpyright.inject(ctx(basedpyright))
      assert.same(
        { '/opt/rift/lib/js/basedpyright/langserver.index.js', '--stdio' },
        args_after_image(conf.cmd, APP.image)
      )
    end)

    it('nulls processId too: it is the same watchdog', function()
      local params = { processId = 1234 }
      basedpyright.inject(ctx(basedpyright)).before_init(params, {})
      assert.equals(vim.NIL, params.processId)
    end)
  end)

  describe('ruff', function()
    it('is a musl-static binary, so any image can run it', function()
      assert.equals('static_binary', ruff.provision.kind)
      assert.equals('astral-sh/ruff', ruff.provision.repo)
      assert.equals('ruff', ruff.provision.bin)
      assert.same({}, ruff.requires)
    end)

    it('names the release asset the way astral publishes it', function()
      assert.equals(
        'ruff-aarch64-unknown-linux-musl.tar.gz',
        static_binary.asset_name(ruff.provision, ARM, '0.16.6')
      )
    end)

    it('runs `ruff server` straight from the mount', function()
      local conf = ruff.inject(ctx(ruff))

      assert.equals('/opt/rift/ruff', conf.cmd[index_of(conf.cmd, '--entrypoint') + 1])
      assert.same({ 'server' }, args_after_image(conf.cmd, APP.image))
    end)

    it('needs no before_init: a Rust binary has no client-pid watchdog', function()
      assert.is_nil(ruff.inject(ctx(ruff)).before_init)
    end)

    it('attaches for python, so it can sit alongside a type checker', function()
      assert.same({ 'python' }, ruff.languages)
      assert.same({ 'python' }, ruff.filetypes)
    end)
  end)

  it('every python adapter runs the bundle provisioning handed it', function()
    for _, adapter in ipairs({ pyright, basedpyright }) do
      -- A pinned version runs from its own directory, so the adapter must
      -- pass `ctx.entry` on rather than work the path out for itself.
      local pinned = '/opt/rift/versions/' .. adapter.provision.npm .. '/1.1.400/x.js'
      local conf = adapter.inject(ctx(adapter, nil, pinned))
      assert.is_true(
        vim.tbl_contains(conf.cmd, pinned),
        adapter.name .. ' does not pass the path provisioning handed it'
      )
    end
  end)
end)
