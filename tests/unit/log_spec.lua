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
    log.release()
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

  it('notifies each message at once when nothing holds them', function()
    log.info('rift: one')
    log.warn('rift: two')
    assert.equals(2, #notified)
  end)

  it('shows held messages as one notification at the worst level', function()
    log.hold()
    log.info('rift: bound this project')
    log.warn('rift: no bind mount')
    log.debug('rift: file only')
    assert.equals(0, #notified)

    log.release()
    assert.equals(1, #notified)
    assert.equals(vim.log.levels.WARN, notified[1].level)
    assert.equals('rift:\n- bound this project\n- no bind mount', notified[1].msg)
  end)

  it('releases a single held message unchanged', function()
    log.hold()
    log.info('rift: bound this project')
    log.release()
    assert.same({ { msg = 'rift: bound this project', level = vim.log.levels.INFO } }, notified)
  end)

  it('says nothing when nothing was held', function()
    log.hold()
    log.release()
    assert.equals(0, #notified)
  end)

  it('shows progress immediately, even while holding', function()
    log.hold()
    log.progress('rift: downloading ty…')
    assert.equals(1, #notified)
  end)
end)
