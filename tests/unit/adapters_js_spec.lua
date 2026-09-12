--- The JavaScript adapters' `inject()` output, and the extra mount that
--- makes a `node_modules` volume reachable under the host path.
local adapters = require('rift.adapters.lsp')
local run = require('rift.run')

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
---@return rift.Resolved
local function resolved(info)
  return {
    language = 'javascript',
    env = {},
    workdir = ROOT,
    info = info or { node_modules = { host = true } },
  }
end

---@param name string
---@param server_bin string
---@param info table?
---@return table conf
local function inject(name, server_bin, info)
  local adapter = assert(adapters.get(name))
  return adapter.inject({
    cfg = cfg(),
    app = APP,
    root = ROOT,
    resolved = resolved(info),
    server_bin = server_bin,
    name = run.name(ROOT, name),
    bin_mount = '/cache/bin/linux-arm64',
  })
end

--- Every `-v` value on an argv.
---@param argv string[]
---@return string[]
local function binds(argv)
  local out = {}
  for i, a in ipairs(argv) do
    if a == '-v' then
      out[#out + 1] = argv[i + 1]
    end
  end
  return out
end

describe('rift.adapters.lsp javascript', function()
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
    it('offers all three servers for javascript', function()
      local candidates = adapters.candidates('javascript')
      for _, name in ipairs({ 'tsc', 'vtsls', 'biome' }) do
        assert.is_true(vim.tbl_contains(candidates, name), name .. ' is not registered')
      end
    end)

    it('covers the four JS and TS filetypes on both checkers', function()
      for _, name in ipairs({ 'tsc', 'vtsls' }) do
        local adapter = assert(adapters.get(name))
        for _, ft in ipairs({ 'javascript', 'javascriptreact', 'typescript', 'typescriptreact' }) do
          assert.is_true(vim.tbl_contains(adapter.filetypes, ft), name .. ' is missing ' .. ft)
        end
      end
    end)
  end)

  describe('tsc', function()
    it('runs the binary from its package directory with --lsp --stdio', function()
      local conf = inject('tsc', '/opt/rift/ts/tsc')

      assert.equals('docker', conf.cmd[1])
      assert.equals('/opt/rift/ts/tsc', conf.cmd[vim.fn.index(conf.cmd, '--entrypoint') + 2])
      assert.equals('--lsp', conf.cmd[#conf.cmd - 1])
      assert.equals('--stdio', conf.cmd[#conf.cmd])
      assert.equals(ROOT, conf.root_dir)
    end)

    it('does not null processId: it is a Go binary with no pid watchdog', function()
      assert.is_nil(inject('tsc', '/opt/rift/ts/tsc').before_init)
    end)

    it('needs nothing from the image', function()
      assert.same({}, assert(adapters.get('tsc')).requires)
    end)

    it('takes its version from the project', function()
      local adapter = assert(adapters.get('tsc'))
      assert.equals('7.0.2', adapter.version(resolved({ typescript = '7.0.2' })))
      assert.is_nil(adapter.version(resolved({})))
    end)
  end)

  describe('vtsls', function()
    it('enters through node with the bundle as its first argument', function()
      local conf = inject('vtsls', '/opt/rift/node')

      assert.is_true(vim.tbl_contains(conf.cmd, '/opt/rift/node'))
      assert.is_true(
        vim.tbl_contains(conf.cmd, '/opt/rift/lib/js/@vtsls/language-server/bin/vtsls.js')
      )
      assert.is_true(vim.tbl_contains(conf.cmd, '--stdio'))
    end)

    it('nulls processId: it is built on vscode-languageserver', function()
      local conf = inject('vtsls', '/opt/rift/node')
      assert.is_function(conf.before_init)

      local params = { processId = 4242 }
      conf.before_init(params)
      assert.equals(vim.NIL, params.processId)
    end)
  end)

  describe('biome', function()
    it('runs lsp-proxy from the mount root', function()
      local conf = inject('biome', '/opt/rift/biome')
      assert.equals('lsp-proxy', conf.cmd[#conf.cmd])
    end)

    it('asks for the musl asset in the npm spelling of the arch', function()
      local desc = assert(adapters.get('biome')).provision
      assert.equals(
        'biome-linux-arm64-musl',
        desc.asset({ arch_npm = 'arm64', arch_name = 'aarch64' })
      )
      assert.equals('biome-linux-x64-musl', desc.asset({ arch_npm = 'x64', arch_name = 'x86_64' }))
    end)
  end)

  describe('the node_modules volume', function()
    -- The list itself is the language module's work (and is tested there);
    -- what matters here is that both servers pass it through to `run.argv`.
    local MOUNTS = { { volume = 'web_node_modules', dst = ROOT .. '/node_modules' } }

    it('passes the extra mount through to the argv', function()
      for _, case in ipairs({
        { name = 'tsc', bin = '/opt/rift/ts/tsc' },
        { name = 'vtsls', bin = '/opt/rift/node' },
      }) do
        local conf = inject(case.name, case.bin, { extra_mounts = MOUNTS })
        assert.is_true(
          vim.tbl_contains(binds(conf.cmd), 'web_node_modules:' .. ROOT .. '/node_modules'),
          case.name .. ' did not mount the volume at the host path'
        )
      end
    end)

    it('emits nothing when there is no volume to fix', function()
      for _, case in ipairs({
        { name = 'tsc', bin = '/opt/rift/ts/tsc' },
        { name = 'vtsls', bin = '/opt/rift/node' },
      }) do
        local conf = inject(case.name, case.bin, { extra_mounts = {} })
        for _, bind in ipairs(binds(conf.cmd)) do
          assert.is_nil(
            bind:match('node_modules'),
            case.name .. ' mounted ' .. bind .. ' with nothing to fix'
          )
        end
      end
    end)

    it('survives an info table with nothing in it', function()
      local conf = inject('tsc', '/opt/rift/ts/tsc', {})
      for _, bind in ipairs(binds(conf.cmd)) do
        assert.is_nil(bind:match('node_modules'), bind)
      end
    end)
  end)
end)

describe('rift.run extra_mounts', function()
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

  ---@param extra table[]?
  ---@return string[]
  local function argv(extra)
    return run.argv(cfg(), {
      app = APP,
      project = ROOT,
      entrypoint = '/opt/rift/ts/tsc',
      args = { '--lsp' },
      name = 'rift-web-tsc-1',
      bin_mount = '/cache/bin/linux-arm64',
      extra_mounts = extra,
    })
  end

  it('appends each mount after the project and cache mounts', function()
    local out = binds(argv({ { volume = 'nm', dst = ROOT .. '/node_modules' } }))

    assert.same({
      ROOT .. ':' .. ROOT,
      '/cache/bin/linux-arm64:/opt/rift:ro',
      'nm:' .. ROOT .. '/node_modules',
    }, out)
  end)

  it('is a no-op when absent or empty', function()
    assert.equals(2, #binds(argv(nil)))
    assert.equals(2, #binds(argv({})))
  end)

  it('skips a malformed entry rather than emitting a broken -v', function()
    local out = binds(argv({ { volume = 'nm' }, { dst = '/x' }, {} }))
    assert.equals(2, #out)
  end)

  it('stays before the image, so docker still parses the flags', function()
    local out = argv({ { volume = 'nm', dst = ROOT .. '/node_modules' } })
    local image_at = vim.fn.index(out, APP.image) + 1
    local mount_at = vim.fn.index(out, 'nm:' .. ROOT .. '/node_modules') + 1

    assert.is_true(mount_at > 0 and image_at > 0)
    assert.is_true(mount_at < image_at, 'the extra mount landed after the image')
  end)
end)
