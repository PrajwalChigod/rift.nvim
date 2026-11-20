--- End-to-end for TypeScript 7's native server and the `npm_binary` kind,
--- against a project whose `node_modules` lives on a **named volume**, and
--- for `biome` attaching alongside it on the same buffer.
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

--- A 26 MB npm package on a cold cache, then a TypeScript program load --
--- and, for the second suite, a 55 MB biome release beside it.
local TIMEOUT = 360000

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
--- Valid TypeScript that biome lints. See the file's own comment.
local LINT = FIXTURE .. '/src/lint.ts'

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

  --- The `--entrypoint` of the client's `docker run` argv.
  ---@return string
  local function entrypoint()
    local cmd = tsc().config.cmd
    for i, a in ipairs(cmd) do
      if a == '--entrypoint' then
        return cmd[i + 1]
      end
    end
    error('no --entrypoint in the argv: ' .. vim.inspect(cmd))
  end

  --- The host directory mounted at `/opt/rift`.
  ---@return string
  local function bin_mount()
    for _, a in ipairs(tsc().config.cmd) do
      local dir = a:match('^(.*):/opt/rift:ro$')
      if dir then
        return dir
      end
    end
    error('no /opt/rift mount in the argv')
  end

  it('runs the binary from its package directory, with no node', function()
    ensure_attached()

    assert.is_truthy(
      entrypoint():match('/tsc$'),
      'tsc is not entered from its package directory: ' .. entrypoint()
    )
    -- The binary is a static Go executable. If this ever starts going
    -- through node, the delivery kind has regressed to a js_bundle.
    for _, arg in ipairs(tsc().config.cmd) do
      assert.is_nil(arg:match('^/opt/rift/node'), 'tsc went through node: ' .. arg)
    end
  end)

  it('runs the version the project pins from its own directory, not the shared link', function()
    ensure_attached()

    -- The project's TypeScript is not `latest`, so it must not move
    -- `bin/<platform>/ts`, which every project on this machine reads.
    assert.equals(
      '/opt/rift/versions/tsc/' .. TS_VERSION .. '/lib/tsc',
      entrypoint(),
      'tsc is not running from its own version directory'
    )

    -- The data files the binary refuses to start without have to be its
    -- siblings in that directory.
    local dir = bin_mount() .. '/versions/tsc/' .. TS_VERSION .. '/lib'
    assert.equals(1, vim.fn.filereadable(dir .. '/tsc'))
    assert.equals(1, vim.fn.filereadable(dir .. '/lib.d.ts'))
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

  it('opens a declaration from the node_modules volume read-only', function()
    ensure_attached()

    local position
    for i, line in ipairs(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false)) do
      local col = line:find('return nanoid()', 1, true)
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
        local result = r.result
        if result and not vim.tbl_isempty(result) then
          location = vim.islist(result) and result[1] or result
          return true
        end
      end
      return false
    end)

    -- The tooling container sees the volume at the project's path; the
    -- host has only the empty mountpoint, and the app has it at /src.
    local file = vim.uri_to_fname(location.uri or location.targetUri)
    local prefix = FIXTURE .. '/node_modules/'
    assert.is_truthy(vim.startswith(file, prefix), 'expected a node_modules file, got ' .. file)
    assert.equals(0, vim.fn.filereadable(file), 'the host has this file, so the shim never ran')

    vim.lsp.util.show_document(location, 'utf-8', { focus = true })
    local decl = vim.api.nvim_get_current_buf()
    local in_app = '/src/node_modules/' .. file:sub(#prefix + 1)
    local expected = sh('docker', 'exec', CONTAINER, 'cat', in_app)

    assert.equals(file, vim.api.nvim_buf_get_name(decl))
    assert.is_true(vim.bo[decl].readonly, 'the declaration buffer is writable')
    assert.is_false(vim.bo[decl].modifiable, 'the declaration buffer is modifiable')
    assert.equals(
      expected,
      vim.trim(table.concat(vim.api.nvim_buf_get_lines(decl, 0, -1, false), '\n'))
    )

    -- A volume changes under a fixed image id, so nothing of it is cached.
    local image = sh('docker', 'inspect', '--format', '{{.Image}}', CONTAINER)
    local cached = require('rift.remote').cache_dir({ image = image }) .. '/src/node_modules'
    assert.equals(0, vim.fn.isdirectory(cached), 'the volume file was cached at ' .. cached)

    -- The server joins the declaration buffer too, so a jump from inside it
    -- works. Neovim schedules that start; waiting for it here keeps it from
    -- landing in the next test, after that test has stopped the client: a
    -- start then would run a second container under the stopping one's name,
    -- which docker refuses (exit 125).
    wait_for('tsc to join the declaration buffer', function()
      return tsc() ~= nil and vim.lsp.buf_is_attached(decl, tsc().id)
    end)

    vim.api.nvim_set_current_buf(main_buf)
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

--- biome alongside tsc: two servers on one buffer, each in its own tooling
--- container, and the writable state mount that lets biome's daemon start at
--- all.
---
--- Separate from the suite above because it is a different binding: `biome`
--- is never chosen by the version rule, so `.rift.json` has to name it.
describe('rift integration (javascript, tsc + biome)', function()
  local lint_buf
  local prepared = false

  ---@param name string
  ---@return table? client
  local function client(name)
    return vim.lsp.get_clients({ name = name })[1]
  end

  local function prepare()
    if prepared then
      return
    end
    prepared = true

    -- The suite above left `tsc` enabled and its config registered. Drop
    -- both, so this binding is built from scratch rather than inheriting an
    -- argv that knows nothing about biome.
    for _, name in ipairs({ 'tsc', 'biome' }) do
      require('rift.lsp').detach(name)
    end
    require('rift.lsp').forget()
    require('rift.adapters.lsp').forget()

    -- And the buffers. The suite above left `main.ts` loaded, and `:edit` on
    -- an already-loaded buffer does not re-fire `FileType` -- which is what
    -- `vim.lsp.enable` attaches on. Without this the second suite would be
    -- asserting against whatever happened to still be attached from the
    -- first one.
    vim.cmd('silent! %bwipeout!')

    -- A linter is opted into, never guessed: naming both here is exactly how
    -- a developer would ask for this pairing.
    assert.is_true(
      config.save(FIXTURE, {
        version = 1,
        adapters = { lsp = { servers = { javascript = { 'tsc', 'biome' } } } },
      }),
      'could not write the fixture .rift.json'
    )

    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')

    vim.cmd('edit ' .. vim.fn.fnameescape(LINT))
    lint_buf = vim.api.nvim_get_current_buf()
    assert.equals('typescript', vim.bo[lint_buf].filetype)
  end

  local function ensure_attached()
    prepare()
    if client('biome') and client('tsc') then
      return
    end

    vim.cmd('RiftInit ' .. CONTAINER)

    wait_for('both clients to attach', function()
      return client('biome') ~= nil and client('tsc') ~= nil
    end)
  end

  before_each(prepare)

  it('attaches both servers to one buffer, each in its own container', function()
    ensure_attached()

    local names = {}
    for _, c in ipairs(vim.lsp.get_clients({ bufnr = lint_buf })) do
      names[c.name] = c
    end
    assert.is_truthy(names.tsc, 'tsc is not on the buffer')
    assert.is_truthy(names.biome, 'biome is not on the buffer')

    -- Two clients, two containers: nothing is shared between servers but the
    -- app container they were cloned from.
    local containers = tooling_containers()
    assert.is_true(#containers >= 2, 'expected two tooling containers, got ' .. #containers)

    local biome_named = vim.tbl_filter(function(n)
      return n:match('biome') ~= nil
    end, containers)
    assert.equals(1, #biome_named, 'no biome tooling container: ' .. vim.inspect(containers))
  end)

  it('starts the daemon from a writable state mount', function()
    ensure_attached()

    local cmd = client('biome').config.cmd
    assert.is_true(
      vim.tbl_contains(cmd, '--log-path=/opt/rift-state/biome'),
      'biome was not told where to log: ' .. vim.inspect(cmd)
    )

    local state
    for i, a in ipairs(cmd) do
      if a == '-v' then
        state = cmd[i + 1]:match('^(.*):/opt/rift%-state/biome$') or state
      end
    end
    assert.is_truthy(state, 'no state mount in the argv')
    assert.equals(1, vim.fn.isdirectory(state), 'the state directory was never created')

    -- The daemon writes its log there, and that it started at all is what
    -- proves the mount is writable: with a read-only or absent directory it
    -- exits before answering `initialize`.
    wait_for('the daemon to write its log', function()
      return #vim.fn.glob(state .. '/*', false, true) > 0
    end)
  end)

  it('reports its own lint finding, and leaves the checker to report its', function()
    ensure_attached()

    wait_for('biome to report the double equals', function()
      for _, d in ipairs(vim.diagnostic.get(lint_buf)) do
        if d.message:match('Using == may be unsafe') then
          return true
        end
      end
      return false
    end)

    -- The checker has nothing to say about this file -- `a == b` between two
    -- strings is valid TypeScript -- so anything it did say would mean the
    -- two servers are interfering.
    local type_errors = vim.tbl_filter(function(d)
      return d.message:match('not assignable') ~= nil
    end, vim.diagnostic.get(lint_buf))
    assert.equals(
      0,
      #type_errors,
      'tsc reported on a file it should not: ' .. vim.inspect(type_errors)
    )

    -- And the checker still reports on the file that is its business, with
    -- biome attached to that buffer too.
    vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
    local main_buf = vim.api.nvim_get_current_buf()

    wait_for('tsc to report the planted error with biome attached', function()
      for _, d in ipairs(vim.diagnostic.get(main_buf)) do
        if d.message:match("Type 'string' is not assignable to type 'number'") then
          return true
        end
      end
      return false
    end)

    vim.api.nvim_set_current_buf(lint_buf)
  end)

  it('takes both tooling containers down on :RiftDisconnect', function()
    ensure_attached()

    -- Through the command rather than by stopping clients by hand. Stopping
    -- a client behind rift's back is a *crash* as far as the session is
    -- concerned, and it correctly relaunches the server a couple of seconds
    -- later -- which is a reconnect racing the assertion, not a teardown
    -- failure. `:RiftDisconnect` is what a developer types, and it cancels
    -- the reconnect before stopping anything.
    local log = require('rift.log')
    local original = log.warn
    local warnings = {}
    log.warn = function(msg)
      warnings[#warnings + 1] = msg
    end
    -- Neovim's own report of a client whose process exited non-zero. tsc
    -- answers a clean `exit` with status 1 ("error handling method 'exit':
    -- EOF"), so a stop rift asked for used to read like a crash.
    local original_notify = vim.notify
    local notified = {}
    vim.notify = function(msg, ...)
      notified[#notified + 1] = msg
      return original_notify(msg, ...)
    end

    local ok, err = pcall(vim.cmd, 'RiftDisconnect')
    -- The command runs in the background; its warnings arrive once it is done.
    wait_for('the disconnect to finish', function()
      return not require('rift.session').busy()
    end)
    -- Neovim reports an exit a couple of event-loop turns after it.
    breathe(1500)
    log.warn = original
    vim.notify = original_notify
    assert.is_true(ok, tostring(err))

    local crashed = vim.tbl_filter(function(m)
      return tostring(m):match('quit with exit code') ~= nil
    end, notified)
    assert.same({}, crashed, 'a stop rift asked for was reported as a failure')

    -- Closing stdin is what kills a tooling container. rift force-removes
    -- anything still standing after its timeout and says so when it has to,
    -- so silence here is the real claim: both died on their own, biome's
    -- daemon included.
    local outlived = vim.tbl_filter(function(m)
      return m:match('outlived its client') ~= nil
    end, warnings)
    assert.same({}, outlived)

    assert.same({}, tooling_containers())
  end)
end)
