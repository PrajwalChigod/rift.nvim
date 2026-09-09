local config = require('rift.config')
local docker = require('rift.docker')
local rift = require('rift')
local session = require('rift.session')

local IMAGE = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'

local function scratch()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, 'p')
  return dir
end

describe('rift commands', function()
  -- The test runner starts Neovim with `--noplugin`, so load the plugin file
  -- the way an ordinary startup would.
  before_each(function()
    vim.cmd('runtime plugin/rift.lua')
  end)

  it('registers the three verbs without any module being loaded first', function()
    local commands = vim.api.nvim_get_commands({})
    assert.is_truthy(commands.RiftInit)
    assert.is_truthy(commands.RiftConnect)
    assert.is_truthy(commands.RiftDisconnect)
  end)

  it('takes an optional container name on :RiftInit only', function()
    local commands = vim.api.nvim_get_commands({})
    assert.equals('?', commands.RiftInit.nargs)
    assert.is_false(commands.RiftInit.bang)
    assert.is_true(commands.RiftDisconnect.bang)
  end)

  it('runs nothing on quit: closing stdin is what stops the containers', function()
    -- Anything here would only slow `:qa` down, and the tooling containers
    -- are already gone by the time it could run.
    local leave = vim.api.nvim_get_autocmds({ event = 'VimLeavePre' })
    for _, au in ipairs(leave) do
      assert.is_not.equals('rift', au.group_name)
    end
  end)
end)

describe('rift.setup()', function()
  local root
  local originals = {}
  local docker_calls, connects

  before_each(function()
    root = scratch()
    docker_calls, connects = {}, {}

    originals = {
      docker_run = docker.run,
      docker_exec = docker.exec,
      config_root = config.root,
      connect = session.connect,
      options = rift.options,
    }

    docker.run = function(_, args)
      docker_calls[#docker_calls + 1] = args
      return '', 0, ''
    end
    docker.exec = function(argv)
      docker_calls[#docker_calls + 1] = argv
      return '', 0, ''
    end
    config.root = function()
      return root
    end
    session.connect = function(target)
      connects[#connects + 1] = target
      return true
    end
  end)

  after_each(function()
    docker.run = originals.docker_run
    docker.exec = originals.docker_exec
    config.root = originals.config_root
    session.connect = originals.connect
    rift.options = originals.options
    pcall(vim.api.nvim_del_augroup_by_name, 'rift')
    vim.fn.delete(root, 'rf')
  end)

  --- `setup()` schedules the connect; let it run.
  ---
  --- Tests run before `VimEnter` in the busted runner, so `setup()` takes
  --- the autocmd path and the event has to be fired by hand. A `setup()`
  --- called after startup (a lazy loader) runs the same function directly.
  local function settle()
    if vim.v.vim_did_enter == 0 then
      pcall(vim.api.nvim_exec_autocmds, 'VimEnter', { group = 'rift' })
    end
    vim.wait(200, function()
      return #connects > 0
    end, 10)
  end

  it('connects when the project is already bound', function()
    config.save(root, {
      version = 1,
      container = { name = 'myapp-app-1', id = 'aaa111', image = IMAGE },
    })

    rift.setup({})
    settle()

    assert.same({ root }, connects)
  end)

  it('costs nothing in a project that has no .rift.json', function()
    rift.setup({})
    settle()

    assert.same({}, connects)
    assert.same({}, docker_calls)
  end)

  it('does not connect when .rift.json exists but names no container', function()
    config.save(root, { version = 1, languages = { enabled = { 'python' } } })

    rift.setup({})
    settle()

    assert.same({}, connects)
    assert.same({}, docker_calls)
  end)

  it('honours auto_connect = false', function()
    config.save(root, {
      version = 1,
      container = { name = 'myapp-app-1', id = 'aaa111', image = IMAGE },
    })

    rift.setup({ auto_connect = false })
    settle()

    assert.same({}, connects)
  end)
end)
