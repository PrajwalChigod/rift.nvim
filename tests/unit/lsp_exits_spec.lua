local exits = require('rift.lsp.exits')

--- What Neovim says when a client's process ends with a non-zero status
--- (`vim/lsp/client.lua`).
---@param name string
---@param code integer
---@param signal integer?
local function quit(name, code, signal)
  return string.format(
    'Client %s quit with exit code %d and signal %d. Check log for errors: /tmp/lsp.log',
    name,
    code,
    signal or 0
  )
end

describe('rift.lsp.exits', function()
  local original_notify, shown, original_window

  before_each(function()
    original_notify = vim.notify
    original_window = exits.window
    shown = {}
    vim.notify = function(msg, level, opts)
      shown[#shown + 1] = { msg = msg, level = level, opts = opts }
    end
  end)

  after_each(function()
    exits.reset()
    exits.window = original_window
    vim.notify = original_notify
  end)

  it('says whether an exit is still expected for a name', function()
    -- So a caller that learns of a deliberate stop late does not count it
    -- twice: a spare expectation would hide the next real crash.
    assert.is_false(exits.expecting('tsc'))
    exits.expect('tsc')
    assert.is_true(exits.expecting('tsc'))
    assert.is_false(exits.expecting('ty'))

    vim.notify(quit('tsc', 1), vim.log.levels.WARN)
    assert.is_false(exits.expecting('tsc'))
  end)

  it('passes every message through when nothing was stopped', function()
    vim.notify(quit('tsc', 1), vim.log.levels.WARN)
    vim.notify('something else', vim.log.levels.INFO)

    assert.equals(2, #shown)
  end)

  it('hides the exit of a client rift stopped, and only that one', function()
    exits.expect('tsc')

    vim.notify(quit('tsc', 1), vim.log.levels.WARN)
    vim.notify(quit('tsc', 1), vim.log.levels.WARN)

    assert.equals(1, #shown, 'the second exit was not asked for')
  end)

  it('hides as many exits as clients were stopped', function()
    exits.expect('tsc', 2)

    vim.notify(quit('tsc', 1), vim.log.levels.WARN)
    vim.notify(quit('tsc', 143), vim.log.levels.WARN)
    vim.notify(quit('tsc', 1), vim.log.levels.WARN)

    assert.equals(1, #shown)
  end)

  it('counts stops of the same name, made one after the other', function()
    exits.expect('ty')
    exits.expect('ty')

    vim.notify(quit('ty', 143), vim.log.levels.WARN)
    vim.notify(quit('ty', 137), vim.log.levels.WARN)

    assert.same({}, shown)
  end)

  it('hides whatever status the stop ended with', function()
    for _, code in ipairs({ 1, 137, 143 }) do
      exits.expect('ty')
      vim.notify(quit('ty', code), vim.log.levels.WARN)
    end

    assert.same({}, shown)
  end)

  it("leaves another server's exit alone", function()
    exits.expect('tsc')

    vim.notify(quit('biome', 143), vim.log.levels.WARN)

    assert.equals(1, #shown)
  end)

  it('leaves other messages about the same client alone', function()
    exits.expect('tsc')

    vim.notify('Client tsc: something went wrong', vim.log.levels.ERROR)
    vim.notify('tsc is slow', vim.log.levels.WARN)

    assert.equals(2, #shown)
  end)

  it('matches the whole client name, not part of it', function()
    exits.expect('ty')

    vim.notify(quit('tyx', 1), vim.log.levels.WARN)
    vim.notify(quit('xty', 1), vim.log.levels.WARN)

    assert.equals(2, #shown)
  end)

  it('hands the level and options through untouched', function()
    exits.expect('tsc')

    vim.notify('plain', vim.log.levels.ERROR, { title = 'x' })

    assert.same({ msg = 'plain', level = vim.log.levels.ERROR, opts = { title = 'x' } }, shown[1])
  end)

  it('stops hiding once the window has passed', function()
    exits.window = function()
      return 30
    end
    exits.expect('tsc')

    vim.wait(80, function()
      return false
    end)
    vim.notify(quit('tsc', 1), vim.log.levels.WARN)

    assert.equals(1, #shown, 'a crash long after the stop must be reported')
  end)

  it('puts vim.notify back once nothing is expected, and not before', function()
    local before = vim.notify

    exits.expect('tsc')
    assert.are_not.equal(before, vim.notify)

    vim.notify(quit('tsc', 1), vim.log.levels.WARN)
    assert.equals(before, vim.notify)
  end)

  it('leaves a notifier installed after it in place', function()
    exits.expect('tsc')
    local mine = vim.notify
    local later_seen = {}
    local function later(msg, level, opts)
      later_seen[#later_seen + 1] = msg
      return mine(msg, level, opts)
    end
    vim.notify = later

    vim.notify(quit('tsc', 1), vim.log.levels.WARN)
    exits.reset()

    assert.equals(later, vim.notify, 'rift replaced a notifier it did not install')
    assert.equals(1, #later_seen)
    assert.same({}, shown)

    -- Left in that chain, rift's wrapper must pass on to what it wrapped. If
    -- it passed back to `vim.notify` it would call the later one, which
    -- calls it: a loop on the first message after the reset.
    local ok = pcall(vim.notify, 'after the reset', vim.log.levels.INFO)
    assert.is_true(ok, 'the chain loops')
    assert.equals(1, #shown)
  end)

  it('forgets everything on reset', function()
    exits.expect('tsc')
    exits.reset()

    vim.notify(quit('tsc', 1), vim.log.levels.WARN)

    assert.equals(1, #shown)
  end)

  it('expects nothing for a zero count or a bad name', function()
    local before = vim.notify
    exits.expect('tsc', 0)
    exits.expect('')
    exits.expect(nil)

    assert.equals(before, vim.notify)
  end)
end)
