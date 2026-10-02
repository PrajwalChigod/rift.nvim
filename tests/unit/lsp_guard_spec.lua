--- The guard against Neovim's real `vim.lsp.config`: what it has to survive
--- is how Neovim's own writes behave, and a stub would only restate the
--- guard's assumptions. A config entry cannot be removed once set, so every
--- test registers under a name of its own.
local guard = require('rift.lsp.guard')

local RIFT_CMD = { 'docker', 'run', '--rm', '-i', 'rift' }
local HOST_CMD = { 'ty', 'server' }

local counter = 0

---@return string
local function fresh_name()
  counter = counter + 1
  return 'rift_guard_spec_' .. counter
end

describe('rift.lsp.guard', function()
  local neovims

  local neovims_enable

  before_each(function()
    neovims = getmetatable(vim.lsp.config).__newindex
    neovims_enable = vim.lsp.enable
  end)

  after_each(function()
    guard.reset()
    assert.equals(neovims, getmetatable(vim.lsp.config).__newindex, 'the handler was not restored')
    assert.equals(neovims_enable, vim.lsp.enable, 'vim.lsp.enable was not restored')
  end)

  it("registers rift's config and guards it", function()
    local name = fresh_name()

    guard.apply(name, { cmd = RIFT_CMD, settings = { a = 1 } })

    assert.same(RIFT_CMD, vim.lsp.config[name].cmd)
    assert.same({ a = 1 }, vim.lsp.config[name].settings)
    assert.is_true(guard.guards(name))
    assert.equals('installed', guard.status())
  end)

  it("keeps rift's cmd over a later assignment, with the settings it brought", function()
    local name = fresh_name()
    guard.apply(name, { cmd = RIFT_CMD })

    vim.lsp.config[name] = { cmd = HOST_CMD, settings = { ty = { x = 1 } } }

    assert.same(RIFT_CMD, vim.lsp.config[name].cmd)
    assert.same({ ty = { x = 1 } }, vim.lsp.config[name].settings)
    assert.equals(1, guard.overridden(name))
  end)

  it("keeps rift's cmd over a later call that passes one", function()
    local name = fresh_name()
    guard.apply(name, { cmd = RIFT_CMD })

    vim.lsp.config(name, { cmd = HOST_CMD })

    assert.same(RIFT_CMD, vim.lsp.config[name].cmd)
    assert.equals(1, guard.overridden(name))
  end)

  it("keeps rift's root_dir function over a later write that brings a string", function()
    local name = fresh_name()
    -- adapters.config's root_dir declines files outside the project; a
    -- user's string would serve every buffer of the filetype again.
    local function root_dir(_, on_dir)
      on_dir('/proj')
    end
    guard.apply(name, { cmd = RIFT_CMD, root_dir = root_dir })

    vim.lsp.config(name, { root_dir = '/x' })

    assert.equals(root_dir, vim.lsp.config[name].root_dir)
    assert.same(RIFT_CMD, vim.lsp.config[name].cmd)
  end)

  describe('hand_back', function()
    -- A filetype no buffer has, so enabling a server here starts nothing.
    local NO_FT = { 'rift_guard_spec_none' }

    after_each(function()
      for _, name in ipairs(vim.tbl_keys(vim.lsp._enabled_configs)) do
        if name:match('^rift_guard_spec_') then
          vim.lsp.enable(name, false)
        end
      end
    end)

    it('enables again a server the user had enabled before rift took it', function()
      local name = fresh_name()
      vim.lsp.config[name] = { cmd = HOST_CMD, filetypes = NO_FT }
      vim.lsp.enable(name)

      guard.apply(name, { cmd = RIFT_CMD, filetypes = NO_FT })
      guard.enable(name, false)
      guard.clear(name)
      assert.is_false(vim.lsp.is_enabled(name))

      assert.same({ name }, guard.hand_back({ name }))
      assert.is_true(vim.lsp.is_enabled(name))
      assert.same(HOST_CMD, vim.lsp.config[name].cmd)
    end)

    it('enables again a server the user enabled while rift ran it', function()
      local name = fresh_name()
      guard.apply(name, { cmd = RIFT_CMD, filetypes = NO_FT })
      guard.enable(name)
      vim.lsp.enable(name) -- the user's FileType callback, after rift connected

      guard.enable(name, false)
      guard.clear(name)

      assert.same({ name }, guard.hand_back({ name }))
    end)

    it('leaves alone a server only rift enabled', function()
      local name = fresh_name()
      guard.apply(name, { cmd = RIFT_CMD, filetypes = NO_FT })
      guard.enable(name)
      guard.enable(name, false)
      guard.clear(name)

      assert.same({}, guard.hand_back({ name }))
      assert.is_false(vim.lsp.is_enabled(name))
    end)

    it('gives nothing back while rift still manages the server', function()
      local name = fresh_name()
      vim.lsp.enable(name, false)
      vim.lsp.config[name] = { cmd = HOST_CMD, filetypes = NO_FT }
      vim.lsp.enable(name)
      guard.apply(name, { cmd = RIFT_CMD, filetypes = NO_FT })

      assert.same({}, guard.hand_back({ name }))
    end)
  end)

  -- What the user's config enables after rift has connected. A lazy config
  -- enables its servers on their first `FileType`, which can come long after
  -- the startup connect decided without them.
  describe('on_enable', function()
    local NO_FT = { 'rift_guard_spec_none' }
    local calls

    --- Let the burst end: the callback runs from `vim.schedule`.
    local function settle()
      vim.wait(100, function()
        return false
      end)
    end

    --- A configured server nobody has enabled yet, with rift guarding another
    --- so the `vim.lsp.enable` wrapper is installed.
    local function candidate()
      local name = fresh_name()
      vim.lsp.config[name] = { cmd = HOST_CMD, filetypes = NO_FT }
      return name
    end

    before_each(function()
      calls = {}
      guard.apply(fresh_name(), { cmd = RIFT_CMD, filetypes = NO_FT })
      guard.on_enable(function(names)
        calls[#calls + 1] = names
      end)
    end)

    after_each(function()
      for _, name in ipairs(vim.tbl_keys(vim.lsp._enabled_configs)) do
        if name:match('^rift_guard_spec_') then
          vim.lsp.enable(name, false)
        end
      end
    end)

    it('reports a server the user enables, after the burst', function()
      local name = candidate()

      vim.lsp.enable(name)
      assert.same({}, calls, 'it must not run inside the enable call')
      settle()

      assert.same({ { name } }, calls)
    end)

    it('reports after the starts Neovim queued from the same event', function()
      -- Neovim's enable callback queues each start with `vim.schedule` during
      -- the `FileType` that ran the user's callback. A reaction that stops
      -- rift's server has to run after them, or it finds nothing to stop.
      local name = candidate()
      local order = {}
      guard.on_enable(function()
        order[#order + 1] = 'report'
      end)

      vim.lsp.enable(name)
      vim.schedule(function()
        order[#order + 1] = 'neovim start'
      end)
      settle()

      assert.same({ 'neovim start', 'report' }, order)
    end)

    it('reports one burst once, with every name, each once', function()
      local a, b, c = candidate(), candidate(), candidate()

      vim.lsp.enable(a)
      vim.lsp.enable({ b, c })
      vim.lsp.enable(a, true)
      settle()

      assert.equals(1, #calls)
      assert.same({ a, b, c }, calls[1])
    end)

    it('reports a later burst separately', function()
      local a, b = candidate(), candidate()

      vim.lsp.enable(a)
      settle()
      vim.lsp.enable(b)
      settle()

      assert.same({ { a }, { b } }, calls)
    end)

    it('does not report what rift enables itself', function()
      local name = candidate()
      guard.apply(name, { cmd = RIFT_CMD, filetypes = NO_FT })

      guard.enable(name)
      settle()

      assert.same({}, calls)
    end)

    it('does not report the enable that hands a server back', function()
      local name = fresh_name()
      vim.lsp.config[name] = { cmd = HOST_CMD, filetypes = NO_FT }
      vim.lsp.enable(name)
      settle()
      calls = {}
      guard.apply(name, { cmd = RIFT_CMD, filetypes = NO_FT })
      guard.enable(name, false)
      guard.clear(name)

      guard.hand_back({ name })
      settle()

      assert.same({}, calls)
    end)

    it('does not report a server that was already enabled by the user', function()
      local name = candidate()
      vim.lsp.enable(name)
      settle()
      calls = {}

      vim.lsp.enable(name) -- the same FileType callback, on the next buffer
      settle()

      assert.same({}, calls)
    end)

    it('reports a server again once the user has turned it off and on', function()
      local name = candidate()
      vim.lsp.enable(name)
      settle()
      vim.lsp.enable(name, false)
      vim.lsp.enable(name)
      settle()

      assert.same({ { name }, { name } }, calls)
    end)

    it('does not report a disable', function()
      local name = candidate()

      vim.lsp.enable(name, false)
      settle()

      assert.same({}, calls)
    end)

    it('does not report a server rift is still holding', function()
      local name = candidate()
      guard.hold({ name })

      vim.lsp.enable(name)
      settle()

      assert.same({}, calls)
    end)

    it('stops reporting once the callback is removed, and after reset', function()
      local a, b = candidate(), candidate()

      guard.on_enable(nil)
      vim.lsp.enable(a)
      settle()
      assert.same({}, calls)

      guard.on_enable(function(names)
        calls[#calls + 1] = names
      end)
      guard.reset()
      guard.apply(fresh_name(), { cmd = RIFT_CMD, filetypes = NO_FT })
      vim.lsp.enable(b)
      settle()
      assert.same({}, calls)
    end)

    it('keeps a callback that throws from breaking the enable', function()
      local name = candidate()
      guard.on_enable(function()
        error('boom')
      end)

      assert.has_no.errors(function()
        vim.lsp.enable(name)
        settle()
      end)
      assert.is_true(vim.lsp.is_enabled(name))
    end)
  end)

  describe('user_enabled', function()
    local NO_FT = { 'rift_guard_spec_none' }

    after_each(function()
      for _, name in ipairs(vim.tbl_keys(vim.lsp._enabled_configs)) do
        if name:match('^rift_guard_spec_') then
          vim.lsp.enable(name, false)
        end
      end
    end)

    it('knows nothing of a server it has not seen', function()
      assert.is_nil(guard.user_enabled(fresh_name()))
    end)

    it('says false for a server only rift enabled', function()
      local name = fresh_name()
      guard.apply(name, { cmd = RIFT_CMD, filetypes = NO_FT })
      guard.enable(name)

      assert.is_true(vim.lsp.is_enabled(name))
      assert.is_false(guard.user_enabled(name))
    end)

    it('says true for one the user enabled, and false again for a disable', function()
      local name = fresh_name()
      guard.apply(name, { cmd = RIFT_CMD, filetypes = NO_FT })

      vim.lsp.enable(name)
      assert.is_true(guard.user_enabled(name))

      vim.lsp.enable(name, false)
      assert.is_false(guard.user_enabled(name))
    end)
  end)

  describe('clear', function()
    it('gives back exactly the config the user had before rift wrote', function()
      local name = fresh_name()
      vim.lsp.config[name] = { cmd = HOST_CMD, root_dir = '/theirs', settings = { a = 1 } }
      local before = vim.deepcopy(vim.lsp.config[name])

      guard.apply(name, { cmd = RIFT_CMD, settings = { b = 2 } })
      guard.clear(name)

      assert.same(before, vim.lsp.config[name])
    end)

    it('gives a server nobody configured back to nothing', function()
      local name = fresh_name()

      guard.apply(name, { cmd = RIFT_CMD })
      guard.clear(name)

      assert.is_nil(vim.lsp.config[name])
      assert.is_nil(rawget(vim.lsp.config, '_configs')[name])
    end)

    it("does not take rift's config for the user's on a reconnect", function()
      local name = fresh_name()
      vim.lsp.config[name] = { cmd = HOST_CMD }

      guard.apply(name, { cmd = RIFT_CMD })
      guard.apply(name, { cmd = { 'docker', 'run', 'rift-image-2' } })
      guard.clear(name)

      assert.same(HOST_CMD, vim.lsp.config[name].cmd)
    end)

    it('gives back what a later assignment wrote, not what came before it', function()
      local name = fresh_name()
      vim.lsp.config[name] = { cmd = HOST_CMD, settings = { old = true } }
      guard.apply(name, { cmd = RIFT_CMD })

      vim.lsp.config[name] = { cmd = { 'ty', 'server', '--new' } }
      guard.clear(name)

      assert.same({ 'ty', 'server', '--new' }, vim.lsp.config[name].cmd)
      assert.is_nil(vim.lsp.config[name].settings)
    end)

    it("keeps the user's fields through a merging call, without rift's", function()
      local name = fresh_name()
      vim.lsp.config[name] = { cmd = HOST_CMD }
      guard.apply(name, { cmd = RIFT_CMD, settings = { rift = true } })

      vim.lsp.config(name, { root_markers = { 'pyproject.toml' } })
      guard.clear(name)

      assert.same(HOST_CMD, vim.lsp.config[name].cmd)
      assert.same({ 'pyproject.toml' }, vim.lsp.config[name].root_markers)
      assert.is_nil(vim.lsp.config[name].settings)
    end)
  end)

  it('does not count a later write that leaves cmd alone', function()
    local name = fresh_name()
    guard.apply(name, { cmd = RIFT_CMD })

    vim.lsp.config(name, { settings = { y = 2 } })

    assert.same(RIFT_CMD, vim.lsp.config[name].cmd)
    assert.same({ y = 2 }, vim.lsp.config[name].settings)
    assert.equals(0, guard.overridden(name))
  end)

  it('holds on every write, however many', function()
    -- A config that assigns on every FileType, not just the first.
    local name = fresh_name()
    guard.apply(name, { cmd = RIFT_CMD })

    for _ = 1, 5 do
      vim.lsp.config[name] = { cmd = HOST_CMD }
    end

    assert.same(RIFT_CMD, vim.lsp.config[name].cmd)
    assert.equals(5, guard.overridden(name))
  end)

  it('leaves writes to other servers alone', function()
    local name, other = fresh_name(), fresh_name()
    guard.apply(name, { cmd = RIFT_CMD })

    vim.lsp.config[other] = { cmd = HOST_CMD }

    assert.same(HOST_CMD, vim.lsp.config[other].cmd)
    assert.equals(0, guard.overridden(other))
  end)

  it('takes a new cmd from rift itself', function()
    -- A reconnect to a replaced container registers a new argv for a server
    -- that is already guarded. Were rift's write not the guard's own, the
    -- wrapper would put the old argv straight back.
    local name = fresh_name()
    local renewed = { 'docker', 'run', '--rm', '-i', 'rift-renewed' }
    guard.apply(name, { cmd = RIFT_CMD })

    guard.apply(name, { cmd = renewed })
    vim.lsp.config[name] = { cmd = HOST_CMD }

    assert.same(renewed, vim.lsp.config[name].cmd)
  end)

  it('rethrows when its own write fails, and guards nothing', function()
    local name = fresh_name()

    assert.has_error(function()
      ---@diagnostic disable-next-line: param-type-mismatch
      guard.apply(name, 'not a table')
    end)

    assert.is_false(guard.guards(name))
    assert.equals('idle', guard.status())
  end)

  it('uninstalls once the last server is cleared', function()
    local mt = getmetatable(vim.lsp.config)
    local a, b = fresh_name(), fresh_name()
    guard.apply(a, { cmd = RIFT_CMD })
    guard.apply(b, { cmd = RIFT_CMD })

    guard.clear(a)
    assert.are_not.equal(neovims, mt.__newindex)

    guard.clear(b)
    assert.equals(neovims, mt.__newindex)
    assert.equals('idle', guard.status())

    vim.lsp.config[b] = { cmd = HOST_CMD }
    assert.same(HOST_CMD, vim.lsp.config[b].cmd)
  end)

  it('does not install when vim.lsp.config is not shaped as expected', function()
    local name = fresh_name()
    local real = vim.lsp.config
    local written = {}
    vim.lsp.config = setmetatable({}, {
      __call = function(_, n, conf)
        written[#written + 1] = { n, conf }
      end,
    })

    local ok, err = pcall(guard.apply, name, { cmd = RIFT_CMD })
    vim.lsp.config = real

    assert.is_true(ok, tostring(err))
    assert.equals(1, #written, "rift's own write still has to happen")
    assert.equals('unavailable', guard.status())
    assert.equals(neovims, getmetatable(vim.lsp.config).__newindex)
  end)

  it('never starts the host server when a FileType callback assigns and enables', function()
    -- The shape that broke. A user config registers its servers on their
    -- first FileType by assignment, then enables; `vim.lsp.enable` starts
    -- clients synchronously inside that callback, so nothing but the write
    -- itself is in a position to stop it. Function `cmd`s stand in for both
    -- servers so nothing is spawned: Neovim calls them in place of starting
    -- a process.
    local name = fresh_name()
    local ft = 'rift_guard_spec_ft'
    local started = {}

    local function fake_cmd(label)
      return function()
        started[#started + 1] = label
        return {
          request = function()
            return true, 1
          end,
          notify = function()
            return true
          end,
          is_closing = function()
            return false
          end,
          terminate = function() end,
        }
      end
    end
    local rift_cmd, host_cmd = fake_cmd('rift'), fake_cmd('host')

    -- The user's autocmd exists first, as a config's does: it is defined at
    -- startup and rift connects after.
    local group = vim.api.nvim_create_augroup('rift_guard_spec', { clear = true })
    vim.api.nvim_create_autocmd('FileType', {
      group = group,
      pattern = ft,
      callback = function()
        vim.lsp.config[name] = { cmd = host_cmd, filetypes = { ft }, settings = { user = true } }
        vim.lsp.enable(name)
      end,
    })

    guard.apply(name, { cmd = rift_cmd, filetypes = { ft } })
    vim.lsp.enable(name)

    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fn.tempname() .. '.guard')
    vim.bo[buf].filetype = ft

    local clients = vim.lsp.get_clients({ name = name, _uninitialized = true })

    vim.lsp.enable(name, false)
    vim.api.nvim_del_augroup_by_id(group)
    vim.api.nvim_buf_delete(buf, { force = true })

    assert.same({ 'rift' }, started)
    assert.equals(1, #clients)
    assert.same({ user = true }, clients[1].config.settings)
  end)

  describe('hold', function()
    local function fake_cmd(started, label)
      return function()
        started[#started + 1] = label
        return {
          request = function()
            return true, 1
          end,
          notify = function()
            return true
          end,
          is_closing = function()
            return false
          end,
          terminate = function() end,
        }
      end
    end

    local function file_buffer(ft)
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, vim.fn.tempname() .. '.hold')
      vim.bo[buf].filetype = ft
      return buf
    end

    it('starts nothing while held, and the release starts what the config enables', function()
      -- The startup shape: rift holds from setup(), then the file Neovim was
      -- started with fires FileType, and the user's callback registers and
      -- enables the server.
      local name = fresh_name()
      local ft = 'rift_hold_spec_ft'
      local started = {}
      local group = vim.api.nvim_create_augroup('rift_hold_spec', { clear = true })
      vim.api.nvim_create_autocmd('FileType', {
        group = group,
        pattern = ft,
        callback = function()
          vim.lsp.config[name] = { cmd = fake_cmd(started, 'host'), filetypes = { ft } }
          vim.lsp.enable(name)
        end,
      })

      assert.same({ name }, guard.hold({ name }))
      local buf = file_buffer(ft)
      local while_held = #vim.lsp.get_clients({ name = name, _uninitialized = true })

      assert.same({ name }, guard.release_all())
      vim.wait(500, function()
        return #started > 0
      end, 10)

      vim.lsp.enable(name, false)
      vim.api.nvim_del_augroup_by_id(group)
      vim.api.nvim_buf_delete(buf, { force = true })

      assert.equals(0, while_held)
      assert.same({ 'host' }, started)
    end)

    it('releases to exactly the config the user had', function()
      local name = fresh_name()
      vim.lsp.config[name] = { cmd = HOST_CMD, root_dir = '/theirs', settings = { a = 1 } }
      local before = vim.deepcopy(vim.lsp.config[name])

      guard.hold({ name })
      assert.equals('function', type(vim.lsp.config[name].root_dir))
      guard.release(name)

      assert.same(before, vim.lsp.config[name])
    end)

    it('releases a server nobody configured back to nothing', function()
      local name = fresh_name()
      assert.is_nil(vim.lsp.config[name])

      guard.hold({ name })
      assert.is_not_nil(vim.lsp.config[name])
      guard.release(name)

      assert.is_nil(vim.lsp.config[name])
      assert.is_nil(rawget(vim.lsp.config, '_configs')[name])
    end)

    it('keeps holding over a write during the hold, and releases to that write', function()
      local name = fresh_name()
      guard.hold({ name })

      vim.lsp.config[name] = { cmd = HOST_CMD, settings = { a = 1 } }
      assert.equals('function', type(vim.lsp.config[name].root_dir))
      assert.same(HOST_CMD, vim.lsp.config[name].cmd)

      guard.release(name)
      local released = vim.lsp.config[name]
      assert.same(HOST_CMD, released.cmd)
      assert.same({ a = 1 }, released.settings)
      assert.is_nil(released.root_dir)
    end)

    it('never carries the hold into the release through a merging write', function()
      -- The call form merges into the entry as it stands, and during a hold
      -- that entry carries the held root_dir.
      local name = fresh_name()
      vim.lsp.config[name] = { cmd = HOST_CMD, root_dir = '/theirs' }
      guard.hold({ name })
      vim.lsp.config(name, { settings = { b = 2 } })
      guard.release(name)

      assert.equals('/theirs', vim.lsp.config[name].root_dir)
      assert.same({ b = 2 }, vim.lsp.config[name].settings)

      local other = fresh_name()
      guard.hold({ other })
      vim.lsp.config(other, { cmd = HOST_CMD })
      guard.release(other)

      assert.is_nil(vim.lsp.config[other].root_dir)
    end)

    it("gives way to rift's own config, even one that sets no root_dir", function()
      local name = fresh_name()
      vim.lsp.config[name] = { cmd = HOST_CMD, settings = { user = true } }
      guard.hold({ name })

      guard.apply(name, { cmd = RIFT_CMD })

      local resolved = vim.lsp.config[name]
      assert.same(RIFT_CMD, resolved.cmd)
      assert.same({ user = true }, resolved.settings)
      assert.is_nil(resolved.root_dir)
      assert.is_false(guard.holding(name))
      assert.is_true(guard.guards(name))
    end)

    it('remembers a server that was already running when the hold began', function()
      local name = fresh_name()
      local ft = 'rift_hold_spec_late_ft'
      vim.lsp.config[name] = { cmd = fake_cmd({}, 'host'), filetypes = { ft } }
      vim.lsp.enable(name)
      local buf = file_buffer(ft)

      guard.hold({ name })
      local late = guard.late()

      vim.lsp.enable(name, false)
      vim.api.nvim_buf_delete(buf, { force = true })

      assert.same({ name }, late)
    end)

    it('uninstalls once the last hold is released', function()
      local mt = getmetatable(vim.lsp.config)
      local a, b = fresh_name(), fresh_name()
      guard.hold({ a, b })

      guard.release(a)
      assert.are_not.equal(neovims, mt.__newindex)

      guard.release(b)
      assert.equals(neovims, mt.__newindex)
      assert.same({}, guard.holding())
    end)

    it('holds nothing when vim.lsp.config is not shaped as expected', function()
      local name = fresh_name()
      local real = vim.lsp.config
      vim.lsp.config = setmetatable({}, { __call = function() end })

      local held = guard.hold({ name })
      vim.lsp.config = real

      assert.same({}, held)
      assert.is_false(guard.holding(name))
    end)
  end)

  it('stays in the chain when something wrapped the handler after it', function()
    local mt = getmetatable(vim.lsp.config)
    local name = fresh_name()
    guard.apply(name, { cmd = RIFT_CMD })

    local rifts = mt.__newindex
    local seen = 0
    local theirs = function(self, n, cfg)
      seen = seen + 1
      return rifts(self, n, cfg)
    end
    mt.__newindex = theirs

    guard.clear(name)
    assert.equals(theirs, mt.__newindex, "restoring Neovim's handler would cut theirs out")

    -- `clear` wrote the user's config back through the chain, so count from here.
    seen = 0
    local other = fresh_name()
    vim.lsp.config[other] = { cmd = HOST_CMD }
    assert.same(HOST_CMD, vim.lsp.config[other].cmd)
    assert.equals(1, seen)

    -- Undo the foreign wrapper, and load a fresh guard: this one rightly
    -- still believes it sits somewhere in that chain.
    mt.__newindex = neovims
    vim.lsp.enable = neovims_enable
    package.loaded['rift.lsp.guard'] = nil
    guard = require('rift.lsp.guard')
  end)

  it('leaves alone a vim.lsp.enable wrapper installed after it', function()
    local name = fresh_name()
    guard.apply(name, { cmd = RIFT_CMD })

    local rifts = vim.lsp.enable
    local seen = 0
    local theirs = function(n, on)
      seen = seen + 1
      return rifts(n, on)
    end
    vim.lsp.enable = theirs

    guard.clear(name)
    assert.equals(theirs, vim.lsp.enable, "restoring Neovim's enable would cut theirs out")

    -- Their wrapper still reaches Neovim's: the server's config is enabled.
    local other = fresh_name()
    vim.lsp.config[other] = { cmd = HOST_CMD }
    vim.lsp.enable(other)
    assert.equals(1, seen)
    assert.is_true(vim.lsp.is_enabled(other))
    vim.lsp.enable(other, false)

    vim.lsp.enable = neovims_enable
  end)
end)
