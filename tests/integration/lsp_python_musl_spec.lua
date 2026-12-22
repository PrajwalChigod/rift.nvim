--- End-to-end for a musl Python image without libstdc++, as
--- `python:*-alpine` ships.
---
--- rift's musl Node loads libgcc_s and libstdc++ from the image. Before
--- 0.1.15 pyright, basedpyright and ts_ls exited 127 three times there and
--- rift gave up without saying why; 0.1.15 refused the server with the
--- package to add. Since 0.2.0 (RIFT-52) rift runs Node once in a probe and,
--- when it cannot run, serves the server on its glibc Node through its own
--- runtime instead. The refusal stays for when that runtime cannot be had,
--- covered by the unit tests. `ty` is a static binary and attaches either
--- way.
---
--- Requires `tests/integration/setup.sh` to have run. Skipped unless
--- `RIFT_INTEGRATION` is set; `make test-integration` sets it.
local config = require('rift.config')

local CONTAINER = os.getenv('RIFT_IT_PY_MUSL_CONTAINER') or 'rift-it-py-musl'

--- Node's musl build and ty's on a cold cache, then a probe of each.
local TIMEOUT = 360000

local enabled = os.getenv('RIFT_INTEGRATION')
if not enabled or enabled == '' then
  describe('rift integration (python, musl image)', function()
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
  return vim.fs.dirname(this) .. '/pymuslfixture'
end

local FIXTURE = fixture_dir()
local MAIN = FIXTURE .. '/main.py'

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

---@return table? client
local function ty()
  return vim.lsp.get_clients({ name = 'ty' })[1]
end

local running =
  sh('docker', 'ps', '--filter', 'name=^' .. CONTAINER .. '$', '--format', '{{.Names}}')
if running ~= CONTAINER then
  describe('rift integration (python, musl image)', function()
    it('needs the fixture container', function()
      error(
        string.format('`%s` is not running -- run tests/integration/setup.sh first', CONTAINER),
        0
      )
    end)
  end)
  return
end

describe('rift integration (python, musl image)', function()
  local main_buf
  --- What rift reported at ERROR level while binding, captured instead of
  --- rendered: a multi-line error puts headless Neovim on the hit-enter
  --- prompt.
  local errors

  --- Both servers named, so one connect asks the image about each: pyright
  --- on rift's Node, ty on nothing of the image's.
  local function connect()
    if errors then
      return
    end

    assert.is_true(
      config.save(FIXTURE, {
        version = 1,
        adapters = { lsp = { servers = { python = { 'ty', 'pyright' } } } },
      }),
      'could not write the fixture .rift.json'
    )

    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')

    vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
    main_buf = vim.api.nvim_get_current_buf()
    assert.equals('python', vim.bo[main_buf].filetype)
    assert.equals(FIXTURE, config.root(), 'the fixture must be its own project root')

    local log = require('rift.log')
    local original = log.error
    errors = {}
    log.error = function(msg)
      errors[#errors + 1] = msg
    end
    local ok, err = pcall(vim.cmd, 'RiftInit ' .. CONTAINER)
    -- The command runs in the background: the errors arrive once it is done.
    vim.wait(TIMEOUT, function()
      return not require('rift.session').busy()
    end, 50)
    log.error = original
    assert.is_true(ok, tostring(err))
  end

  before_each(connect)

  it("serves pyright on rift's glibc Node through rift's runtime, with no error", function()
    assert.same({}, errors)
    wait_for('the pyright client to attach', function()
      return vim.lsp.get_clients({ name = 'pyright' })[1] ~= nil
    end)
    local client = vim.lsp.get_clients({ name = 'pyright' })[1]
    assert.is_true(vim.lsp.buf_is_attached(main_buf, client.id), 'pyright is not on the buffer')
    local cmd = client.config.cmd
    assert.equals('/opt/rift-rt/node', cmd[vim.fn.index(cmd, '--entrypoint') + 2])
    assert.is_true(vim.tbl_contains(cmd, '/opt/rift-rt/execpath.js'), vim.inspect(cmd))
  end)

  it('reports the planted error through pyright too', function()
    local function planted()
      for _, d in ipairs(vim.diagnostic.get(main_buf)) do
        if d.lnum == 5 and (d.source or ''):lower():match('pyright') then
          return true
        end
      end
      return false
    end
    -- pyright registers pull diagnostics twice while it starts. When its
    -- answer to the first pull lands after the second registration, Neovim
    -- (0.12) keeps the answer's result id but shows nothing, and every later
    -- pull is answered "unchanged": the file shows no pyright error until it
    -- changes. Seen on amd64 and arm64 runners 2026-12-22, through rift and
    -- not because of it; a change to the buffer makes pyright answer in full.
    vim.wait(60000, planted, 200)
    if not planted() then
      local line = vim.api.nvim_buf_get_lines(main_buf, 0, 1, false)[1]
      vim.api.nvim_buf_set_lines(main_buf, 0, 1, false, { line .. ' ' })
      vim.api.nvim_buf_set_lines(main_buf, 0, 1, false, { line })
      vim.bo[main_buf].modified = false
    end
    local ok, err = pcall(wait_for, 'a pyright diagnostic on the planted line', planted)
    if not ok then
      -- What the server said, so a failure on CI can be read without a rerun.
      local lines = vim.fn.readfile(vim.lsp.log.get_filename())
      local said = vim.tbl_filter(function(l)
        return l:find('stderr', 1, true) ~= nil or l:find('pyright', 1, true) ~= nil
      end, vim.list_slice(lines, math.max(1, #lines - 400)))
      local diags = vim.tbl_map(function(d)
        return string.format('%s:%d %s', tostring(d.source), d.lnum, d.message:sub(1, 60))
      end, vim.diagnostic.get(main_buf))
      error(
        string.format(
          '%s\ndiagnostics: %s\nlsp.log:\n%s',
          tostring(err),
          vim.inspect(diags),
          table.concat(vim.list_slice(said, math.max(1, #said - 40)), '\n')
        ),
        0
      )
    end
  end)

  it('still attaches ty, which needs nothing from the image', function()
    wait_for('the ty client to attach', function()
      return ty() ~= nil
    end)

    assert.is_true(vim.lsp.buf_is_attached(main_buf, ty().id), 'ty is not on the buffer')
    assert.equals('docker', ty().config.cmd[1], 'ty is not running through docker')
  end)

  it('reports the planted error through ty', function()
    wait_for('a diagnostic on the planted line', function()
      for _, d in ipairs(vim.diagnostic.get(main_buf)) do
        if d.lnum == 5 then
          return true
        end
      end
      return false
    end)
  end)

  it('says so in :checkhealth rift.lsp, with the package as the alternative', function()
    -- The report opens a buffer of its own, and `config.root()` falls back
    -- to the cwd from there: without this it reports rift's own checkout.
    local cwd = vim.fn.getcwd()
    vim.cmd('cd ' .. vim.fn.fnameescape(FIXTURE))
    vim.cmd('checkhealth rift.lsp')
    -- Neovim 0.13 runs the checks as a task and fills the buffer after the
    -- command returns; the filetype is set once the report is complete.
    local buf = vim.api.nvim_get_current_buf()
    wait_for('the health report', function()
      return vim.bo[buf].filetype == 'checkhealth'
    end)
    local report = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
    vim.cmd('bwipeout! ' .. buf)
    vim.cmd('cd ' .. vim.fn.fnameescape(cwd))
    vim.cmd('buffer ' .. main_buf)

    assert.is_truthy(
      report:find("through rift's own runtime", 1, true),
      'no runtime line in the report:\n' .. report
    )
    assert.is_truthy(
      report:find('apk add --no-cache libstdc++', 1, true),
      'no libstdc++ advice in the report:\n' .. report
    )
  end)

  it('takes the containers down on :RiftDisconnect', function()
    vim.cmd('RiftDisconnect')
    wait_for('the tooling containers to go', function()
      return not require('rift.session').busy() and #tooling_containers() == 0
    end)
  end)
end)
