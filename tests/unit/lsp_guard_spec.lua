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

  before_each(function()
    neovims = getmetatable(vim.lsp.config).__newindex
  end)

  after_each(function()
    guard.reset()
    assert.equals(neovims, getmetatable(vim.lsp.config).__newindex, 'the handler was not restored')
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

    local other = fresh_name()
    vim.lsp.config[other] = { cmd = HOST_CMD }
    assert.same(HOST_CMD, vim.lsp.config[other].cmd)
    assert.equals(1, seen)

    -- Undo the foreign wrapper, and load a fresh guard: this one rightly
    -- still believes it sits somewhere in that chain.
    mt.__newindex = neovims
    package.loaded['rift.lsp.guard'] = nil
    guard = require('rift.lsp.guard')
  end)
end)
