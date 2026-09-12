--- End-to-end for TypeScript 7's native server and the `npm_binary` kind,
--- against a project whose `node_modules` lives on a **named volume**.
---
--- That volume is the point. Path parity mounts the project at its host
--- path, but `--volumes-from` brings `node_modules` in at the app's path
--- instead, so without the adapter's second mount the server would resolve
--- nothing -- and for a TypeScript project that means no compiler at all.
--- Everything else here is downstream of that working.
---
--- Requires `tests/integration/setup.sh` to have run. Skipped unless
--- `RIFT_INTEGRATION` is set; `make test-integration` sets it.
local config = require('rift.config')

local CONTAINER = os.getenv('RIFT_IT_JS_CONTAINER') or 'rift-it-js-app'
local VOLUME = os.getenv('RIFT_IT_JS_VOLUME') or 'rift-it-js-node-modules'

--- The version the fixture's package.json depends on. The suite asserts rift
--- installs *this*, not the latest release: the server is the compiler, so
--- the project's version is the only correct one.
local TS_VERSION = '7.0.2'

--- A 26 MB npm package on a cold cache, then a TypeScript program load.
local TIMEOUT = 240000

local enabled = os.getenv('RIFT_INTEGRATION')
if not enabled or enabled == '' then
  describe('rift integration (javascript)', function()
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
  return vim.fs.dirname(this) .. '/jsfixture'
end

local FIXTURE = fixture_dir()
local MAIN = FIXTURE .. '/src/main.ts'

---@return string[] names
local function tooling_containers()
  local stdout = sh(
    'docker',
    'ps',
    '--filter',
    'label=rift.project=' .. FIXTURE,
    '--filter',
    'label=rift.session=' .. vim.fn.getpid(),
    '--format',
    '{{.Names}}'
  )
  return vim.split(stdout, '\n', { plain = true, trimempty = true })
end

---@return table? client
local function tsc()
  return vim.lsp.get_clients({ name = 'tsc' })[1]
end

local running =
  sh('docker', 'ps', '--filter', 'name=^' .. CONTAINER .. '$', '--format', '{{.Names}}')
if running ~= CONTAINER then
  describe('rift integration (javascript)', function()
    it('needs the fixture container', function()
      error(
        string.format('`%s` is not running -- run tests/integration/setup.sh first', CONTAINER),
        0
      )
    end)
  end)
  return
end

describe('rift integration (javascript, tsc)', function()
  local main_buf
  local prepared = false

  --- The pre-`:RiftInit` state: a `.rift.json` with only the version marker,
  --- which doubles as the project root marker. Deliberately **no** adapter
  --- entry -- picking the server is what the version rule is for, and naming
  --- one here would test nothing.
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
    if tsc() then
      return
    end

    if (config.load(FIXTURE).container or {}).name then
      vim.cmd('RiftConnect')
    else
      vim.cmd('RiftInit ' .. CONTAINER)
    end

    wait_for('the tsc client to attach', function()
      return tsc() ~= nil
    end)
  end

  before_each(prepare)

  it('picks tsc from the version the project depends on', function()
    ensure_attached()

    local c = tsc()
    assert.is_truthy(c, 'tsc did not attach')
    assert.is_true(vim.lsp.buf_is_attached(main_buf, c.id), 'tsc is not on the buffer')
    assert.equals('docker', c.config.cmd[1], 'tsc is not running through docker')

    -- Nothing named a server: the project depends on TypeScript 7, and that
    -- is the whole reason this one was chosen.
    assert.is_true(
      vim.tbl_contains(c.config.cmd, '--lsp'),
      'not the native LSP mode: ' .. vim.inspect(c.config.cmd)
    )
    assert.is_true(vim.tbl_contains(c.config.cmd, '--stdio'))
  end)

  it('runs the binary from its package directory, with no node', function()
    ensure_attached()

    local cmd = tsc().config.cmd
    assert.is_true(
      vim.tbl_contains(cmd, '/opt/rift/ts/tsc'),
      'tsc is not entered from its package directory: ' .. vim.inspect(cmd)
    )
    -- The binary is a static Go executable. If this ever starts going
    -- through node, the delivery kind has regressed to a js_bundle.
    assert.is_false(vim.tbl_contains(cmd, '/opt/rift/node'), 'tsc went through node')
  end)

  it('installs the version the project pins, not the latest release', function()
    ensure_attached()

    local bin_mount
    for _, a in ipairs(tsc().config.cmd) do
      bin_mount = a:match('^(.*):/opt/rift:ro$') or bin_mount
    end
    assert.is_truthy(bin_mount, 'no /opt/rift mount in the argv')

    local link = vim.uv.fs_readlink(bin_mount .. '/ts')
    assert.is_truthy(link, 'nothing linked at the mount root')
    assert.is_truthy(link:find(TS_VERSION, 1, true), 'expected ' .. TS_VERSION .. ', got ' .. link)

    -- The data files the binary refuses to start without have to be its
    -- siblings through that link.
    assert.equals(1, vim.fn.filereadable(bin_mount .. '/ts/tsc'))
    assert.equals(1, vim.fn.filereadable(bin_mount .. '/ts/lib.d.ts'))
  end)

  it('mounts the node_modules volume at the host path', function()
    ensure_attached()

    local cmd = tsc().config.cmd
    local expected = VOLUME .. ':' .. FIXTURE .. '/node_modules'
    assert.is_true(
      vim.tbl_contains(cmd, expected),
      'the node_modules volume is not mounted at the host path: ' .. vim.inspect(cmd)
    )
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

    -- `nanoid` is in the volume and nowhere on the host. An unresolved import
    -- would mean the second mount did not take.
    local unresolved = vim.tbl_filter(function(m)
      return m:match('Cannot find module') or m:match('nanoid')
    end, messages)
    assert.equals(0, #unresolved, 'the dependency did not resolve: ' .. vim.inspect(unresolved))
  end)

  it('answers hover over the wire', function()
    ensure_attached()

    local position
    for i, line in ipairs(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false)) do
      local col = line:find('export function greet', 1, true)
      if col then
        position = { line = i - 1, character = col + 16 }
        break
      end
    end
    assert.is_truthy(position, '`greet` is not in the fixture')

    local hover
    wait_for('a hover for greet', function()
      local responses = vim.lsp.buf_request_sync(main_buf, 'textDocument/hover', {
        textDocument = { uri = vim.uri_from_bufnr(main_buf) },
        position = position,
      }, 15000)
      for _, r in pairs(responses or {}) do
        if r.result and r.result.contents then
          hover = r.result.contents
          return true
        end
      end
      return false
    end)

    local text = type(hover) == 'table' and (hover.value or vim.inspect(hover)) or tostring(hover)
    assert.is_truthy(text:find('greet', 1, true), 'hover said nothing about greet: ' .. text)
  end)

  it('returns project definitions at the host path, untranslated', function()
    ensure_attached()

    local position
    for i, line in ipairs(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false)) do
      local col = line:find("greet('rift')", 1, true)
      if col then
        position = { line = i - 1, character = col + 1 }
        break
      end
    end
    assert.is_truthy(position, 'the call to `greet` is not in the fixture')

    local location
    wait_for('a definition for greet', function()
      local responses = vim.lsp.buf_request_sync(main_buf, 'textDocument/definition', {
        textDocument = { uri = vim.uri_from_bufnr(main_buf) },
        position = position,
      }, 15000)
      for _, r in pairs(responses or {}) do
        local result = r.result
        if result and not vim.tbl_isempty(result) then
          location = vim.islist(result) and result[1] or result
          return true
        end
      end
      return false
    end)

    -- Path parity: a project file comes back at the path the editor already
    -- knows, with nothing to translate.
    assert.equals(MAIN, vim.uri_to_fname(location.uri or location.targetUri))
  end)

  it('takes its tooling container down when the client stops', function()
    ensure_attached()

    for _, c in ipairs(vim.lsp.get_clients({ name = 'tsc' })) do
      c:stop()
    end

    wait_for('the tooling container to exit', function()
      return #tooling_containers() == 0
    end)
  end)
end)
