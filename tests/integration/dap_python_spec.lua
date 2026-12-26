--- Debugging Python end to end: nvim-dap, debugpy in a container of its own,
--- breakpoints in project files and frames in the image's packages.
---
--- Requires `tests/integration/setup.sh` to have run, and nvim-dap at
--- `$NVIM_DAP_DIR`.
local config = require('rift.config')

local CONTAINER = os.getenv('RIFT_IT_CONTAINER') or 'rift-it-app'
--- Both pinned so CI does not break when a new one ships. Bump deliberately.
local TY_VERSION = '0.0.79'
local DEBUGPY_VERSION = '1.8.23'
local TIMEOUT = 60000

local enabled = os.getenv('RIFT_INTEGRATION')
if not enabled or enabled == '' or not pcall(require, 'dap') then
  describe('rift integration (debugpy)', function()
    pending('set RIFT_INTEGRATION=1 and NVIM_DAP_DIR first', function() end)
  end)
  return
end

local dap = require('dap')
local here = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p'))
local FIXTURE = here .. '/fixture'
local MAIN = FIXTURE .. '/app/main.py'
local TARGET = FIXTURE .. '/app/debug_target.py'

local function wait_for(what, fn)
  assert(vim.wait(TIMEOUT, fn, 100), 'timed out waiting for ' .. what)
end

--- Debug containers of this Neovim still running.
local function debug_containers()
  local r = vim
    .system({
      'docker',
      'ps',
      '-q',
      '--filter',
      'label=rift.kind=dap',
      '--filter',
      'label=rift.session=' .. require('rift.run').session_label(),
    }, { text = true })
    :wait()
  return vim.split(r.stdout, '\n', { trimempty = true })
end

local function wait_gone()
  for _ = 1, 40 do
    if #debug_containers() == 0 then
      return
    end
    vim.wait(250)
  end
  error('the debug container is still running')
end

describe('rift integration (debugpy)', function()
  local stopped, output, bound

  --- The stack at the next stop, as debugpy reports it.
  local function next_stop(act)
    stopped = nil
    act()
    wait_for('a stop', function()
      return stopped ~= nil
    end)
    local frames
    dap.session():request('stackTrace', { threadId = stopped.threadId }, function(err, r)
      frames = r and r.stackFrames or { error = err }
    end)
    wait_for('the stack', function()
      return frames ~= nil
    end)
    return frames
  end

  local function break_at(file, needle)
    vim.cmd.edit(file)
    vim.fn.cursor(1, 1)
    assert.is_true(vim.fn.search('\\V' .. needle) > 0)
    dap.set_breakpoint()
    return vim.fn.line('.')
  end

  --- Bind the project. Once: the tests share the binding and run in order.
  local function bind()
    assert(config.save(FIXTURE, {
      version = 1,
      adapters = {
        lsp = { overrides = { ty = { version = TY_VERSION } } },
        dap = { overrides = { debugpy = { version = DEBUGPY_VERSION } } },
      },
    }))
    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')
    -- It registers what opens a frame's source.
    vim.cmd('runtime plugin/dap.lua')
    vim.cmd.edit(MAIN)
    vim.cmd('RiftInit ' .. CONTAINER)
    wait_for('the binding', function()
      return require('rift.session').current() ~= nil and not require('rift.session').busy()
    end)
    dap.listeners.after.event_stopped.rift_spec = function(_, body)
      stopped = body
    end
    dap.listeners.after.event_output.rift_spec = function(_, body)
      output = output .. body.output
    end
  end

  before_each(function()
    output = ''
    dap.clear_breakpoints()
    if not bound then
      bound = true
      bind()
    end
  end)

  it('stops in a project file and opens a frame that is only in the image', function()
    local line = break_at(MAIN, 'response = requests.get(url)')
    local frames = next_stop(function()
      dap.run({
        type = 'python',
        request = 'launch',
        name = 'spec',
        program = TARGET,
        env = { PYTHONPATH = FIXTURE },
        cwd = FIXTURE,
        justMyCode = false,
      })
    end)
    assert.equals(MAIN, frames[1].source.path)
    assert.equals(line, frames[1].line)

    frames = next_stop(dap.step_into)
    assert.is_truthy(frames[1].source.path:find('site%-packages/requests/api%.py$'))
    wait_for('nvim-dap to show the frame', function()
      return vim.api.nvim_buf_get_name(0):find('requests/api%.py$') ~= nil
        and vim.fn.line('.') == frames[1].line
    end)

    dap.continue()
    wait_for('the end of the session', function()
      return dap.session() == nil
    end)
    assert.is_truthy(output:find('done', 1, true))
    wait_gone()
  end)

  it('leaves a program outside the project to the host', function()
    dap.adapters.python = { type = 'executable', command = 'false' }
    vim.cmd.edit(MAIN)
    dap.run({ type = 'python', request = 'launch', name = 'outside', program = '/tmp/x.py' })
    vim.wait(1500)
    assert.same({}, debug_containers())
    dap.adapters.python = nil
  end)

  it('ends the session on :RiftDisconnect', function()
    break_at(MAIN, 'response = requests.get(url)')
    next_stop(function()
      dap.run({
        type = 'python',
        request = 'launch',
        name = 'disconnect',
        program = TARGET,
        env = { PYTHONPATH = FIXTURE },
      })
    end)
    assert.equals(1, #debug_containers())
    vim.cmd('RiftDisconnect')
    wait_for('the session to end', function()
      return dap.session() == nil and require('rift.session').current() == nil
    end)
    wait_gone()
  end)

  it('leaves the checkout as it was', function()
    config.remove(FIXTURE)
    assert.equals(0, #vim.fn.glob(FIXTURE .. '/**/__pycache__', true, true))
  end)
end)
