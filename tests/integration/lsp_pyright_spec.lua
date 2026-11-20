--- End-to-end for the `js_bundle` delivery kind: pyright and ruff attached
--- to the same buffer, against the same fixture container the ty suite uses.
---
--- Separate file, so it gets its own Neovim and its own session: this is
--- about two servers on one buffer, and the ty suite is about one.
---
--- Requires `tests/integration/setup.sh` to have run. Skipped unless
--- `RIFT_INTEGRATION` is set; `make test-integration` sets it.
local config = require('rift.config')

local CONTAINER = os.getenv('RIFT_IT_CONTAINER') or 'rift-it-app'

--- Pinned so CI neither depends on the npm and GitHub APIs on a warm cache
--- nor breaks when a new release ships. Bump deliberately.
local PYRIGHT_VERSION = '1.1.414'
local RUFF_VERSION = '0.16.6'

--- Node and a JS bundle are a much larger download than a single static
--- binary, and a cold CI cache pays for both.
local TIMEOUT = 120000

local enabled = os.getenv('RIFT_INTEGRATION')
if not enabled or enabled == '' then
  describe('rift integration (js_bundle)', function()
    pending('set RIFT_INTEGRATION=1 and run tests/integration/setup.sh first', function() end)
  end)
  return
end

---@param ms integer
local function breathe(ms)
  vim.wait(ms, function()
    return false
  end)
end

---@param ... string
---@return string stdout
---@return integer code
local function sh(...)
  local result = vim.system({ ... }, { text = true }):wait()
  return vim.trim(result.stdout or ''), result.code
end

--- Poll `fn` until true, or fail naming what never happened. Docker is
--- always called outside the predicate: a blocking predicate would make both
--- the interval and this timeout unenforceable.
---@param what string
---@param fn fun(): boolean
local function wait_for(what, fn)
  local deadline = vim.uv.now() + TIMEOUT
  repeat
    if fn() then
      return
    end
    breathe(250)
  until vim.uv.now() > deadline
  error(string.format('timed out after %ds waiting for %s', TIMEOUT / 1000, what), 2)
end

---@return string
local function fixture_dir()
  local this = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p')
  return vim.fs.dirname(this) .. '/fixture'
end

local FIXTURE = fixture_dir()
local MAIN = FIXTURE .. '/app/main.py'

--- Scoped by session as well as project: a container left behind by another
--- run would otherwise make "they all exited" unprovable here.
---@return string[] names
local function tooling_containers()
  local stdout = sh(
    'docker',
    'ps',
    '--filter',
    'label=rift.project=' .. FIXTURE,
    '--filter',
    'label=rift.session=' .. require('rift.run').session_label(),
    '--format',
    '{{.Names}}'
  )
  return vim.split(stdout, '\n', { plain = true, trimempty = true })
end

---@param name string
---@return table? client
local function client(name)
  return vim.lsp.get_clients({ name = name })[1]
end

local app_running =
  sh('docker', 'ps', '--filter', 'name=^' .. CONTAINER .. '$', '--format', '{{.Names}}')
if app_running ~= CONTAINER then
  describe('rift integration (js_bundle)', function()
    it('needs the fixture container', function()
      error(
        string.format('`%s` is not running -- run tests/integration/setup.sh first', CONTAINER),
        0
      )
    end)
  end)
  return
end

describe('rift integration (python, pyright + ruff)', function()
  local main_buf
  local prepared = false

  --- Ask for both servers explicitly rather than relying on detection: this
  --- suite is about the delivery kind, and an explicit entry is the one
  --- input that does not depend on what the test runner has enabled.
  local function prepare()
    if prepared then
      return
    end
    prepared = true

    assert.is_true(
      config.save(FIXTURE, {
        version = 1,
        adapters = {
          lsp = {
            servers = { python = { 'pyright', 'ruff' } },
            overrides = {
              pyright = { version = PYRIGHT_VERSION },
              ruff = { version = RUFF_VERSION },
            },
          },
        },
      }),
      'could not write the fixture .rift.json'
    )

    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')

    vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
    main_buf = vim.api.nvim_get_current_buf()

    assert.equals(FIXTURE, config.root(), 'the fixture must be its own project root')
  end

  local function ensure_attached()
    prepare()
    if client('pyright') and client('ruff') then
      return
    end

    if (config.load(FIXTURE).container or {}).name then
      vim.cmd('RiftConnect')
    else
      vim.cmd('RiftInit ' .. CONTAINER)
    end

    wait_for('both clients to attach', function()
      return client('pyright') ~= nil and client('ruff') ~= nil
    end)
  end

  before_each(prepare)

  it('attaches a checker and a linter to the same buffer', function()
    ensure_attached()

    for _, name in ipairs({ 'pyright', 'ruff' }) do
      local c = client(name)
      assert.is_truthy(c, name .. ' did not attach')
      assert.is_true(vim.lsp.buf_is_attached(main_buf, c.id), name .. ' is not on the buffer')
      assert.equals('docker', c.config.cmd[1], name .. ' is not running through docker')
    end
  end)

  it('runs pyright as node plus a bundle from the mount', function()
    ensure_attached()

    local cmd = client('pyright').config.cmd
    -- The fixture is `python:3.11-slim`, Debian: the glibc Node, never the musl one.
    assert.is_true(
      vim.tbl_contains(cmd, '/opt/rift/node-gnu'),
      'pyright is not entered through the glibc node'
    )
    -- The fixture pins pyright, so the bundle is the pinned version's own,
    -- not the `lib/js/pyright` link every project on this machine reads.
    assert.is_true(
      vim.tbl_contains(
        cmd,
        '/opt/rift/versions/pyright/' .. PYRIGHT_VERSION .. '/langserver.index.js'
      ),
      'pyright is not run from its version directory: ' .. vim.inspect(cmd)
    )
    assert.is_true(vim.tbl_contains(cmd, '--stdio'))
  end)

  it('does not exit on its own: processId is nulled', function()
    ensure_attached()
    local id = client('pyright').id

    -- The `vscode-languageserver` pid watchdog kills the server within a
    -- second or two of `initialize` when it cannot see the client pid.
    breathe(5000)

    local c = client('pyright')
    assert.is_truthy(c, 'pyright exited after attaching -- processId is not nulled')
    assert.equals(id, c.id, 'pyright restarted, so it exited once')
  end)

  it('reports the planted error and resolves the image-only dependency', function()
    ensure_attached()

    wait_for('diagnostics to arrive', function()
      return #vim.diagnostic.get(main_buf) > 0
    end)

    local messages = vim.tbl_map(function(d)
      return d.message
    end, vim.diagnostic.get(main_buf))

    local planted = vim.tbl_filter(function(m)
      return m:match('undefined_name') ~= nil
    end, messages)
    assert.is_true(#planted > 0, 'expected the planted error, got: ' .. vim.inspect(messages))

    -- `requests` lives only in the image: an unresolved import here would
    -- mean the server is not running next to it.
    local unresolved = vim.tbl_filter(function(m)
      return m:lower():match('could not be resolved') or m:lower():match('reportmissingimports')
    end, messages)
    assert.equals(0, #unresolved, 'dependency did not resolve: ' .. vim.inspect(unresolved))
  end)

  it('gives each server its own tooling container', function()
    ensure_attached()

    local names = tooling_containers()
    assert.is_true(#names >= 2, 'expected one container per server, got: ' .. vim.inspect(names))

    local by_server = {}
    for _, n in ipairs(names) do
      for _, server in ipairs({ 'pyright', 'ruff' }) do
        if n:find(server, 1, true) then
          by_server[server] = n
        end
      end
    end
    assert.is_truthy(by_server.pyright, 'no pyright container in ' .. vim.inspect(names))
    assert.is_truthy(by_server.ruff, 'no ruff container in ' .. vim.inspect(names))
  end)

  it('takes both tooling containers down when the clients stop', function()
    ensure_attached()

    for _, name in ipairs({ 'pyright', 'ruff' }) do
      for _, c in ipairs(vim.lsp.get_clients({ name = name })) do
        c:stop()
      end
    end

    wait_for('both tooling containers to exit', function()
      return #tooling_containers() == 0
    end)
  end)
end)
