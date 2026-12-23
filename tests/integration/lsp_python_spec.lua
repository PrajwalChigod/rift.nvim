--- End-to-end suite against a real container: the behaviours no unit test can
--- reach -- attach, diagnostics resolved from the image, path parity,
--- out-of-mount navigation, the second hop, the file cache, container
--- lifetime and restart detection.
---
--- Requires `tests/integration/setup.sh` to have run. Skipped unless
--- `RIFT_INTEGRATION` is set; `make test-integration` sets it.
---
--- The tests share one bound session and run in order on purpose: a fresh
--- `:RiftInit` per test would spend most of the suite's budget starting
--- containers, and the lifetime and restart tests are about transitions
--- between states, not about states in isolation.
local config = require('rift.config')

local CONTAINER = os.getenv('RIFT_IT_CONTAINER') or 'rift-it-app'
local IMAGE = os.getenv('RIFT_IT_IMAGE') or 'rift-it-img'

--- Pinned so CI neither depends on GitHub's release API on a warm cache nor
--- breaks when a new ty ships. Bump deliberately.
local TY_VERSION = '0.0.79'

local TIMEOUT = 30000

local enabled = os.getenv('RIFT_INTEGRATION')
if not enabled or enabled == '' then
  describe('rift integration', function()
    pending('set RIFT_INTEGRATION=1 and run tests/integration/setup.sh first', function() end)
  end)
  return
end

--- Sleep while letting the event loop run. `vim.wait` with a predicate that
--- blocks (a `vim.system():wait()`, say) deadlocks the loop, so every poll
--- below calls docker *outside* the predicate and only sleeps inside it.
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

--- Poll `fn` until it is true, or fail the test naming what never happened.
---@param what string
---@param fn fun(): boolean
local function wait_for(what, fn)
  local deadline = vim.uv.now() + TIMEOUT
  repeat
    if fn() then
      return
    end
    breathe(200)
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
local INIT = FIXTURE .. '/app/__init__.py'

--- Tooling containers rift has running for the fixture project *in this
--- Neovim*. Scoped by session, not just by project: a container left behind
--- by another run would otherwise make "they all exited" unprovable here.
---@return string[]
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

---@return string id
local function app_id()
  return (sh('docker', 'inspect', '--format', '{{.Id}}', CONTAINER))
end

---@return table? client
local function ty_client()
  return vim.lsp.get_clients({ name = 'ty' })[1]
end

--- 0-indexed position of `needle` in `buf`, offset `column_offset` into it.
---@param buf integer
---@param needle string
---@param column_offset integer?
---@return table position
local function position_of(buf, needle, column_offset)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    local col = line:find(needle, 1, true)
    if col then
      return { line = i - 1, character = col - 1 + (column_offset or 0) }
    end
  end
  error(string.format('`%s` is not in %s', needle, vim.api.nvim_buf_get_name(buf)), 2)
end

--- The definition location for a position, over the wire.
---@param buf integer
---@param pos table
---@return table? location
local function definition(buf, pos)
  local responses = vim.lsp.buf_request_sync(buf, 'textDocument/definition', {
    textDocument = { uri = vim.uri_from_bufnr(buf) },
    position = pos,
  }, TIMEOUT)

  for _, response in pairs(responses or {}) do
    local result = response.result
    if result and not vim.tbl_isempty(result) then
      return vim.islist(result) and result[1] or result
    end
  end
  return nil
end

---@param location table
---@return string
local function uri_of(location)
  return location.uri or location.targetUri
end

--- Jump the way a user does, so the `BufNewFile` shim runs.
---@param buf integer
---@param needle string
---@param column_offset integer?
---@param what string
---@return integer buffer
local function jump_to_definition(buf, needle, column_offset, what)
  local from = vim.api.nvim_buf_get_name(buf)
  local pos = position_of(buf, needle, column_offset)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { pos.line + 1, pos.character })
  vim.lsp.buf.definition()

  wait_for(what, function()
    local name = vim.api.nvim_buf_get_name(0)
    return name ~= from and name:match('site%-packages') ~= nil
  end)
  return vim.api.nvim_get_current_buf()
end

--- Checked once, at load: an assertion inside `before_each` would abort the
--- file with a traceback instead of saying the one thing that needs saying.
local app_running =
  sh('docker', 'ps', '--filter', 'name=^' .. CONTAINER .. '$', '--format', '{{.Names}}')
if app_running ~= CONTAINER then
  describe('rift integration', function()
    it('needs the fixture container', function()
      error(
        string.format('`%s` is not running -- run tests/integration/setup.sh first', CONTAINER),
        0
      )
    end)
  end)
  return
end

describe('rift integration (python, ty)', function()
  local main_buf
  local prepared = false

  --- Put the project in its pre-`:RiftInit` state: a `.rift.json` carrying
  --- only the version and the ty pin. It doubles as the root marker -- without
  --- it `config.root()` would walk up to rift's own checkout, since the
  --- fixture has no `.git` of its own.
  local function prepare()
    if prepared then
      return
    end
    prepared = true

    assert.is_true(
      config.save(FIXTURE, {
        version = 1,
        adapters = { lsp = { overrides = { ty = { version = TY_VERSION } } } },
      }),
      'could not write the fixture .rift.json'
    )

    -- The plenary busted child runs with --noplugin, and filetype detection
    -- off means no FileType event and so no attach.
    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')

    vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
    main_buf = vim.api.nvim_get_current_buf()

    assert.equals(
      FIXTURE,
      config.root(),
      'the fixture must be its own project root, or rift binds the wrong directory'
    )
  end

  --- Attach if nothing is attached: `:RiftInit` the first time, `:RiftConnect`
  --- afterwards. `connect` puts back any server that is not running under a
  --- binding that still stands, so a client an earlier test stopped comes
  --- back without dropping the binding first.
  local function ensure_attached()
    prepare()
    if ty_client() then
      return
    end

    if (config.load(FIXTURE).container or {}).name then
      vim.cmd('RiftConnect')
    else
      vim.cmd('RiftInit ' .. CONTAINER)
    end

    wait_for('the ty client to attach', function()
      return ty_client() ~= nil
    end)
    wait_for('diagnostics to arrive', function()
      return #vim.diagnostic.get(main_buf) > 0
    end)
  end

  before_each(prepare)

  it('binds the container and attaches a client', function()
    ensure_attached()

    local bound = config.load(FIXTURE).container
    assert.is_truthy(bound, '.rift.json has no container block')
    assert.equals(CONTAINER, bound.name)
    assert.is_truthy(bound.id:match('^%x+$'), 'container id is not a hex id: ' .. bound.id)
    assert.is_truthy(bound.image:match('^sha256:%x+$'), 'image is not a digest: ' .. bound.image)

    local client = ty_client()
    assert.is_truthy(client, 'no ty client attached')
    assert.is_true(
      vim.lsp.buf_is_attached(main_buf, client.id),
      'the ty client is not attached to app/main.py'
    )
    assert.equals('docker', client.config.cmd[1], 'the client is not running through docker')
  end)

  it('labels its tooling container with what it is and which host started it', function()
    ensure_attached()

    local name = require('rift.lsp').attached.ty.container
    wait_for('the ty tooling container to start', function()
      return vim.tbl_contains(tooling_containers(), name)
    end)

    local labels =
      vim.json.decode((sh('docker', 'inspect', '--format', '{{json .Config.Labels}}', name)))
    assert.equals('lsp', labels['rift.kind'])
    assert.equals(vim.uv.os_gethostname(), labels['rift.host'])
    assert.equals(require('rift.run').session_label(), labels['rift.session'])
    assert.equals(FIXTURE, labels['rift.project'])
  end)

  it('reports the planted error and resolves the image-only dependency', function()
    ensure_attached()

    local messages = vim.tbl_map(function(d)
      return d.message
    end, vim.diagnostic.get(main_buf))

    local planted = vim.tbl_filter(function(m)
      return m:match('undefined_name') ~= nil
    end, messages)
    assert.equals(1, #planted, 'expected the planted error, got: ' .. vim.inspect(messages))

    -- The point of the whole plugin: `requests` lives only in the image, so an
    -- unresolved import here would mean the server is not next to it.
    local unresolved = vim.tbl_filter(function(m)
      return m:lower():match('unresolved%-import') or m:lower():match('cannot resolve')
    end, messages)
    assert.equals(0, #unresolved, 'dependency did not resolve: ' .. vim.inspect(unresolved))
  end)

  it('returns project definitions at the host path, untranslated', function()
    ensure_attached()

    local location = definition(main_buf, position_of(main_buf, 'greeting()'))
    assert.is_truthy(location, 'no definition for greeting()')
    assert.equals(
      vim.uri_from_fname(INIT),
      uri_of(location),
      'the project URI came back translated; path parity is broken'
    )
  end)

  it('opens an out-of-mount dependency file read-only', function()
    ensure_attached()

    -- +9 puts the cursor on `get` rather than on `requests`, so this resolves
    -- to where the function is defined instead of the package __init__.
    local buf = jump_to_definition(main_buf, 'requests.get', 9, 'requests/api.py to open')
    local name = vim.api.nvim_buf_get_name(buf)

    assert.is_truthy(name:match('/site%-packages/requests/api%.py$'), 'landed on ' .. name)
    assert.equals(0, vim.fn.filereadable(name), 'that path exists on the host; nothing was fetched')
    assert.is_true(vim.api.nvim_buf_line_count(buf) > 1, 'the fetched buffer is empty')
    assert.is_true(vim.bo[buf].readonly, 'the fetched buffer is writable')
    assert.is_false(vim.bo[buf].modifiable, 'the fetched buffer is modifiable')
    assert.equals('python', vim.bo[buf].filetype)
  end)

  it('navigates again from inside a fetched buffer, and caches what it fetched', function()
    ensure_attached()

    local api = jump_to_definition(main_buf, 'requests.get', 9, 'requests/api.py to open')
    local sessions = jump_to_definition(api, 'sessions.Session', 9, 'requests/sessions.py to open')
    local name = vim.api.nvim_buf_get_name(sessions)

    assert.is_truthy(name:match('/site%-packages/requests/sessions%.py$'), 'landed on ' .. name)

    local app = require('rift.session').current().app
    local cached = require('rift.remote').cache_path(app, name)
    assert.equals(1, vim.fn.filereadable(cached), 'not cached host-side at ' .. cached)

    vim.api.nvim_set_current_buf(main_buf)
  end)

  it('attaches nothing to a python file outside the project', function()
    ensure_attached()
    local before = #tooling_containers()

    -- ty's tooling container mounts the project and nothing else, so it
    -- could not even see this file.
    local elsewhere = vim.fn.tempname() .. '/elsewhere.py'
    vim.fn.mkdir(vim.fs.dirname(elsewhere), 'p')
    vim.fn.writefile({ 'x = 1' }, elsewhere)
    vim.cmd('edit ' .. vim.fn.fnameescape(elsewhere))
    local buf = vim.api.nvim_get_current_buf()
    assert.equals('python', vim.bo[buf].filetype)

    breathe(3000)
    local clients = #vim.lsp.get_clients({ bufnr = buf })
    local containers = #tooling_containers()

    vim.api.nvim_set_current_buf(main_buf)
    vim.api.nvim_buf_delete(buf, { force = true })
    vim.fn.delete(vim.fs.dirname(elsewhere), 'rf')

    assert.equals(0, clients, 'a client attached to ' .. elsewhere)
    assert.equals(before, containers, 'a tooling container started for ' .. elsewhere)
    assert.is_not_nil(ty_client(), "the project's client went away")
  end)

  it('takes its tooling container down when the client stops', function()
    ensure_attached()
    assert.is_true(#tooling_containers() > 0, 'no tooling container to stop')

    for _, client in ipairs(vim.lsp.get_clients({ name = 'ty' })) do
      client:stop()
    end

    wait_for('the tooling containers to exit', function()
      return #tooling_containers() == 0
    end)

    -- The container going down does not mean Neovim has finished deregistering
    -- the client; wait for that too so the next test's precondition holds.
    wait_for('the ty client to be gone', function()
      return ty_client() == nil
    end)
  end)

  it('takes down a server it stops while that server is still starting', function()
    -- A client that has not finished `initialize` is hidden from Neovim's
    -- default client query. Stopping only the clients it listed left this one
    -- running, with its container, after `:RiftDisconnect`.
    ensure_attached()
    vim.cmd('RiftDisconnect')
    wait_for('the disconnect to finish', function()
      return not require('rift.session').busy() and ty_client() == nil
    end)

    local log = require('rift.log')
    local original = log.warn
    local warnings = {}
    log.warn = function(msg)
      warnings[#warnings + 1] = msg
    end

    vim.cmd('RiftConnect')
    -- Polled tightly: initialize takes a fraction of a second.
    local starting
    vim.wait(30000, function()
      for _, c in ipairs(vim.lsp.get_clients({ name = 'ty', _uninitialized = true })) do
        if not c.initialized then
          starting = c
          return true
        end
      end
      return false
    end, 1)
    assert.is_not_nil(starting, 'never caught ty while it was starting')

    vim.cmd('RiftDisconnect')
    wait_for('the disconnect to finish', function()
      return not require('rift.session').busy()
    end)
    breathe(1500)
    log.warn = original

    assert.same({}, tooling_containers(), 'a tooling container outlived the disconnect')
    assert.same({}, vim.lsp.get_clients({ name = 'ty', _uninitialized = true }))
    local survived = vim.tbl_filter(function(m)
      return m:match('survived') ~= nil or m:match('outlived') ~= nil
    end, warnings)
    assert.same({}, survived)
  end)

  it('brings a client stopped by hand back on :RiftConnect', function()
    -- Runs on what the test above left: the client is gone and the binding
    -- still stands, which is where a user lands after stopping a server.
    assert.is_nil(ty_client(), 'the previous test left a client attached')

    vim.cmd('RiftConnect')

    wait_for('the ty client to come back', function()
      return ty_client() ~= nil
    end)
    assert.is_true(
      vim.lsp.buf_is_attached(main_buf, ty_client().id),
      'the restored client did not attach to the buffer that was already open'
    )
    wait_for('diagnostics from the restored client', function()
      return #vim.diagnostic.get(main_buf) > 0
    end)
  end)

  it('starts again cleanly when a file opens while the old container is still exiting', function()
    -- RIFT-64: a file of the same type opened just after a server stopped
    -- starts the same argv while docker may still be removing the old
    -- container, and docker refuses the name it still holds.
    ensure_attached()
    -- rift hides the warnings of exits it expects by wrapping vim.notify;
    -- start from none, so this capture sits underneath and sees only what
    -- would be shown.
    require('rift.lsp.exits').reset()
    local said = {}
    local saved = vim.notify
    vim.notify = function(msg, ...)
      said[#said + 1] = tostring(msg)
      return saved(msg, ...)
    end

    local old = assert(ty_client())
    old:stop()
    vim.wait(10000, function()
      return old:is_stopped() and vim.lsp.get_client_by_id(old.id) == nil
    end, 50)
    -- The client is gone once `docker run` returns, and docker may still be
    -- removing the container (`--rm`): a few hundred milliseconds on Docker
    -- Desktop, too short to hit on a native engine. A container that keeps
    -- the name for 800 ms stands in for that one.
    local name = require('rift.lsp').attached.ty.container
    local _, held = sh('docker', 'create', '--name', name, '--entrypoint', 'true', IMAGE)
    assert.equals(0, held, 'could not hold the name')
    vim.defer_fn(function()
      vim.system({ 'docker', 'rm', '-f', name })
    end, 800)
    vim.cmd('edit ' .. vim.fn.fnameescape(FIXTURE .. '/app/__init__.py'))
    local buf = vim.api.nvim_get_current_buf()

    local ok, err = pcall(wait_for, 'ty on the file opened during the stop', function()
      for _, c in ipairs(vim.lsp.get_clients({ name = 'ty', bufnr = buf })) do
        if c.id ~= old.id then
          return true
        end
      end
      return false
    end)
    vim.notify = saved
    vim.cmd('buffer ' .. main_buf)
    assert.is_true(ok, tostring(err))
    local refused = vim.tbl_filter(function(m)
      return m:find('exit code 125', 1, true) ~= nil
    end, said)
    assert.same({}, refused)
  end)

  it('treats a restart that keeps the container id as nothing to do', function()
    ensure_attached()
    local before = config.load(FIXTURE).container.id

    -- `docker restart` reuses the container, so its id does not move and there
    -- is nothing for rift to re-bind.
    sh('docker', 'restart', CONTAINER)
    vim.cmd('RiftConnect')
    wait_for('the connect to finish', function()
      return not require('rift.session').busy()
    end)

    assert.equals(before, config.load(FIXTURE).container.id, 'a restart should not re-bind')
  end)

  --- Replace the app container with a new one under the same name, as
  --- `docker compose up --force-recreate` does, and return the id it had.
  ---@return string before
  local function replace_container()
    local before = config.load(FIXTURE).container.id
    sh('docker', 'rm', '-f', CONTAINER)
    local _, code = sh(
      'docker',
      'run',
      '-d',
      '--init',
      '--name',
      CONTAINER,
      '-v',
      FIXTURE .. ':/app',
      '-w',
      '/app',
      IMAGE,
      'sleep',
      'infinity'
    )
    assert.equals(0, code, 'could not recreate the app container')
    assert.is_not.equals(before, app_id(), 'the recreated container kept its id')
    return before
  end

  --- The binding follows the new container: one client, and not the old
  --- one -- the client rift is shutting down stays in the list for a moment
  --- and would satisfy a bare "is anything attached" check while proving
  --- nothing -- attached to the buffer that was already open.
  ---@param before string the id before the replacement
  ---@param old_client integer
  local function assert_followed(before, old_client)
    wait_for('the binding to follow the new container', function()
      return config.load(FIXTURE).container.id ~= before
    end)

    wait_for('the old client to go and a new one to take over', function()
      local clients = vim.lsp.get_clients({ name = 'ty' })
      return #clients == 1 and clients[1].id ~= old_client
    end)

    assert.is_true(
      vim.lsp.buf_is_attached(main_buf, ty_client().id),
      'the new client did not attach to the buffer that was already open'
    )

    -- Neovim drops a client's diagnostics when it stops, so with only the new
    -- client left, whatever is on the buffer was published from the new
    -- container. (Namespace filtering is not usable here: ty answers pull
    -- diagnostics, whose namespace is not the client's push one.)
    wait_for('diagnostics from the new container', function()
      return #vim.diagnostic.get(main_buf) > 0
    end)
  end

  it('re-binds and re-attaches on its own when the container is replaced', function()
    ensure_attached()
    local old_client = ty_client().id
    assert.is_true(require('rift.session').watching(), 'nothing is watching the container')

    -- No `:RiftConnect`: the tooling container keeps the old container's
    -- network namespace alive, so the server never exits and would not have
    -- said anything.
    local before = replace_container()

    assert_followed(before, old_client)
    assert.is_true(require('rift.session').watching(), 'the new container is not watched')
  end)

  it('re-binds and re-attaches on :RiftConnect when nothing is watching', function()
    ensure_attached()
    local old_client = ty_client().id
    require('rift.session').unwatch()
    assert.is_false(require('rift.session').watching())

    local before = replace_container()
    vim.cmd('RiftConnect')

    assert_followed(before, old_client)
  end)

  it('never writes into the app container', function()
    ensure_attached()

    local diff = sh('docker', 'diff', CONTAINER)
    assert.is_nil(diff:match('/opt/rift'), 'rift wrote into the container: ' .. diff)
    assert.is_nil(diff:match('/tmp/%.rift'), 'rift wrote into the container: ' .. diff)
  end)

  --- A module installed into the running container, which the image does not
  --- have. The fixture container keeps its writable layer between runs, so
  --- both ends remove it.
  local PROBE = FIXTURE .. '/app/snapshot_probe.py'

  local function remove_six()
    sh('docker', 'exec', CONTAINER, 'pip', 'uninstall', '-y', 'six')
  end

  ---@return string[] ids of the fixture's snapshot images
  local function snapshot_images()
    local stdout = sh(
      'docker',
      'image',
      'ls',
      '--no-trunc',
      '--filter',
      'label=rift.snapshot=true',
      '--filter',
      'label=rift.project=' .. FIXTURE,
      '--format',
      '{{.ID}}'
    )
    return vim.split(stdout, '\n', { plain = true, trimempty = true })
  end

  --- The probe's diagnostics: the planted undefined name is what proves the
  --- server has answered for this buffer, `six` is what is being asked about.
  ---@param buf integer
  ---@return boolean answered
  ---@return string[] unresolved
  local function probe_diagnostics(buf)
    local answered, unresolved = false, {}
    for _, d in ipairs(vim.diagnostic.get(buf)) do
      if d.message:match('undefined_probe') then
        answered = true
      elseif d.message:lower():match('cannot resolve') then
        unresolved[#unresolved + 1] = d.message
      end
    end
    return answered, unresolved
  end

  it('sees a package installed after the container started once it is snapshotted', function()
    ensure_attached()
    remove_six()
    local _, code = sh('docker', 'exec', CONTAINER, 'pip', 'install', '--no-cache-dir', 'six')
    assert.equals(0, code, 'could not install six into the app container')
    vim.fn.writefile({ 'import six', '', 'undefined_probe', '' }, PROBE)

    vim.cmd('edit ' .. vim.fn.fnameescape(PROBE))
    local buf = vim.api.nvim_get_current_buf()
    local old_client = ty_client().id
    wait_for('ty to report `six` as unresolved', function()
      local answered, unresolved = probe_diagnostics(buf)
      return answered and #unresolved > 0
    end)
    assert.same({}, snapshot_images())

    vim.cmd('RiftSnapshot')
    wait_for('a new ty client on the snapshot', function()
      local client = ty_client()
      return client ~= nil and client.id ~= old_client and vim.lsp.buf_is_attached(buf, client.id)
    end)
    wait_for('ty to answer for the probe again', function()
      return (probe_diagnostics(buf))
    end)

    local _, unresolved = probe_diagnostics(buf)
    assert.same({}, unresolved, '`six` is still unresolved on the snapshot')
    assert.equals(1, #snapshot_images())
    assert.equals(
      (config.load(FIXTURE).container or {}).image,
      sh('docker', 'inspect', '--format', '{{.Image}}', CONTAINER),
      'the snapshot must never be recorded as the container image'
    )

    vim.api.nvim_buf_delete(buf, { force = true })
    vim.fn.delete(PROBE)
    remove_six()
  end)

  it('removes the snapshot images on :RiftCleanup', function()
    ensure_attached()
    vim.cmd('RiftSnapshot')
    wait_for('the snapshot image', function()
      return #snapshot_images() == 1
    end)
    wait_for('the snapshot to finish', function()
      return not require('rift.session').busy()
    end)

    local confirm = vim.fn.confirm
    vim.fn.confirm = function()
      return 1
    end
    vim.cmd('RiftCleanup')
    vim.fn.confirm = confirm

    wait_for('the cleanup to finish', function()
      return not require('rift.session').busy() and #snapshot_images() == 0
    end)
  end)

  after_each(function()
    vim.fn.delete(PROBE)
    -- Leave no fetched dependency buffers behind: they are filetype python and
    -- would take part in the next test's attach.
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(buf):match('site%-packages') then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
  end)
end)
