local worktree = require('rift.worktree')
local H = require('tests.helpers')

local function git(dir, ...)
  local result = vim.system({ 'git', '-C', dir, ... }):wait()
  assert(result.code == 0, result.stderr)
end

local function write(file, text)
  vim.fn.mkdir(vim.fs.dirname(file), 'p')
  vim.fn.writefile({ text }, file)
end

local function bind(source, destination, rw)
  return { type = 'bind', source = source, destination = destination, rw = rw ~= false }
end

local function app_with(mounts)
  return { id = 'app', name = 'c-main-app-1', image = 'sha256:img', mounts = mounts }
end

describe('rift.worktree', function()
  local scratch, main, wt

  before_each(function()
    scratch = H.scratch()
    main, wt = scratch .. '/c-main', scratch .. '/c-wt'
    vim.fn.mkdir(main, 'p')
    git(main, 'init', '-q', '-b', 'main')
    git(main, 'config', 'user.email', 'rift@example.invalid')
    git(main, 'config', 'user.name', 'rift')
    write(main .. '/util.c', 'int add(int a, int b);')
    write(main .. '/config/app.toml', '')
    git(main, 'add', '.')
    git(main, 'commit', '-q', '-m', 'init')
    git(main, 'worktree', 'add', '-q', wt, '-b', 'feat')
  end)

  after_each(function()
    vim.fn.delete(scratch, 'rf')
  end)

  describe('rebase()', function()
    it("moves the app's mount of the main checkout onto the worktree", function()
      local app = app_with({ bind(main, '/src') })

      local seen = worktree.rebase(app, wt)

      assert.are.equal(wt, seen.mounts[1].source)
      assert.are.equal('/src', seen.mounts[1].destination)
      assert.are.equal(main, seen.mounts[1].moved_from)
      assert.are.equal(vim.uv.fs_realpath(main), seen.other_checkout)
      -- The app the caller holds is left as docker reported it.
      assert.are.equal(main, app.mounts[1].source)
    end)

    it('moves a bind of a subdirectory to the same subdirectory, keeping read-only', function()
      local app = app_with({ bind(main .. '/config', '/etc/app', false) })

      local seen = worktree.rebase(app, wt)

      assert.are.equal(wt .. '/config', seen.mounts[1].source)
      assert.are.equal('/etc/app', seen.mounts[1].destination)
      assert.is_false(seen.mounts[1].rw)
    end)

    it('moves a worktree nested inside the main checkout, which the bind covers', function()
      local nested = main .. '/.worktrees/feat'
      git(main, 'worktree', 'add', '-q', nested, '-b', 'nested')

      local seen = worktree.rebase(app_with({ bind(main, '/src') }), nested)

      assert.are.equal(nested, seen.mounts[1].source)
    end)

    it('moves the binds of a stack started from a worktree onto the main checkout', function()
      local seen = worktree.rebase(app_with({ bind(wt, '/src') }), main)

      assert.are.equal(main, seen.mounts[1].source)
    end)

    it("leaves volumes, other repositories' binds and this checkout's own alone", function()
      local elsewhere = scratch .. '/data'
      vim.fn.mkdir(elsewhere, 'p')
      local volume = { type = 'volume', name = 'build', destination = '/src/build' }
      local app = app_with({ bind(wt, '/src'), volume, bind(elsewhere, '/data') })

      assert.are.equal(app, worktree.rebase(app, wt))
    end)

    it('keeps a bind whose counterpart the worktree does not have', function()
      local untracked = main .. '/out'
      vim.fn.mkdir(untracked, 'p')
      local app = app_with({ bind(untracked, '/out') })

      assert.are.equal(app, worktree.rebase(app, wt))
      assert.are.equal(0, vim.fn.isdirectory(wt .. '/out'))
    end)

    it('does nothing in the only checkout of a repository', function()
      local solo = scratch .. '/solo'
      vim.fn.mkdir(solo, 'p')
      git(solo, 'init', '-q')
      local app = app_with({ bind(solo, '/src') })

      assert.are.equal(app, worktree.rebase(app, solo))
    end)

    it('runs no git outside a repository', function()
      local plain = H.scratch()
      local original = vim.system
      vim.system = function(argv)
        error('unexpected command: ' .. table.concat(argv, ' '))
      end

      local ok, result = pcall(worktree.rebase, app_with({ bind(plain, '/src') }), plain)

      vim.system = original
      vim.fn.delete(plain, 'rf')
      assert.is_true(ok, result)
    end)
  end)

  describe('other_checkouts()', function()
    it('names the other checkout a path lies in, and nothing for this one', function()
      local other = worktree.other_checkouts(wt)

      assert.are.equal(vim.uv.fs_realpath(main), other(main .. '/config'))
      assert.is_nil(other(wt))
      assert.is_nil(other(scratch))
    end)

    it('names the main checkout from a worktree nested inside it, whose bind covers it', function()
      local nested = main .. '/.worktrees/feat'
      git(main, 'worktree', 'add', '-q', nested, '-b', 'nested')

      local other = worktree.other_checkouts(nested)

      assert.are.equal(vim.uv.fs_realpath(main), other(main))
      assert.is_nil(other(nested))
    end)

    it('is nil in the only checkout of a repository', function()
      local solo = scratch .. '/solo'
      vim.fn.mkdir(solo, 'p')
      git(solo, 'init', '-q')

      assert.is_nil(worktree.other_checkouts(solo))
    end)
  end)
end)
