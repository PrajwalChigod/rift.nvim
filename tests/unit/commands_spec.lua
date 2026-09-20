local config = require('rift.config')
local docker = require('rift.docker')
local guard = require('rift.lsp.guard')
local rift = require('rift')
local session = require('rift.session')
local H = require('tests.helpers')

local IMAGE = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'

local scratch = H.scratch

describe('rift commands', function()
  -- The test runner starts Neovim with `--noplugin`, so load the plugin file
  -- the way an ordinary startup would.
  before_each(function()
    vim.cmd('runtime plugin/rift.lua')
  end)

  it('registers the six verbs without any module being loaded first', function()
    local commands = vim.api.nvim_get_commands({})
    assert.is_truthy(commands.RiftInit)
    assert.is_truthy(commands.RiftConnect)
    assert.is_truthy(commands.RiftDisconnect)
    assert.is_truthy(commands.RiftUpdate)
    assert.is_truthy(commands.RiftCleanup)
    assert.is_truthy(commands.RiftSnapshot)
  end)

  it('takes an optional argument on :RiftInit and :RiftUpdate only', function()
    local commands = vim.api.nvim_get_commands({})
    assert.equals('?', commands.RiftInit.nargs)
    assert.equals('?', commands.RiftUpdate.nargs)
    assert.is_false(commands.RiftInit.bang)
    assert.is_false(commands.RiftUpdate.bang)
    -- Cleanup is its own verb, not a bang on disconnect that is easy to miss.
    assert.is_false(commands.RiftDisconnect.bang)
    assert.is_false(commands.RiftCleanup.bang)
    assert.equals('0', commands.RiftSnapshot.nargs)
    assert.is_false(commands.RiftSnapshot.bang)
  end)

  describe(':RiftSnapshot', function()
    local originals = {}

    before_each(function()
      originals = {
        enqueue = session.enqueue,
        snapshot = session.snapshot,
        config_root = config.root,
      }
    end)

    after_each(function()
      session.enqueue = originals.enqueue
      session.snapshot = originals.snapshot
      config.root = originals.config_root
    end)

    it('goes through the queue', function()
      local queued, called = 0, {}
      session.enqueue = function(_, fn)
        queued = queued + 1
        fn()
      end
      session.snapshot = function(root)
        called[#called + 1] = root
      end
      config.root = function()
        return '/p'
      end

      vim.cmd('RiftSnapshot')

      assert.equals(1, queued)
      assert.same({ '/p' }, called)
    end)
  end)

  describe(':RiftUpdate', function()
    local originals = {}

    before_each(function()
      originals = {
        enqueue = session.enqueue,
        update = session.update,
        manageable_servers = session.manageable_servers,
        config_root = config.root,
        config_load = config.load,
      }
    end)

    after_each(function()
      session.enqueue = originals.enqueue
      session.update = originals.update
      session.manageable_servers = originals.manageable_servers
      config.root = originals.config_root
      config.load = originals.config_load
    end)

    it('goes through the queue, with the server it was given', function()
      local queued, called = 0, nil
      session.enqueue = function(_, fn)
        queued = queued + 1
        fn()
      end
      session.update = function(name, root)
        called = { name = name, root = root }
      end
      config.root = function()
        return '/p'
      end

      vim.cmd('RiftUpdate ty')

      assert.equals(1, queued)
      assert.same({ name = 'ty', root = '/p' }, called)

      vim.cmd('RiftUpdate')
      assert.same({ name = nil, root = '/p' }, called)
    end)

    it('completes the servers the project would attach', function()
      config.root = function()
        return '/p'
      end
      config.load = function()
        return H.cfg()
      end
      session.manageable_servers = function()
        return { 'ruff', 'ty' }
      end

      -- The command's `complete` is a one-line forward to this.
      assert.is_function(vim.api.nvim_get_commands({}).RiftUpdate.complete)
      assert.same({ 'ruff', 'ty' }, session.complete_servers(''))
      assert.same({ 'ruff' }, session.complete_servers('r'))
    end)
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
  local docker_calls, connects, notifications
  --- What `session.manageable_servers` names for the hold.
  local servers

  local function bound()
    config.save(root, {
      version = 1,
      container = { name = 'myapp-app-1', id = 'aaa111', image = IMAGE },
    })
  end

  local function notified(needle)
    return vim.tbl_filter(function(n)
      return n.msg:find(needle, 1, true) ~= nil
    end, notifications)
  end

  before_each(function()
    root = scratch()
    docker_calls, connects, notifications = {}, {}, {}
    servers = {}

    originals = {
      docker_run = docker.run,
      docker_exec = docker.exec,
      config_root = config.root,
      connect = session.connect,
      manageable_servers = session.manageable_servers,
      options = rift.options,
      notify = vim.notify,
    }

    session.manageable_servers = function()
      return servers
    end
    vim.notify = function(msg, level)
      notifications[#notifications + 1] = { msg = msg, level = level }
    end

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
    session.manageable_servers = originals.manageable_servers
    rift.options = originals.options
    vim.notify = originals.notify
    guard.reset()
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

  describe('the startup hold', function()
    local HELD = 'rift_setup_spec_held'

    local function released()
      return vim.wait(500, function()
        return not guard.holding(HELD)
      end, 10)
    end

    it('holds from setup until connect, then releases what rift did not attach', function()
      bound()
      servers = { HELD }
      local held_at_connect
      session.connect = function(target)
        held_at_connect = guard.holding(HELD)
        connects[#connects + 1] = target
        return true
      end

      rift.setup({})
      assert.is_true(guard.holding(HELD), 'the hold must be in place before VimEnter')
      settle()

      assert.is_true(held_at_connect)
      assert.is_true(released())
    end)

    it('releases when connecting fails outright, and says why', function()
      bound()
      servers = { HELD }
      session.connect = function(target)
        connects[#connects + 1] = target
        error('the daemon went away')
      end

      rift.setup({})
      settle()

      assert.is_true(released())
      assert.equals(1, #notified('the daemon went away'))
    end)

    it('releases after hold_timeout without a connect, and names what it started', function()
      bound()
      local quiet = 'rift_setup_spec_not_enabled'
      servers = { HELD, quiet }
      -- Only HELD is enabled in this Neovim; the hold covers both.
      local is_enabled = vim.lsp.is_enabled
      vim.lsp.is_enabled = function(name)
        return name == HELD
      end

      -- VimEnter is never fired, so connect never runs.
      rift.setup({ hold_timeout = 30 })
      local held = guard.holding(HELD)
      local was_released = released()
      vim.lsp.is_enabled = is_enabled

      assert.is_true(held)
      assert.is_true(was_released)
      assert.is_false(guard.holding(quiet))
      assert.equals(1, #notified('not connected after 0.03s; starting your own ' .. HELD .. ' '))
      assert.same({}, notified(quiet))
      assert.same({}, connects)
    end)

    it('holds until connect however long it takes when hold_timeout is 0', function()
      bound()
      servers = { HELD }

      rift.setup({ hold_timeout = 0 })
      vim.wait(100)

      assert.is_true(guard.holding(HELD))
    end)

    it('holds nothing in a project that is not bound', function()
      servers = { HELD }

      rift.setup({})

      assert.is_false(guard.holding(HELD))
    end)
  end)
end)
