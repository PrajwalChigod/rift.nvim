--- End-to-end for a server the user's config enables after rift connected.
---
--- The shape this is about: a config that enables its servers on their first
--- `FileType`, with Neovim started on no file. rift connects at startup, sees
--- nothing enabled, and runs its default (`ty`). Opening a Python file then
--- fires the user's `vim.lsp.enable('pyright')`, and rift has to follow it:
--- stop `ty`, run `pyright` in the container, and leave no `ty` behind.
---
--- Unit tests cover the pieces; this one exists for the race between them.
--- Neovim queues each start of an enabled server with `vim.schedule`, from
--- the same `FileType` that ran the user's callback, so a `ty` that rift is
--- about to stop is still starting when the switch begins.
---
--- Separate file, so it gets its own Neovim and its own session. Requires
--- `tests/integration/setup.sh` to have run. Skipped unless `RIFT_INTEGRATION`
--- is set; `make test-integration` sets it.
local config = require('rift.config')

local CONTAINER = os.getenv('RIFT_IT_CONTAINER') or 'rift-it-app'

--- Pinned for the same reason the pyright suite pins it.
local PYRIGHT_VERSION = '1.1.414'

local TIMEOUT = 120000

local enabled = os.getenv('RIFT_INTEGRATION')
if not enabled or enabled == '' then
  describe('rift integration (late enable)', function()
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
local function sh(...)
  local result = vim.system({ ... }, { text = true }):wait()
  return vim.trim(result.stdout or '')
end

--- Poll `fn` until true, or fail naming what never happened. Docker is
--- always called outside the predicate.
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

--- This session's tooling containers for the fixture, by name.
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

--- Every client of `name`, the ones still starting included: a start that
--- has not finished `initialize` is hidden from the default query.
---@param name string
---@return table[]
local function clients(name)
  return vim.lsp.get_clients({ name = name, _uninitialized = true })
end

local app_running =
  sh('docker', 'ps', '--filter', 'name=^' .. CONTAINER .. '$', '--format', '{{.Names}}')
if app_running ~= CONTAINER then
  describe('rift integration (late enable)', function()
    it('needs the fixture container', function()
      error(
        string.format('`%s` is not running -- run tests/integration/setup.sh first', CONTAINER),
        0
      )
    end)
  end)
  return
end

describe('rift integration (late enable)', function()
  local augroup
  local cwd = vim.fn.getcwd()

  after_each(function()
    pcall(vim.cmd, 'RiftDisconnect')
    vim.cmd('cd ' .. vim.fn.fnameescape(cwd))
    pcall(vim.lsp.enable, 'pyright', false)
    if augroup then
      pcall(vim.api.nvim_del_augroup_by_id, augroup)
    end
    vim.cmd('silent! %bwipeout!')
  end)

  it('switches python from ty to pyright when the config enables it after the connect', function()
    -- No `servers` entry: an explicit one always wins, which is not the case
    -- under test. Only the version is pinned, so CI does not depend on the
    -- registry's latest.
    assert.is_true(
      config.save(FIXTURE, {
        version = 1,
        adapters = { lsp = { overrides = { pyright = { version = PYRIGHT_VERSION } } } },
      }),
      'could not write the fixture .rift.json'
    )

    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')
    -- Started in the project, on no file: nothing has fired a FileType.
    vim.cmd('cd ' .. vim.fn.fnameescape(FIXTURE))
    assert.equals(FIXTURE, config.root(), 'the fixture must be its own project root')

    -- The user's config: a server registered and enabled on its first
    -- FileType, not before.
    vim.lsp.config('pyright', {
      cmd = { 'pyright-langserver', '--stdio' },
      filetypes = { 'python' },
      root_markers = { 'pyproject.toml' },
    })
    augroup = vim.api.nvim_create_augroup('rift_late_enable_spec', { clear = true })
    vim.api.nvim_create_autocmd('FileType', {
      group = augroup,
      pattern = 'python',
      callback = function()
        vim.lsp.enable('pyright')
      end,
    })

    -- The startup connect, on no file: nothing is enabled yet.
    vim.cmd('RiftInit ' .. CONTAINER)
    local session = require('rift.session')
    wait_for('the connect to finish', function()
      return session.current() ~= nil and not session.busy()
    end)
    assert.is_false(vim.lsp.is_enabled('pyright'), 'the config enabled pyright too early')
    assert.same({}, clients('pyright'))

    -- The first Python file: ty starts for it, and the user's callback
    -- enables pyright.
    vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
    local buf = vim.api.nvim_get_current_buf()
    assert.equals('python', vim.bo[buf].filetype)

    -- Started, not just attached: Neovim attaches a client to the buffer the
    -- moment it spawns the process, before `initialize` has returned and long
    -- before Docker has created the container. Counting containers on that
    -- signal is a race that a slow runner loses.
    wait_for('pyright to start, in the container', function()
      local c = clients('pyright')[1]
      return c ~= nil
        and c.initialized
        and vim.lsp.buf_is_attached(buf, c.id)
        and c.config.cmd[1] == 'docker'
    end)
    wait_for('the switch to finish', function()
      return not session.busy()
    end)

    -- ty is gone: no client, starting or running, and no container.
    wait_for('ty to be gone', function()
      for _, c in ipairs(clients('ty')) do
        if not c:is_stopped() then
          return false
        end
      end
      return true
    end)

    --- This session's tooling containers whose name has `needle` in it.
    ---@param needle string
    ---@return string[]
    local function containers_of(needle)
      return vim.tbl_filter(function(n)
        return n:find('-' .. needle .. '-', 1, true) ~= nil
      end, tooling_containers())
    end
    wait_for('the pyright container to be up', function()
      return #containers_of('pyright') == 1
    end)
    wait_for('the ty container to be gone', function()
      return #containers_of('ty') == 0
    end)

    -- And it stays that way: the switch is over, nothing is starting.
    breathe(1000)
    local names = tooling_containers()
    assert.equals(
      1,
      #containers_of('pyright'),
      'expected one pyright container: ' .. vim.inspect(names)
    )
    assert.same({}, containers_of('ty'), 'ty left a container behind: ' .. vim.inspect(names))
    assert.same(
      {},
      vim.tbl_filter(function(c)
        return not c:is_stopped()
      end, clients('ty'))
    )

    -- The user's own choice, not rift's, is what is enabled.
    assert.is_true(vim.lsp.is_enabled('pyright'))
    assert.is_false(vim.lsp.is_enabled('ty'))
  end)
end)
