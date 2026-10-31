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

  describe('join', function()
    it('runs the commands at the same time and hands back each one’s results in order', function()
      local results, took_ms
      async.run(function()
        local started = vim.uv.hrtime()
        results = async.join({
          function()
            return async.system({ 'sh', '-c', 'sleep 0.3; echo a' }, { text = true }).stdout
          end,
          function()
            return async.system({ 'sh', '-c', 'sleep 0.3; echo b' }, { text = true }).stdout, 'two'
          end,
        })
        took_ms = (vim.uv.hrtime() - started) / 1e6
      end)

      eventually('both commands', function()
        return results ~= nil
      end)
      assert.equals('a\n', results[1][1])
      assert.same({ 'b\n', 'two', n = 2 }, results[2])
      -- One after another would be 600 ms or more.
      assert.is_true(took_ms < 550, 'join took ' .. took_ms .. 'ms')
    end)

    it('waits for every task, then raises the error one of them threw', function()
      local slow_done, err
      async.run(function()
        local ok, e = pcall(async.join, {
          function()
            error('broken')
          end,
          function()
            async.sleep(50)
            slow_done = true
          end,
        })
        err = not ok and e or 'no error'
      end)

      eventually('join to return', function()
        return err ~= nil
      end)
      assert.is_true(slow_done)
      assert.is_truthy(tostring(err):find('broken', 1, true))
    end)

    it('returns at once for tasks that never yield, and for none', function()
      local results, empty
      async.run(function()
        results = async.join({
          function()
            return 1
          end,
        })
        empty = async.join({})
      end)

      assert.same({ { 1, n = 1 } }, results)
      assert.same({}, empty)
    end)

    it('runs them one after another outside a task', function()
      local order = {}
      local results = async.join({
        function()
          order[#order + 1] = 'first'
          return async.system({ 'sh', '-c', 'echo x' }, { text = true }).stdout
        end,
        function()
          order[#order + 1] = 'second'
        end,
      })

      assert.same({ 'first', 'second' }, order)
      assert.equals('x\n', results[1][1])
    end)
  end)

  describe('exclusive', function()
    it('makes a second task wait until the first is done, then runs it', function()
      local log = {}
      local function step(name)
        async.exclusive('spec-key', function()
          log[#log + 1] = name .. ' in'
          async.sleep(30)
          log[#log + 1] = name .. ' out'
        end)
      end
      local done = 0
      async.run(function()
        async.join({
          function()
            step('a')
          end,
          function()
            step('b')
          end,
          function()
            step('c')
          end,
        })
        done = done + 1
      end)

      eventually('all three', function()
        return done == 1
      end)
      assert.same({ 'a in', 'a out', 'b in', 'b out', 'c in', 'c out' }, log)
    end)

    it('lets different keys run at the same time', function()
      local log = {}
      local finished
      async.run(function()
        async.join({
          function()
            async.exclusive('spec-one', function()
              log[#log + 1] = 'one in'
              async.sleep(30)
              log[#log + 1] = 'one out'
            end)
          end,
          function()
            async.exclusive('spec-two', function()
              log[#log + 1] = 'two in'
              async.sleep(30)
              log[#log + 1] = 'two out'
            end)
          end,
        })
        finished = true
      end)

      eventually('both', function()
        return finished
      end)
      assert.same({ 'one in', 'two in', 'one out', 'two out' }, log)
    end)

    it('passes the key on when the holder fails, and raises the error to the holder', function()
      local first_err, second_ran
      async.run(function()
        async.join({
          function()
            local ok, e = pcall(async.exclusive, 'spec-fail', function()
              async.sleep(10)
              error('held and broke')
            end)
            first_err = not ok and e or nil
          end,
          function()
            async.exclusive('spec-fail', function()
              second_ran = true
            end)
          end,
        })
      end)

      eventually('the second task', function()
        return second_ran
      end)
      assert.is_truthy(tostring(first_err):find('held and broke', 1, true))
    end)

    it('returns what the function returns, and just runs it outside a task', function()
      local a, b = async.exclusive('spec-sync', function()
        return 1, 2
      end)
      assert.equals(1, a)
      assert.equals(2, b)
    end)
  end)
end)
