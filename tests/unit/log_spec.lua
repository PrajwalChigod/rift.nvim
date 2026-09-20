local log = require('rift.log')

describe('rift.log', function()
  local notified, original_notify, original_level

  before_each(function()
    notified = {}
    original_notify = vim.notify
    original_level = log.level()
    vim.notify = function(msg, level)
      notified[#notified + 1] = { msg = msg, level = level }
    end
    log.set_level('info')
  end)

  after_each(function()
    log.flush()
    vim.notify = original_notify
    log.set_level(original_level)
  end)

  it('exposes a logfile path under stdpath("log")', function()
    local path = log.path()
    assert.is_true(vim.endswith(path, '/rift.log'))
    assert.is_true(vim.startswith(path, vim.fn.stdpath('log')))
  end)

  it('debug() writes to the logfile without erroring', function()
    assert.has_no.errors(function()
      log.debug('unit test debug message')
    end)
  end)

  it('notifies each message at once when nothing batches them', function()
    log.info('rift: one')
    log.warn('rift: two')
    assert.equals(2, #notified)
  end)

  it('shows batched messages as one notification at the worst level', function()
    log.batch()
    log.info('rift: bound this project')
    log.warn('rift: no bind mount')
    log.debug('rift: file only')
    assert.equals(0, #notified)

    log.flush()
    assert.equals(1, #notified)
    assert.equals(vim.log.levels.WARN, notified[1].level)
    assert.equals('rift:\n- bound this project\n- no bind mount', notified[1].msg)
  end)

  it('flushes a single batched message unchanged', function()
    log.batch()
    log.info('rift: bound this project')
    log.flush()
    assert.same({ { msg = 'rift: bound this project', level = vim.log.levels.INFO } }, notified)
  end)

  it('says nothing when nothing was batched', function()
    log.batch()
    log.flush()
    assert.equals(0, #notified)
  end)

  it('shows progress immediately, even while batching', function()
    log.batch()
    log.progress('rift: downloading ty…')
    assert.equals(1, #notified)
  end)

  describe('rotation', function()
    local dir, original_path, fresh

    --- A log module that has not rotated yet, writing under `dir`, as a
    --- Neovim that has just started sees it.
    local function fresh_log()
      package.loaded['rift.log'] = nil
      local l = require('rift.log')
      l.path = function()
        return dir .. '/rift.log'
      end
      l.MAX_BYTES = 1024
      return l
    end

    local function read(file)
      local fd = io.open(file, 'rb')
      if not fd then
        return nil
      end
      local data = fd:read('*a')
      fd:close()
      return data
    end

    local function write_file(file, data)
      local fd = assert(io.open(file, 'wb'))
      fd:write(data)
      fd:close()
    end

    before_each(function()
      dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      original_path = package.loaded['rift.log']
      fresh = fresh_log()
    end)

    after_each(function()
      package.loaded['rift.log'] = original_path
      vim.fn.delete(dir, 'rf')
    end)

    it('moves a file over MAX_BYTES to rift.log.1 and starts a fresh one', function()
      write_file(dir .. '/rift.log', string.rep('old\n', 512))
      fresh.debug('after rotation')
      assert.equals(string.rep('old\n', 512), read(dir .. '/rift.log.1'))
      local current = read(dir .. '/rift.log')
      assert.is_truthy(current:find('after rotation', 1, true))
      assert.is_nil(current:find('old', 1, true))
    end)

    it('leaves a small file alone', function()
      write_file(dir .. '/rift.log', 'small\n')
      fresh.debug('more')
      assert.is_nil(read(dir .. '/rift.log.1'))
      assert.is_truthy(read(dir .. '/rift.log'):find('small', 1, true))
    end)

    it('replaces an older rift.log.1 on the next rotation', function()
      write_file(dir .. '/rift.log.1', 'ancient')
      write_file(dir .. '/rift.log', string.rep('x', 2048))
      fresh.rotate()
      assert.equals(string.rep('x', 2048), read(dir .. '/rift.log.1'))
      assert.is_nil(read(dir .. '/rift.log'))
    end)

    it('rotates at most once per session when written to lazily', function()
      write_file(dir .. '/rift.log', string.rep('x', 2048))
      fresh.debug('first')
      write_file(dir .. '/rift.log', string.rep('y', 2048))
      fresh.debug('second')
      assert.is_truthy(read(dir .. '/rift.log'):find('yyyy', 1, true))
      assert.equals(string.rep('x', 2048), read(dir .. '/rift.log.1'))
    end)

    it('does nothing when there is no log yet', function()
      assert.has_no.errors(function()
        fresh.rotate()
      end)
      assert.is_nil(read(dir .. '/rift.log.1'))
    end)
  end)
end)
