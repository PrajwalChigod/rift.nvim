--- Use records and the shared-data half of `:RiftCleanup` (RIFT-62).
local docker = require('rift.docker')
local run = require('rift.run')
local usage = require('rift.usage')
local H = require('tests.helpers')

describe('rift.usage', function()
  local cache, original_cache_dir, original_run, ps_calls, ps_answer, ps_code
  local project, other

  before_each(function()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
    project = vim.fn.tempname()
    other = vim.fn.tempname()
    vim.fn.mkdir(project, 'p')
    vim.fn.mkdir(other, 'p')
    ps_calls, ps_answer, ps_code = {}, '', 0
    original_run = docker.run
    docker.run = function(_, args)
      ps_calls[#ps_calls + 1] = args
      return ps_answer, ps_code, ''
    end
  end)

  after_each(function()
    run.cache_dir = original_cache_dir
    docker.run = original_run
    vim.fn.delete(cache, 'rf')
    vim.fn.delete(project, 'rf')
    vim.fn.delete(other, 'rf')
  end)

  --- Make a version directory, aged `age` seconds (default two hours).
  local function version(rel, age)
    local dir = cache .. '/' .. rel
    vim.fn.mkdir(dir, 'p')
    vim.fn.writefile({ 'bin' }, dir .. '/bin')
    local t = os.time() - (age or 7200)
    vim.uv.fs_utime(dir, t, t)
    return dir
  end

  local function exists(rel)
    return vim.uv.fs_lstat(cache .. '/' .. rel) ~= nil
  end

  describe('record()', function()
    it('stores the resolved cache paths, per server, and replaces them', function()
      local v1 = version('bin/linux-amd64/versions/gopls/v1')
      local v2 = version('bin/linux-amd64/versions/gopls/v2')
      vim.uv.fs_symlink('versions/gopls/v1', cache .. '/bin/linux-amd64/gopls')

      usage.record(project, 'gopls', { cache .. '/bin/linux-amd64/gopls/bin', '/elsewhere' })
      usage.record(project, 'ruff', { v2 })
      assert.same(
        { 'bin/linux-amd64/versions/gopls/v1/bin', 'bin/linux-amd64/versions/gopls/v2' },
        (function()
          local p = usage.records()[project]
          table.sort(p)
          return p
        end)()
      )

      usage.record(project, 'gopls', { v2 })
      usage.record(project, 'ruff', {})
      assert.same({ 'bin/linux-amd64/versions/gopls/v2' }, usage.records()[project])
      assert.is_truthy(v1)

      usage.forget(project)
      assert.is_nil(usage.records()[project])
    end)
  end)

  describe('server_paths()', function()
    it('maps /opt/rift paths to the host and adds mounts and declared uses', function()
      local paths = usage.server_paths('/c/bin/linux-amd64', '/opt/rift/gopls', {
        entry = '/opt/rift/lib/js/typescript/lib/tsserver.js',
        uses = { '/c/bin/linux-amd64/versions/node/gnu/22' },
      }, { { source = '/c/rust-src/1.90.0-abc' } })
      assert.same({
        '/c/bin/linux-amd64/gopls',
        '/c/bin/linux-amd64/lib/js/typescript/lib/tsserver.js',
        '/c/rust-src/1.90.0-abc',
        '/c/bin/linux-amd64/versions/node/gnu/22',
      }, paths)
      assert.same({}, usage.server_paths('/c/bin/x', '/opt/rift-rt/node', nil, nil))
    end)
  end)

  describe('versions() and label()', function()
    it('finds every version shape and skips installs in progress', function()
      version('bin/linux-amd64/versions/ty/0.1')
      version('bin/linux-amd64/versions/rust-analyzer/musl/2026-12-01')
      version('bin/linux-arm64/versions/clangd/llvm/21.1.0')
      version('bin/linux-arm64/rt/abcdef012345')
      version('bin/linux-amd64/versions/ty/.0.2.1234')
      version('rust-src/1.100.0-nightly-1234abcde')
      assert.same({
        'bin/linux-amd64/versions/rust-analyzer/musl/2026-12-01',
        'bin/linux-amd64/versions/ty/0.1',
        'bin/linux-arm64/versions/clangd/llvm/21.1.0',
        'bin/linux-arm64/rt/abcdef012345',
        'rust-src/1.100.0-nightly-1234abcde',
      }, usage.versions())
      assert.equals('rust-analyzer', usage.label('bin/linux-amd64/versions/rust-analyzer/musl/x'))
      assert.equals("rift's runtime", usage.label('bin/linux-arm64/rt/abc'))
      assert.equals(
        "std's source for Rust 1.100.0-nightly",
        usage.label('rust-src/1.100.0-nightly-1234abcde')
      )
    end)
  end)

  describe('release()', function()
    it('removes what only this project used, keeps what a live project uses', function()
      local gopls = version('bin/linux-amd64/versions/gopls/v1')
      local ra = version('bin/linux-amd64/versions/rust-analyzer/gnu/r1')
      vim.uv.fs_symlink('versions/gopls/v1', cache .. '/bin/linux-amd64/gopls')
      usage.record(project, 'gopls', { gopls })
      usage.record(project, 'rust-analyzer', { ra })
      usage.record(other, 'rust-analyzer', { ra })

      local result = usage.release(H.cfg, project)

      assert.same({ 'gopls' }, result.removed)
      assert.same({ ['rust-analyzer'] = other }, result.kept)
      assert.is_false(exists('bin/linux-amd64/versions/gopls/v1'))
      assert.is_false(exists('bin/linux-amd64/gopls'), 'the dangling link went too')
      assert.is_true(exists('bin/linux-amd64/versions/rust-analyzer/gnu/r1'))
      assert.is_nil(usage.records()[project])
      assert.equals(1, #ps_calls)
      assert.is_truthy(vim.tbl_contains(ps_calls[1], 'label=rift.project'))
    end)

    it('does not count a project whose folder is gone, unless it still runs', function()
      local ty = version('bin/linux-amd64/versions/ty/0.1')
      local ruff = version('bin/linux-amd64/versions/ruff/0.9')
      local gone, running = vim.fn.tempname(), vim.fn.tempname()
      usage.record(project, 'ty', { ty })
      usage.record(project, 'ruff', { ruff })
      usage.record(gone, 'ty', { ty })
      usage.record(running, 'ruff', { ruff })
      ps_answer = running .. '\n'

      local result = usage.release(H.cfg, project)

      assert.same({ 'ty' }, result.removed)
      assert.same({ ruff = running }, result.kept)
    end)

    it('removes an old version nobody recorded or links to, and nothing young or linked', function()
      version('bin/linux-amd64/versions/ty/old')
      version('bin/linux-amd64/versions/ty/young', 60)
      version('bin/linux-amd64/versions/ruff/latest')
      vim.uv.fs_symlink('versions/ruff/latest', cache .. '/bin/linux-amd64/ruff')

      local result = usage.release(H.cfg, project)

      assert.same({ 'ty' }, result.removed)
      assert.is_false(exists('bin/linux-amd64/versions/ty/old'))
      assert.is_true(exists('bin/linux-amd64/versions/ty/young'))
      assert.is_true(exists('bin/linux-amd64/versions/ruff/latest'))
      assert.is_true(exists('bin/linux-amd64/ruff'))
    end)

    it('leaves unrecorded versions alone while an unrecorded project runs', function()
      version('bin/linux-amd64/versions/ty/old')
      local mine = version('bin/linux-amd64/versions/ruff/0.9')
      usage.record(project, 'ruff', { mine })
      ps_answer = '/somewhere/older-rift\n'

      local result = usage.release(H.cfg, project)

      assert.same({ 'ruff' }, result.removed)
      assert.is_true(exists('bin/linux-amd64/versions/ty/old'))
    end)

    it('keeps what this project runs while it is open in another Neovim', function()
      local ty = version('bin/linux-amd64/versions/ty/0.1')
      usage.record(project, 'ty', { ty })
      ps_answer = project .. '\n'

      local result = usage.release(H.cfg, project)

      assert.same({}, result.removed)
      assert.same({ ty = project }, result.kept)
      assert.is_true(exists('bin/linux-amd64/versions/ty/0.1'))
    end)

    it('asks docker nothing when there is nothing to consider', function()
      local ty = version('bin/linux-amd64/versions/ty/0.1')
      usage.record(other, 'ty', { ty })

      local result = usage.release(H.cfg, project)

      assert.same({}, result.removed)
      assert.equals(0, #ps_calls)
    end)

    it('removes nothing shared when docker cannot be asked', function()
      local ty = version('bin/linux-amd64/versions/ty/0.1')
      usage.record(project, 'ty', { ty })
      ps_code = 1

      local result = usage.release(H.cfg, project)

      assert.same({}, result.removed)
      assert.is_truthy(result.skipped)
      assert.is_true(exists('bin/linux-amd64/versions/ty/0.1'))
      assert.is_nil(usage.records()[project])
    end)
  end)
end)
