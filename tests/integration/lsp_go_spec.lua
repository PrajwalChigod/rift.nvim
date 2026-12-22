--- End-to-end for the first toolchain-dependent server: gopls built by the
--- `go_install` kind, and the `requires` preflight that refuses to attach it
--- to an image with no Go toolchain.
---
--- Both halves of task 14's acceptance live here because they are the same
--- claim from two sides: rift attaches gopls exactly when the image can
--- actually support it.
---
--- Requires `tests/integration/setup.sh` to have run. Skipped unless
--- `RIFT_INTEGRATION` is set; `make test-integration` sets it.
local config = require('rift.config')

local CONTAINER = os.getenv('RIFT_IT_GO_CONTAINER') or 'rift-it-go-app'
local RUNTIME_CONTAINER = os.getenv('RIFT_IT_GO_RUNTIME_CONTAINER') or 'rift-it-go-runtime'

--- Pinned so CI neither depends on the module proxy's notion of `latest` nor
--- rebuilds when a new gopls ships. Bump deliberately.
local GOPLS_VERSION = 'v0.23.0'

--- gopls is compiled from source in a builder container on a cold cache:
--- measured at 41s native and 1m50s emulated, before gopls then indexes the
--- module graph. Everything here is bounded by that one cold step.
local TIMEOUT = 600000

local enabled = os.getenv('RIFT_INTEGRATION')
if not enabled or enabled == '' then
  describe('rift integration (go)', function()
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
    breathe(500)
  until vim.uv.now() > deadline
  error(string.format('timed out after %ds waiting for %s', TIMEOUT / 1000, what), 2)
end

---@return string
local function fixture_dir()
  local this = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p')
  return vim.fs.dirname(this) .. '/gofixture'
end

local FIXTURE = fixture_dir()
local MAIN = FIXTURE .. '/main.go'

--- Scoped by session as well as project, so a container left behind by
--- another run cannot decide this suite's assertions.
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

--- rift's gopls client, or nil.
---
--- Not just the first client named `gopls`: a host gopls can share the name
--- (a config that enabled it before rift connected, or one rift is in the
--- middle of replacing), and `[1]` is whichever started first. Picking that
--- one made the first test fail on a machine where one turned up, and made
--- `ensure_attached` stop waiting before rift's client existed. Whether a
--- host gopls is left on the buffer is asserted on its own, below.
---@return table? client
local function gopls()
  for _, c in ipairs(vim.lsp.get_clients({ name = 'gopls' })) do
    if c.config.cmd[1] == 'docker' and not c:is_stopped() then
      return c
    end
  end
  return nil
end

--- Every gopls client on `buf` that is not running through docker: the
--- host server rift promises to replace (README, "Your LSP config").
---@param buf integer
---@return string[] cmds, one line each
local function host_gopls(buf)
  local found = {}
  for _, c in ipairs(vim.lsp.get_clients({ name = 'gopls', bufnr = buf })) do
    if c.config.cmd[1] ~= 'docker' and not c:is_stopped() then
      found[#found + 1] = string.format('client %d: %s', c.id, table.concat(c.config.cmd, ' '))
    end
  end
  return found
end

--- Capture what rift reports instead of letting it render.
---
--- Not only to assert on it: a multi-line `vim.notify` at ERROR level puts
--- Neovim on the hit-enter prompt, and in a headless test run there is
--- nobody to answer it. Capturing is what the assertions need anyway.
---@param fn fun()
---@return string[] errors
local function capturing_errors(fn)
  local log = require('rift.log')
  local original = log.error
  local errors = {}

  log.error = function(msg)
    errors[#errors + 1] = msg
  end

  local ok, err = pcall(fn)
  -- Commands run in the background: the errors arrive once rift is done.
  vim.wait(600000, function()
    return not require('rift.session').busy()
  end, 50)
  log.error = original
  if not ok then
    error(err, 0)
  end
  return errors
end

for _, name in ipairs({ CONTAINER, RUNTIME_CONTAINER }) do
  local running = sh('docker', 'ps', '--filter', 'name=^' .. name .. '$', '--format', '{{.Names}}')
  if running ~= name then
    describe('rift integration (go)', function()
      it('needs the fixture containers', function()
        error(string.format('`%s` is not running -- run tests/integration/setup.sh first', name), 0)
      end)
    end)
    return
  end
end

describe('rift integration (go, gopls)', function()
  local main_buf
  local prepared = false

  --- The pre-`:RiftInit` state: a `.rift.json` carrying the gopls pin and
  --- nothing else. It doubles as the root marker, since the fixture has no
  --- `.git` of its own and would otherwise resolve to rift's checkout.
  local function prepare()
    if prepared then
      return
    end
    prepared = true

    assert.is_true(
      config.save(FIXTURE, {
        version = 1,
        adapters = { lsp = { overrides = { gopls = { version = GOPLS_VERSION } } } },
      }),
      'could not write the fixture .rift.json'
    )

    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')

    vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
    main_buf = vim.api.nvim_get_current_buf()

    assert.equals('go', vim.bo[main_buf].filetype)
    assert.equals(FIXTURE, config.root(), 'the fixture must be its own project root')
  end

  local function ensure_attached()
    prepare()
    if gopls() then
      return
    end

    if (config.load(FIXTURE).container or {}).name then
      vim.cmd('RiftConnect')
    else
      vim.cmd('RiftInit ' .. CONTAINER)
    end

    wait_for('the gopls client to attach', function()
      return gopls() ~= nil
    end)
  end

  before_each(prepare)

  it('builds gopls into the host cache and attaches it', function()
    ensure_attached()

    local c = gopls()
    assert.is_truthy(c, 'gopls did not attach')
    assert.is_true(vim.lsp.buf_is_attached(main_buf, c.id), 'gopls is not on the buffer')
    assert.equals('docker', c.config.cmd[1], 'gopls is not running through docker')
    -- rift's client being there is not enough: a host gopls left attached
    -- beside it keeps answering from the host, where the image's modules are
    -- not. This is what still fails if rift stops replacing one.
    local host = host_gopls(main_buf)
    assert.same({}, host, 'a host gopls is still on the buffer: ' .. vim.inspect(host))
    -- The fixture pins gopls, so it runs from its own version directory and
    -- leaves `bin/<platform>/gopls` -- which every project on this machine
    -- reads -- wherever it was.
    local versioned = '/opt/rift/versions/gopls/' .. GOPLS_VERSION .. '/gopls'
    assert.is_true(
      vim.tbl_contains(c.config.cmd, versioned),
      'gopls is not entered from its version directory: ' .. vim.inspect(c.config.cmd)
    )

    -- `go_install` put a real binary in the cache. Read the mount out of the
    -- argv rather than recomputing the platform: what the container will run
    -- is whatever that flag points at.
    local bin_mount
    for _, a in ipairs(c.config.cmd) do
      bin_mount = a:match('^(.*):/opt/rift:ro$') or bin_mount
    end
    assert.is_truthy(bin_mount, 'no /opt/rift mount in the argv')
    assert.equals(
      1,
      vim.fn.filereadable(bin_mount .. '/versions/gopls/' .. GOPLS_VERSION .. '/gopls'),
      'gopls is not in the host cache at ' .. tostring(bin_mount)
    )
  end)

  it('reports the planted error and resolves the image-only dependency', function()
    ensure_attached()

    wait_for('diagnostics to arrive', function()
      return #vim.diagnostic.get(main_buf) > 0
    end)

    -- gopls publishes the import failure first and the type error after the
    -- package loads, so settle before reading the list.
    breathe(3000)

    local messages = vim.tbl_map(function(d)
      return d.message
    end, vim.diagnostic.get(main_buf))

    local planted = vim.tbl_filter(function(m)
      return m:match('undefinedFunction') ~= nil
    end, messages)
    assert.is_true(#planted > 0, 'expected the planted error, got: ' .. vim.inspect(messages))

    -- `github.com/google/uuid` is in the image's module cache and nowhere on
    -- the host: an unresolved import means gopls is not running next to it.
    local unresolved = vim.tbl_filter(function(m)
      return m:match('could not import') or m:match('no required module provides')
    end, messages)
    assert.equals(0, #unresolved, 'the dependency did not resolve: ' .. vim.inspect(unresolved))
  end)

  it('opens a module-cache file read-only through the shim', function()
    ensure_attached()

    local position
    for i, line in ipairs(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false)) do
      local col = line:find('uuid.New()', 1, true)
      if col then
        position = { line = i - 1, character = col + 4 }
        break
      end
    end
    assert.is_truthy(position, '`uuid.New()` is not in the fixture')

    local location
    wait_for('a definition for uuid.New', function()
      local responses = vim.lsp.buf_request_sync(main_buf, 'textDocument/definition', {
        textDocument = { uri = vim.uri_from_bufnr(main_buf) },
        position = position,
      }, 20000)
      for _, response in pairs(responses or {}) do
        local result = response.result
        if result and not vim.tbl_isempty(result) then
          location = vim.islist(result) and result[1] or result
          return true
        end
      end
      return false
    end)

    local uri = location.uri or location.targetUri
    -- GOMODCACHE lives in the image's layers, so the URI is a container path
    -- with no host counterpart -- exactly the out-of-mount case.
    assert.is_truthy(uri:match('/pkg/mod/'), 'expected a module-cache URI, got ' .. uri)

    vim.lsp.util.show_document(location, 'utf-8', { focus = true })
    local dep = vim.api.nvim_get_current_buf()

    assert.equals(vim.uri_to_fname(uri), vim.api.nvim_buf_get_name(dep))
    assert.is_true(vim.bo[dep].readonly, 'the fetched buffer is writable')
    assert.is_false(vim.bo[dep].modifiable, 'the fetched buffer is modifiable')
    assert.is_true(vim.api.nvim_buf_line_count(dep) > 1, 'the fetched buffer is empty')
    assert.equals('go', vim.bo[dep].filetype)
    -- The buffer joins gopls once its root is answered, a moment after it
    -- opens. Waiting here keeps that join out of the next test, where it
    -- would land after the stop and start gopls again (RIFT-64 now lets
    -- that start succeed instead of failing on the name).
    wait_for('the module-cache buffer to join gopls', function()
      local c = gopls()
      return c ~= nil and vim.lsp.buf_is_attached(dep, c.id)
    end)

    vim.api.nvim_set_current_buf(main_buf)
  end)

  it('takes the tooling container down when the client stops', function()
    ensure_attached()

    for _, c in ipairs(vim.lsp.get_clients({ name = 'gopls' })) do
      c:stop()
    end

    wait_for('the tooling container to exit', function()
      return #tooling_containers() == 0
    end)
  end)
end)

describe('rift integration (go, runtime-only image)', function()
  --- Start from nothing attached and nothing bound.
  ---
  --- `lsp.detach` matters as much as the fresh `.rift.json`: the suite above
  --- left `gopls` enabled, and an enabled server autostarts on the open
  --- buffer with the argv it was registered with -- which would start the
  --- very container these tests assert does not exist.
  before_each(function()
    require('rift.lsp').detach('gopls')
    require('rift.lsp').forget()
    assert.is_true(config.save(FIXTURE, { version = 1 }))
    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')
  end)

  it('refuses to attach gopls and names the missing toolchain', function()
    local errors = capturing_errors(function()
      vim.cmd('RiftInit ' .. RUNTIME_CONTAINER)
    end)

    assert.is_true(#errors > 0, 'rift attached to an image with no Go toolchain')

    local refusal
    for _, msg in ipairs(errors) do
      if msg:match('cannot attach gopls') then
        refusal = msg
      end
    end
    assert.is_truthy(refusal, 'no refusal reported, got: ' .. vim.inspect(errors))

    assert.is_truthy(refusal:match('`go` was not found'), refusal)
    -- The adapter's own `why`: the message has to say what gopls needed it
    -- for, or it is just an error code in prose.
    assert.is_truthy(refusal:match('go list'), refusal)
    assert.is_truthy(refusal:match('runtime%-only build stage'), refusal)
  end)

  it('starts nothing and builds nothing for a server it refused', function()
    capturing_errors(function()
      vim.cmd('RiftInit ' .. RUNTIME_CONTAINER)
    end)

    assert.is_nil(vim.lsp.get_clients({ name = 'gopls' })[1], 'a gopls client was started')
    assert.same({}, tooling_containers(), 'a tooling container was started')
  end)
end)
