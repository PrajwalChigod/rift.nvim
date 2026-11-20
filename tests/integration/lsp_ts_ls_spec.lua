--- End-to-end for `ts_ls`, the server a project on TypeScript 6 or older
--- gets, and for the pinned `js_bundle` install it arrives through.
---
--- Until 0.1.6 this slot was `vtsls`, and there was no spec for it: its
--- package could not start from one tarball, and every project the version
--- rule sent there got no server. The fixture is the JS one's shape (project
--- bind-mounted, `node_modules` on a named volume) on TypeScript 5.8.3.
---
--- What matters most is which TypeScript runs. `ts_ls` ships none and must
--- run the project's own; a server that brought its own would check a 5.8
--- project with something else, which is the mismatch the version rule
--- exists to prevent.
---
--- Requires `tests/integration/setup.sh` to have run. Skipped unless
--- `RIFT_INTEGRATION` is set; `make test-integration` sets it.
local config = require('rift.config')

local CONTAINER = os.getenv('RIFT_IT_TS_CONTAINER') or 'rift-it-ts5-app'
local VOLUME = os.getenv('RIFT_IT_TS_VOLUME') or 'rift-it-ts5-node-modules'

--- What the fixture's package.json pins.
local TS_VERSION = '5.8.3'

--- Node and a 2.4 MB tarball on a cold cache, then a TypeScript program load.
local TIMEOUT = 360000

local enabled = os.getenv('RIFT_INTEGRATION')
if not enabled or enabled == '' then
  describe('rift integration (ts_ls)', function()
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

---@param what string
---@param fn fun(): boolean
local function wait_for(what, fn)
  local deadline = vim.uv.now() + TIMEOUT
  repeat
    if fn() then
      return
    end
    breathe(400)
  until vim.uv.now() > deadline
  error(string.format('timed out after %ds waiting for %s', TIMEOUT / 1000, what), 2)
end

---@return string
local function fixture_dir()
  local this = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p')
  return vim.fs.dirname(this) .. '/tsfixture'
end

local FIXTURE = fixture_dir()
local MAIN = FIXTURE .. '/src/main.ts'

---@return table? client
local function ts_ls()
  return vim.lsp.get_clients({ name = 'ts_ls' })[1]
end

--- Every `window/logMessage` the servers send, from before the first
--- attach: `ts_ls` names the TypeScript it loaded in one of them.
local logged = {}
local original_log_handler = vim.lsp.handlers['window/logMessage']
vim.lsp.handlers['window/logMessage'] = function(err, result, ctx, ...)
  if result and result.message then
    logged[#logged + 1] = result.message
  end
  return original_log_handler(err, result, ctx, ...)
end

local running =
  sh('docker', 'ps', '--filter', 'name=^' .. CONTAINER .. '$', '--format', '{{.Names}}')
if running ~= CONTAINER then
  describe('rift integration (ts_ls)', function()
    it('needs the fixture container', function()
      error(
        string.format('`%s` is not running -- run tests/integration/setup.sh first', CONTAINER),
        0
      )
    end)
  end)
  return
end

describe('rift integration (ts_ls)', function()
  local main_buf
  local prepared = false

  --- Only the version marker, as in the JS spec: choosing the server is the
  --- version rule's job, and naming one here would test nothing.
  local function prepare()
    if prepared then
      return
    end
    prepared = true

    assert.is_true(config.save(FIXTURE, { version = 1 }), 'could not write the fixture .rift.json')

    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')

    vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
    main_buf = vim.api.nvim_get_current_buf()

    assert.equals('typescript', vim.bo[main_buf].filetype)
    assert.equals(FIXTURE, config.root(), 'the fixture must be its own project root')
  end

  local function ensure_attached()
    prepare()
    if ts_ls() then
      return
    end

    if (config.load(FIXTURE).container or {}).name then
      vim.cmd('RiftConnect')
    else
      vim.cmd('RiftInit ' .. CONTAINER)
    end

    wait_for('the ts_ls client to attach', function()
      return ts_ls() ~= nil
    end)
  end

  before_each(prepare)

  it('picks ts_ls for a project on TypeScript 5, and not tsc', function()
    ensure_attached()

    local c = ts_ls()
    assert.is_true(vim.lsp.buf_is_attached(main_buf, c.id), 'ts_ls is not on the buffer')
    assert.equals('docker', c.config.cmd[1], 'ts_ls is not running through docker')
    assert.equals(0, #vim.lsp.get_clients({ name = 'tsc', bufnr = main_buf }))
  end)

  it("runs the pinned bundle on rift's Node, from its own versioned directory", function()
    ensure_attached()

    local cmd = ts_ls().config.cmd
    local pin = require('rift.adapters.lsp.ts_ls').provision.pin
    -- The fixture is `node:22`, Debian: the glibc Node, never the musl one.
    assert.equals('/opt/rift/node-gnu', cmd[vim.fn.index(cmd, '--entrypoint') + 2])
    assert.equals(
      '/opt/rift/versions/typescript-language-server/' .. pin.version .. '/lib/cli.mjs',
      cmd[#cmd - 1]
    )
    assert.equals('--stdio', cmd[#cmd])
  end)

  it('mounts the node_modules volume at the host path', function()
    ensure_attached()

    assert.is_true(
      vim.tbl_contains(ts_ls().config.cmd, VOLUME .. ':' .. FIXTURE .. '/node_modules'),
      'the node_modules volume is not mounted at the host path'
    )
  end)

  it("runs the project's own TypeScript, from the volume", function()
    ensure_attached()

    local line
    wait_for('ts_ls to say which TypeScript it loaded', function()
      for _, m in ipairs(logged) do
        if m:find('Using Typescript version', 1, true) then
          line = m
          return true
        end
      end
      return false
    end)

    assert.is_truthy(line:find('(workspace) ' .. TS_VERSION, 1, true), line)
    assert.is_truthy(
      line:find(FIXTURE .. '/node_modules/typescript/lib/tsserver.js', 1, true),
      "not the project's tsserver: " .. line
    )
  end)

  it('stays up past the pid watchdog', function()
    -- Measured: given a pid outside its namespace, ts_ls exits after 3.5s.
    -- rift nulls `processId`; a regression shows up as a dead client here.
    ensure_attached()
    local id = ts_ls().id

    breathe(8000)

    local c = vim.lsp.get_client_by_id(id)
    assert.is_truthy(c and not c:is_stopped(), 'ts_ls exited within 8s of attaching')
  end)

  it('reports the planted error and resolves the volume-only dependency', function()
    ensure_attached()

    wait_for('diagnostics to arrive', function()
      return #vim.diagnostic.get(main_buf) > 0
    end)
    breathe(2000)

    local messages = vim.tbl_map(function(d)
      return d.message
    end, vim.diagnostic.get(main_buf))

    local planted = vim.tbl_filter(function(m)
      return m:match("Type 'string' is not assignable to type 'number'") ~= nil
    end, messages)
    assert.is_true(#planted > 0, 'expected the planted error, got: ' .. vim.inspect(messages))

    local unresolved = vim.tbl_filter(function(m)
      return m:match('Cannot find module') or m:match('nanoid')
    end, messages)
    assert.equals(0, #unresolved, 'the dependency did not resolve: ' .. vim.inspect(unresolved))
  end)

  it('goes to a definition in the node_modules volume', function()
    ensure_attached()

    local position
    for i, l in ipairs(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false)) do
      local col = l:find('return nanoid()', 1, true)
      if col then
        position = { line = i - 1, character = col + 8 }
        break
      end
    end
    assert.is_truthy(position, 'the call to `nanoid` is not in the fixture')

    local location
    wait_for('a definition for nanoid', function()
      local responses = vim.lsp.buf_request_sync(main_buf, 'textDocument/definition', {
        textDocument = { uri = vim.uri_from_bufnr(main_buf) },
        position = position,
      }, 15000)
      for _, r in pairs(responses or {}) do
        if r.result and not vim.tbl_isempty(r.result) then
          location = vim.islist(r.result) and r.result[1] or r.result
          return true
        end
      end
      return false
    end)

    local file = vim.uri_to_fname(location.uri or location.targetUri)
    assert.is_truthy(
      vim.startswith(file, FIXTURE .. '/node_modules/nanoid/'),
      'expected a file in nanoid, got ' .. file
    )
  end)

  it('takes its tooling container down when the client stops', function()
    ensure_attached()

    for _, c in ipairs(vim.lsp.get_clients({ name = 'ts_ls' })) do
      c:stop()
    end

    wait_for('the tooling container to go', function()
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
      return stdout == ''
    end)
  end)
end)
