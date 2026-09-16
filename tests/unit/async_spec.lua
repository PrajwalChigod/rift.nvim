--- Real commands, not stubs: what this module promises is how it behaves
--- against Neovim's event loop.
local async = require('rift.async')

--- Wait for `condition`, failing the test if it never holds.
local function eventually(what, condition)
  assert(vim.wait(3000, condition, 10), 'timed out waiting for ' .. what)
end

describe('rift.async', function()
  it('runs a command without blocking inside a task, and hands back its result', function()
    local result
    local started = vim.uv.hrtime()

    async.run(function()
      result = async.system({ 'sh', '-c', 'sleep 0.3; echo done' }, { text = true })
    end)

    local returned_after_ms = (vim.uv.hrtime() - started) / 1e6
    assert.is_true(returned_after_ms < 200, 'run() blocked for ' .. returned_after_ms .. 'ms')
    assert.is_nil(result)

    eventually('the command to finish', function()
      return result ~= nil
    end)
    assert.equals(0, result.code)
    assert.equals('done\n', result.stdout)
  end)

  it('blocks outside a task, as it always did', function()
    local result = async.system({ 'sh', '-c', 'echo sync' }, { text = true })

    assert.equals('sync\n', result.stdout)
  end)

  it('returns nil and the error for a command that cannot be spawned, in either mode', function()
    local outside, outside_err = async.system({ '/nonexistent/rift-async-spec' }, {})
    assert.is_nil(outside)
    assert.is_truthy(outside_err)

    local inside, inside_err
    async.run(function()
      inside, inside_err = async.system({ '/nonexistent/rift-async-spec' }, {})
    end)
    assert.is_nil(inside)
    assert.is_truthy(inside_err)
  end)

  it('treats only the coroutines it started as tasks', function()
    local in_plain_coroutine, in_task
    coroutine.wrap(function()
      in_plain_coroutine = async.in_task()
    end)()
    async.run(function()
      in_task = async.in_task()
    end)

    assert.is_false(in_plain_coroutine)
    assert.is_true(in_task)
  end)

  it('polls without blocking inside a task', function()
    local flag = false
    vim.defer_fn(function()
      flag = true
    end, 100)

    local met
    async.run(function()
      met = async.wait(2000, function()
        return flag
      end, 20)
    end)

    assert.is_nil(met)
    eventually('the condition', function()
      return met ~= nil
    end)
    assert.is_true(met)
  end)

  it('gives up polling at the timeout', function()
    local met
    async.run(function()
      met = async.wait(50, function()
        return false
      end, 10)
    end)

    eventually('the timeout', function()
      return met ~= nil
    end)
    assert.is_false(met)
  end)

  it('tells done how the task ended, with a traceback for an error', function()
    local finished, failed
    async.run(function()
      async.sleep(20)
    end, function(ok)
      finished = ok
    end)
    async.run(function()
      async.sleep(20)
      error('boom')
    end, function(ok, err)
      failed = { ok = ok, err = err }
    end)

    eventually('both tasks', function()
      return finished ~= nil and failed ~= nil
    end)
    assert.is_true(finished)
    assert.is_false(failed.ok)
    assert.is_truthy(failed.err:find('boom', 1, true))
    assert.is_truthy(failed.err:find('stack traceback', 1, true))
  end)
end)
