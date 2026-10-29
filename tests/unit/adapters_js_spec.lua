--- The JavaScript adapters' `inject()` output, and the extra mount that
--- makes a `node_modules` volume reachable under the host path.
local adapters = require('rift.adapters.lsp')
local lsp = require('rift.lsp')
local run = require('rift.run')
local H = require('tests.helpers')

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

local cfg = H.cfg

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
local function inject(name, server_bin, info, entry)
  local adapter = assert(adapters.get(name))
  local res = resolved(info)
  -- Through the real seam, not a hand-built list: `lsp.mounts` is what
  -- merges the language's mounts with the adapter's own scratch space, and
  -- an adapter that read the wrong one would still pass a test that handed
  -- it the right one.
  local mounts, state = lsp.mounts(res, adapter)
  return adapter.inject({
    cfg = cfg(),
    app = APP,
    root = ROOT,
    resolved = res,
    server_bin = server_bin,
    name = run.name(ROOT, name),
    bin_mount = '/cache/bin/linux-arm64',
    extra_mounts = mounts,
    state_dir = state,
    entry = entry,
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
    it('offers both checkers for javascript', function()
      local candidates = adapters.candidates('javascript')
      for _, name in ipairs({ 'tsc', 'ts_ls' }) do
        assert.is_true(vim.tbl_contains(candidates, name), name .. ' is not registered')
      end
    end)

    it('has no vtsls any more', function()
      -- Replaced by `ts_ls`: `vtsls` 0.3.0 cannot start from one tarball, and
      -- the 18 packages it needs were too much to trust.
      assert.is_nil(adapters.get('vtsls'))
      assert.is_false(vim.tbl_contains(adapters.candidates('javascript'), 'vtsls'))
      assert.equals('ts_ls', adapters.REPLACED.vtsls.by)
    end)

    it('covers the four JS and TS filetypes on both checkers', function()
      for _, name in ipairs({ 'tsc', 'ts_ls' }) do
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
      assert.equals(ROOT, H.root_for(conf, ROOT .. '/a'))
    end)

    it('nulls processId: it has a pid watchdog of its own', function()
      -- Being a Go binary rather than a `vscode-languageserver` one does not
      -- exempt it. Measured against 7.0.2: a `processId` outside its
      -- namespace makes it exit 1 after 5.3s with `Parent process <pid> has
      -- exited, shutting down.` -- and the host pid is never inside it.
      local conf = inject('tsc', '/opt/rift/ts/tsc')
      assert.is_function(conf.before_init)

      local params = { processId = 4242 }
      conf.before_init(params)
      assert.equals(vim.NIL, params.processId)
    end)

    it('declares the watchdog, so :checkhealth knows to check for it', function()
      -- Health cannot infer this from the delivery kind: `tsc` is the
      -- counterexample that inference got wrong.
      assert.is_true(assert(adapters.get('tsc')).watches_client_pid)
      assert.is_true(assert(adapters.get('ts_ls')).watches_client_pid)
      assert.is_nil(assert(adapters.get('biome')).watches_client_pid)
    end)

    it('needs nothing from the image', function()
      assert.same({}, assert(adapters.get('tsc')).requires)
    end)

    it('takes its version from the project', function()
      local adapter = assert(adapters.get('tsc'))
      assert.equals('7.0.2', adapter.version(resolved({ typescript = '7.0.2' })))
      assert.is_nil(adapter.version(resolved({})))
    end)

    it('runs whatever entrypoint provisioning handed it, pin included', function()
      -- The project's own version is not `latest`, so it runs from its own
      -- directory rather than from the link every project shares.
      local conf = inject('tsc', '/opt/rift/versions/tsc/7.0.2/lib/tsc')

      assert.equals(
        '/opt/rift/versions/tsc/7.0.2/lib/tsc',
        conf.cmd[vim.fn.index(conf.cmd, '--entrypoint') + 2]
      )
    end)
  end)

  describe('ts_ls', function()
    local ENTRY = '/opt/rift/versions/typescript-language-server/6.0.2/lib/cli.mjs'

    it('enters through node with the bundle as its first argument', function()
      local conf = inject('ts_ls', '/opt/rift/node', nil, ENTRY)

      assert.equals('/opt/rift/node', conf.cmd[vim.fn.index(conf.cmd, '--entrypoint') + 2])
      assert.equals(ENTRY, conf.cmd[#conf.cmd - 1])
      assert.equals('--stdio', conf.cmd[#conf.cmd])
      assert.equals(ROOT, H.root_for(conf, ROOT .. '/a'))
    end)

    it('nulls processId: it exits when it cannot see the client', function()
      -- Measured against 6.0.2: given a pid outside its namespace it exits 1
      -- after 3.5s; given null it was still running after 20s.
      local conf = inject('ts_ls', '/opt/rift/node', nil, ENTRY)
      assert.is_function(conf.before_init)

      local params = { processId = 4242 }
      conf.before_init(params)
      assert.equals(vim.NIL, params.processId)
    end)

    it('needs nothing from the image: rift brings the Node, the project the TypeScript', function()
      assert.same({}, assert(adapters.get('ts_ls')).requires)
    end)

    it('is pinned, to one tarball on the npm registry and its sha512', function()
      local pin = assert(adapters.get('ts_ls')).provision.pin
      assert.is_truthy(pin.version:match('^%d+%.%d+%.%d+$'), pin.version)
      assert.equals(
        'https://registry.npmjs.org/typescript-language-server/-/typescript-language-server-'
          .. pin.version
          .. '.tgz',
        pin.tarball
      )
      assert.is_truthy(pin.sha512:match('^' .. string.rep('%x', 128) .. '$'), pin.sha512)
    end)

    it('runs the pinned version, whatever .rift.json asks for', function()
      local adapter = assert(adapters.get('ts_ls'))
      local c = cfg()
      c.adapters = { lsp = { overrides = { ts_ls = { version = '5.0.0' } } } }

      assert.equals(adapter.provision.pin.version, adapters.version(c, adapter, resolved()))
    end)
  end)

  describe('the node_modules volume', function()
    -- The list itself is the language module's work (and is tested there);
    -- what matters here is that both servers pass it through to `run.argv`.
    local MOUNTS = { { volume = 'web_node_modules', dst = ROOT .. '/node_modules' } }

    it('passes the extra mount through to the argv', function()
      for _, case in ipairs({
        { name = 'tsc', bin = '/opt/rift/ts/tsc' },
        { name = 'ts_ls', bin = '/opt/rift/node' },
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
        { name = 'ts_ls', bin = '/opt/rift/node' },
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
      server = 'tsc',
      kind = 'lsp',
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
