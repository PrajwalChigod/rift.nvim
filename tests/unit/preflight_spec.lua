--- The `requires` preflight: what happens between "this adapter needs `go`
--- in the image" and either an attach or a refusal that names the cause.
local lsp = require('rift.lsp')
local run = require('rift.run')
local H = require('tests.helpers')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'myapp-runtime-1',
  image = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  image_ref = 'myapp:runtime',
  running = true,
  user = '',
  env = { 'PATH=/usr/bin:/bin' },
  workdir = '/app',
  mounts = {},
  platform = 'linux/arm64',
  compose = { project = 'myapp', service = 'runtime' },
}

local ROOT = '/Users/me/proj'

local GO_JSON = vim.json.encode({ GOROOT = '/usr/local/go', GOMODCACHE = '/go/pkg/mod' })

local COMPOSE_PS = vim.json.encode({
  { Service = 'runtime', State = 'running', ID = 'aaa' },
  { Service = 'builder', State = 'running', ID = 'bbb' },
  { Service = 'db', State = 'running', ID = 'ccc' },
})

local cfg = H.cfg

local index_of = H.index_of

local function entrypoint(argv)
  local i = index_of(argv, '--entrypoint')
  return i and argv[i + 1] or nil
end

--- Fake `vim.system` for both shapes of call the preflight path makes: a
--- `docker run` probe (matched on its entrypoint) and `docker compose ps`.
---@param opts { go: table?, compose: string? }
local function stub_system(opts)
  local original = vim.system
  local calls = {}

  vim.system = function(argv, sopts)
    calls[#calls + 1] = { argv = argv, opts = sopts }

    local function answer(code, stdout, stderr)
      return {
        wait = function()
          return { code = code, stdout = stdout or '', stderr = stderr or '' }
        end,
      }
    end

    if vim.tbl_contains(argv, 'compose') then
      return answer(opts.compose and 0 or 1, opts.compose)
    end

    if entrypoint(argv) == 'go' and opts.go then
      return answer(opts.go.code or 0, opts.go.stdout)
    end

    -- Docker's own answer for an entrypoint that is not in the image.
    return answer(127, '', 'docker: executable file not found in $PATH')
  end

  return calls, function()
    vim.system = original
  end
end

--- A `requires`-carrying adapter, without the rest of gopls.
local function adapter(requires)
  return {
    name = 'gopls',
    languages = { 'go' },
    requires = requires,
  }
end

--- Drive the preflight through `lsp.attach` and collect what it reported.
--- `attach` is the only caller, and running it is the only way to prove the
--- preflight actually gates provisioning.
---@return boolean ok
---@return string[] errors
local function attach(cfg_tbl, app, requires)
  local adapters = require('rift.adapters.lsp')
  local log = require('rift.log')
  local provision = require('rift.provision')

  local original_get, original_error, original_ensure = adapters.get, log.error, provision.ensure
  local errors = {}

  adapters.get = function()
    return adapter(requires), nil
  end
  log.error = function(msg)
    errors[#errors + 1] = msg
  end
  -- Anything reaching here means the preflight let it through; fail the
  -- attach after the fact so no server is ever registered by this spec.
  provision.ensure = function()
    return nil, 'provisioning reached'
  end

  local ok = lsp.attach(cfg_tbl, app, ROOT, 'gopls')

  adapters.get, log.error, provision.ensure = original_get, original_error, original_ensure
  return ok, errors
end

describe('rift.lsp requires preflight', function()
  local cache, original_cache_dir, restore, _

  before_each(function()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
    lsp.forget()
  end)

  after_each(function()
    if restore then
      restore()
      restore = nil
    end
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
    lsp.forget()
  end)

  it('probes each required bin with `version`', function()
    local calls
    calls, restore = stub_system({ go = { stdout = GO_JSON }, compose = COMPOSE_PS })

    attach(cfg(), APP, { { bin = 'go', why = 'gopls resolves dependencies via `go list`' } })

    local probe
    for _, call in ipairs(calls) do
      if entrypoint(call.argv) == 'go' and vim.tbl_contains(call.argv, 'version') then
        probe = call.argv
      end
    end

    assert.is_truthy(probe, 'no `go version` probe was run')
    assert.equals('run', probe[index_of(probe, 'run')])
    assert.equals(APP.image, probe[#probe - 1], 'the probe did not run the app image')
  end)

  it("hands the probe a requirement's own env", function()
    -- `cargo` is rustup's proxy: without auto-install off, a toolchain file
    -- naming a toolchain the image lacks makes this probe install it.
    local calls
    calls, restore = stub_system({ go = { stdout = GO_JSON }, compose = COMPOSE_PS })

    attach(
      cfg(),
      APP,
      { { bin = 'go', why = 'it runs `go list`', env = { GOTOOLCHAIN = 'local' } } }
    )

    local probe
    for _, call in ipairs(calls) do
      if entrypoint(call.argv) == 'go' and vim.tbl_contains(call.argv, 'version') then
        probe = call.argv
      end
    end
    local envfile = probe[index_of(probe, '--env-file') + 1]
    assert.is_true(vim.tbl_contains(vim.fn.readfile(envfile), 'GOTOOLCHAIN=local'), envfile)
  end)

  it('lets a satisfied requirement through to provisioning', function()
    _, restore = stub_system({ go = { stdout = GO_JSON }, compose = COMPOSE_PS })

    local ok, errors = attach(cfg(), APP, { { bin = 'go', why = 'it runs `go list`' } })

    assert.is_false(ok)
    assert.equals(1, #errors)
    assert.equals('provisioning reached', errors[1])
  end)

  it('refuses to attach when the bin is missing, naming the cause', function()
    _, restore = stub_system({ compose = COMPOSE_PS })

    local ok, errors =
      attach(cfg(), APP, { { bin = 'go', why = 'gopls resolves dependencies via `go list`' } })

    assert.is_false(ok)
    assert.equals(1, #errors)

    local msg = errors[1]
    assert.is_truthy(msg:match('cannot attach gopls'), msg)
    assert.is_truthy(msg:match('myapp%-runtime%-1'), msg)
    assert.is_truthy(msg:match('`go` was not found'), msg)
    -- The adapter's own `why`, verbatim: the message is only useful if it
    -- says what the server needed the toolchain for.
    assert.is_truthy(msg:match('gopls resolves dependencies via `go list`'), msg)
    assert.is_truthy(msg:match('runtime%-only build stage'), msg)
  end)

  it('costs one container when it refuses, and starts nothing after it', function()
    local calls
    calls, restore = stub_system({ compose = COMPOSE_PS })

    local _, errors = attach(cfg(), APP, { { bin = 'go', why = 'it runs `go list`' } })

    assert.is_not.equals('provisioning reached', errors[1])

    -- The preflight's own `go version`, and no other container: an image
    -- with no `go` can answer nothing else either.
    local runs = vim.tbl_filter(function(call)
      return vim.tbl_contains(call.argv, 'run')
    end, calls)
    assert.equals(1, #runs)
    assert.equals('go', entrypoint(runs[1].argv))
  end)

  it('suggests the sibling compose services', function()
    _, restore = stub_system({ compose = COMPOSE_PS })

    local _, errors = attach(cfg(), APP, { { bin = 'go', why = 'it runs `go list`' } })

    local msg = errors[1]
    assert.is_truthy(msg:match('builder'), msg)
    assert.is_truthy(msg:match('db'), msg)
    -- The bound service itself is not a suggestion.
    assert.is_nil(msg:match('RiftInit runtime'), msg)
    assert.is_truthy(msg:match(':RiftInit builder'), msg)
  end)

  it('says nothing about services when the container is not from compose', function()
    _, restore = stub_system({ compose = COMPOSE_PS })

    local app = vim.deepcopy(APP)
    app.compose = nil

    local _, errors = attach(cfg(), app, { { bin = 'go', why = 'it runs `go list`' } })

    assert.is_nil(errors[1]:match('RiftInit'), errors[1])
  end)

  it('distinguishes a bin that is present but not executable', function()
    _, restore = stub_system({ go = { code = 126 }, compose = COMPOSE_PS })

    local _, errors = attach(cfg(), APP, { { bin = 'go', why = 'it runs `go list`' } })

    assert.is_truthy(errors[1]:match('not executable'), errors[1])
    assert.is_nil(errors[1]:match('runtime%-only'), errors[1])
  end)

  it('treats a probe rift could not run at all as satisfied', function()
    -- A daemon that is down exits 125, not 127. Refusing the attach for it
    -- would report a missing toolchain that is very much present.
    _, restore = stub_system({ go = { code = 125 }, compose = COMPOSE_PS })

    local _, errors = attach(cfg(), APP, { { bin = 'go', why = 'it runs `go list`' } })

    assert.equals('provisioning reached', errors[1])
  end)

  it('probes once per image and bin, then reuses the answer', function()
    local calls
    calls, restore = stub_system({ compose = COMPOSE_PS })

    local requires = { { bin = 'go', why = 'it runs `go list`' } }
    attach(cfg(), APP, requires)
    attach(cfg(), APP, requires)

    local probes = 0
    for _, call in ipairs(calls) do
      if entrypoint(call.argv) == 'go' then
        probes = probes + 1
      end
    end
    assert.equals(1, probes)
  end)

  it('asks once when two attaches need the same bin at the same moment', function()
    local async = require('rift.async')
    local original = vim.system
    local probes = 0
    -- A docker that answers later, as the real one does, so the second
    -- question arrives while the first is still out.
    vim.system = function(argv, _, on_exit)
      if entrypoint(argv) == 'go' then
        probes = probes + 1
      end
      local result = { code = 0, stdout = 'go version go1.25', stderr = '' }
      vim.defer_fn(function()
        on_exit(result)
      end, 30)
      return {
        wait = function()
          return result
        end,
      }
    end
    restore = function()
      vim.system = original
    end

    local answers
    async.run(function()
      answers = async.join({
        function()
          return lsp.requirement(cfg(), APP, ROOT, 'go') or 'present'
        end,
        function()
          return lsp.requirement(cfg(), APP, ROOT, 'go') or 'present'
        end,
      })
    end)
    assert(
      vim.wait(3000, function()
        return answers ~= nil
      end, 10),
      'the preflight never answered'
    )

    assert.equals(1, probes)
    assert.equals('present', answers[1][1])
    assert.equals('present', answers[2][1])
  end)

  it('asks the preflight and the C library question at the same time', function()
    local async = require('rift.async')
    local adapters = require('rift.adapters.lsp')
    local provision = require('rift.provision')
    local original = vim.system
    local events = {}
    vim.system = function(argv, _, on_exit)
      local what = entrypoint(argv)
      events[#events + 1] = 'start ' .. tostring(what)
      -- `go version` answers; the musl loader is not there (glibc).
      local result = what == 'go' and { code = 0, stdout = 'go1.25', stderr = '' }
        or { code = 127, stdout = '', stderr = 'not found' }
      vim.defer_fn(function()
        events[#events + 1] = 'end ' .. tostring(what)
        on_exit(result)
      end, 30)
      return {
        wait = function()
          return result
        end,
      }
    end
    local original_get, original_ensure = adapters.get, provision.ensure
    adapters.get = function()
      local a = adapter({ { bin = 'go', why = 'it runs `go list`' } })
      a.provision = { kind = 'static_binary', bin = 'gopls', libc_sensitive = true }
      return a, nil
    end
    provision.ensure = function()
      return nil, 'provisioning reached'
    end
    restore = function()
      vim.system = original
      adapters.get, provision.ensure = original_get, original_ensure
    end

    local done
    async.run(function()
      lsp.attach(cfg(), APP, ROOT, 'gopls')
      done = true
    end)
    assert(
      vim.wait(3000, function()
        return done
      end, 10),
      'the attach never finished'
    )

    assert.same({
      'start go',
      'start /lib/ld-musl-aarch64.so.1',
      'end go',
      'end /lib/ld-musl-aarch64.so.1',
    }, events)
  end)

  it('probes again for a rebuilt image', function()
    local calls
    calls, restore = stub_system({ compose = COMPOSE_PS })

    local requires = { { bin = 'go', why = 'it runs `go list`' } }
    attach(cfg(), APP, requires)

    local rebuilt = vim.deepcopy(APP)
    rebuilt.image = 'sha256:' .. string.rep('b', 64)
    attach(cfg(), rebuilt, requires)

    local probes = 0
    for _, call in ipairs(calls) do
      if entrypoint(call.argv) == 'go' then
        probes = probes + 1
      end
    end
    assert.equals(2, probes)
  end)

  it('forget() drops the memo', function()
    local calls
    calls, restore = stub_system({ compose = COMPOSE_PS })

    local requires = { { bin = 'go', why = 'it runs `go list`' } }
    attach(cfg(), APP, requires)
    lsp.forget()
    attach(cfg(), APP, requires)

    local probes = 0
    for _, call in ipairs(calls) do
      if entrypoint(call.argv) == 'go' then
        probes = probes + 1
      end
    end
    assert.equals(2, probes)
  end)

  --- How many times `go version` ran.
  ---@param calls table[]
  ---@return integer
  local function go_probes(calls)
    local n = 0
    for _, call in ipairs(calls) do
      if entrypoint(call.argv) == 'go' then
        n = n + 1
      end
    end
    return n
  end

  it('saves a present bin, and a later session asks the image nothing', function()
    -- A new Neovim starts with no memo. `go` is in the image as long as the
    -- container and its image are the same ones: ~150 ms saved per start.
    local calls
    calls, restore = stub_system({ go = { code = 0 }, compose = COMPOSE_PS })

    local requires = { { bin = 'go', why = 'it runs `go list`' } }
    attach(cfg(), APP, requires)
    lsp.forget() -- the session's memo, not what is on disk
    local _, errors = attach(cfg(), APP, requires)

    assert.equals(1, go_probes(calls))
    assert.equals('provisioning reached', errors[1])
  end)

  it('asks again for a missing bin: a refusal is never saved', function()
    local calls
    calls, restore = stub_system({ compose = COMPOSE_PS })

    local requires = { { bin = 'go', why = 'it runs `go list`' } }
    attach(cfg(), APP, requires)
    lsp.forget()
    attach(cfg(), APP, requires)

    assert.equals(2, go_probes(calls))
  end)

  it('saves nothing docker could not answer', function()
    -- 125 lets the attach through (see above), but it is not evidence that
    -- `go` is there, so a later session asks again.
    local calls
    calls, restore = stub_system({ go = { code = 125 }, compose = COMPOSE_PS })

    local requires = { { bin = 'go', why = 'it runs `go list`' } }
    attach(cfg(), APP, requires)
    lsp.forget()
    attach(cfg(), APP, requires)

    assert.equals(2, go_probes(calls))
  end)

  it('forget(root) drops the saved answers too', function()
    -- `:RiftInit` and `:RiftDisconnect`: the developer asking rift to work it
    -- out again.
    local calls
    calls, restore = stub_system({ go = { code = 0 }, compose = COMPOSE_PS })

    local requires = { { bin = 'go', why = 'it runs `go list`' } }
    attach(cfg(), APP, requires)
    lsp.forget(ROOT)
    attach(cfg(), APP, requires)

    assert.equals(2, go_probes(calls))
  end)

  it('costs nothing for an adapter that requires nothing', function()
    local calls
    calls, restore = stub_system({ compose = COMPOSE_PS })

    local _, errors = attach(cfg(), APP, {})

    assert.equals('provisioning reached', errors[1])
    for _, call in ipairs(calls) do
      assert.is_false(
        vim.tbl_contains(call.argv, 'version'),
        'an adapter with no `requires` still probed'
      )
    end
  end)
end)
