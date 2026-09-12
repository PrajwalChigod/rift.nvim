--- The JavaScript language module, and the version rule it carries: which
--- server a project gets is decided by the TypeScript it depends on, because
--- `tsc --lsp` *is* that compiler.
local adapters = require('rift.adapters.lsp')
local javascript = require('rift.languages.javascript')
local languages = require('rift.languages')
local run = require('rift.run')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'web-app-1',
  image = 'sha256:' .. string.rep('a', 64),
  image_ref = 'web:latest',
  running = true,
  user = '',
  env = { 'PATH=/usr/local/bin:/usr/bin:/bin' },
  workdir = '/app',
  mounts = {},
  platform = 'linux/arm64',
}

local function cfg()
  return { docker = { bin = 'docker', args = {} }, run = { extra_args = {} } }
end

local function index_of(argv, flag)
  for i, a in ipairs(argv) do
    if a == flag then
      return i
    end
  end
  return nil
end

local function entrypoint(argv)
  local i = index_of(argv, '--entrypoint')
  return i and argv[i + 1] or nil
end

--- Fake `vim.system`: answers the `node` probe, 127 for anything else.
---@param opts { node: table? }
local function stub_system(opts)
  local original = vim.system
  local calls = {}

  vim.system = function(argv, sopts)
    calls[#calls + 1] = { argv = argv, opts = sopts }
    if entrypoint(argv) == 'node' and opts.node then
      return {
        wait = function()
          return { code = opts.node.code or 0, stdout = opts.node.stdout or '', stderr = '' }
        end,
      }
    end
    return {
      wait = function()
        return { code = 127, stdout = '', stderr = 'docker: executable file not found in $PATH' }
      end,
    }
  end

  return calls, function()
    vim.system = original
  end
end

--- A project directory, so the host-side checks have something real to read.
---@param files table<string, string>
---@return string root
local function project(files)
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, 'p')
  for name, contents in pairs(files or {}) do
    vim.fn.mkdir(vim.fs.dirname(root .. '/' .. name), 'p')
    vim.fn.writefile({ contents }, root .. '/' .. name)
  end
  return root
end

describe('rift.languages.javascript', function()
  local cache, original_cache_dir, restore, root, _

  before_each(function()
    languages.forget()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
  end)

  after_each(function()
    if restore then
      restore()
      restore = nil
    end
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
    if root then
      vim.fn.delete(root, 'rf')
      root = nil
    end
  end)

  describe('major()', function()
    it('reads the major version, tolerating a leading v and a prerelease', function()
      assert.equals(7, javascript.major('7.0.2'))
      assert.equals(5, javascript.major('5.6.3'))
      assert.equals(7, javascript.major('v7.1.0'))
      assert.equals(7, javascript.major('7.1.0-dev.20260911.1'))
    end)

    it('is nil for anything that is not a version', function()
      assert.is_nil(javascript.major(nil))
      assert.is_nil(javascript.major(''))
      assert.is_nil(javascript.major('latest'))
    end)
  end)

  describe('resolve()', function()
    it('reads the version the container sees, through node', function()
      root = project({ ['package.json'] = '{}' })
      local calls
      calls, restore = stub_system({ node = { stdout = '7.0.2\n' } })

      local resolved = languages.resolve(cfg(), APP, root, 'javascript')

      assert.equals('7.0.2', resolved.info.typescript)
      assert.equals('node', entrypoint(calls[1].argv))
      assert.is_truthy(index_of(calls[1].argv, '-e'))
    end)

    it('reports no typescript when the probe cannot resolve one', function()
      root = project({ ['package.json'] = '{}' })
      -- `require` throws for a package that is not installed; node exits 1.
      _, restore = stub_system({ node = { code = 1, stdout = '' } })

      local resolved = languages.resolve(cfg(), APP, root, 'javascript')

      assert.is_nil(resolved.info.typescript)
    end)

    it('records the lockfile and whether the project is TypeScript', function()
      root = project({ ['pnpm-lock.yaml'] = '', ['tsconfig.json'] = '{}' })
      _, restore = stub_system({ node = { stdout = '7.0.2' } })

      local resolved = languages.resolve(cfg(), APP, root, 'javascript')

      assert.equals('pnpm', resolved.info.package_manager)
      assert.is_true(resolved.info.tsconfig)
    end)

    it('adds no environment of its own', function()
      root = project({})
      _, restore = stub_system({ node = { stdout = '7.0.2' } })

      local resolved = languages.resolve(cfg(), APP, root, 'javascript')

      assert.same({}, resolved.env)
      assert.equals(root, resolved.workdir)
    end)
  end)

  describe('extra_mounts', function()
    it('mounts a volume node_modules a second time at the host path', function()
      root = project({})
      _, restore = stub_system({ node = { stdout = '7.0.2' } })
      local app = vim.tbl_extend('force', APP, {
        mounts = {
          { type = 'volume', name = 'web_node_modules', destination = '/app/node_modules' },
        },
      })

      local resolved = languages.resolve(cfg(), app, root, 'javascript')

      assert.same(
        { { volume = 'web_node_modules', dst = root .. '/node_modules' } },
        resolved.info.extra_mounts
      )
    end)

    it('emits nothing when node_modules is inside the bind mount', function()
      root = project({})
      _, restore = stub_system({ node = { stdout = '7.0.2' } })

      local resolved = languages.resolve(cfg(), APP, root, 'javascript')

      assert.same({}, resolved.info.extra_mounts)
    end)

    it('gives the probe the same mount the server will get', function()
      -- Otherwise the probe asks about dependencies from a directory where
      -- they are not, and every project with a volume looks like it has no
      -- TypeScript installed.
      root = project({})
      local calls
      calls, restore = stub_system({ node = { stdout = '7.0.2' } })
      local app = vim.tbl_extend('force', APP, {
        mounts = {
          { type = 'volume', name = 'web_node_modules', destination = '/app/node_modules' },
        },
      })

      languages.resolve(cfg(), app, root, 'javascript')

      assert.is_true(
        vim.tbl_contains(calls[1].argv, 'web_node_modules:' .. root .. '/node_modules'),
        'the probe ran without the node_modules volume'
      )
    end)
  end)

  describe('node_modules()', function()
    it('finds a named volume mounted under the container workdir', function()
      local app = vim.tbl_extend('force', APP, {
        mounts = {
          { type = 'volume', name = 'web_node_modules', destination = '/app/node_modules' },
        },
      })

      local nm = javascript.node_modules(app, '/Users/me/web')

      assert.equals('web_node_modules', nm.volume)
      assert.equals('/app/node_modules', nm.destination)
    end)

    it('finds one under a bind mount that covers the project', function()
      local app = vim.tbl_extend('force', APP, {
        workdir = '/elsewhere',
        mounts = {
          { type = 'bind', source = '/Users/me/web', destination = '/srv/web' },
          { type = 'volume', name = 'web_node_modules', destination = '/srv/web/node_modules' },
        },
      })

      assert.equals('web_node_modules', javascript.node_modules(app, '/Users/me/web').volume)
    end)

    it('finds a node_modules bind-mounted from elsewhere on the host', function()
      -- `- ./nm-cache:/src/node_modules`. The host path is right there in
      -- the mount table, so it needs no configuration from the developer.
      local app = vim.tbl_extend('force', APP, {
        mounts = {
          { type = 'bind', source = '/Users/me/web', destination = '/src' },
          { type = 'bind', source = '/Users/me/nm-cache', destination = '/src/node_modules' },
        },
      })

      local nm = javascript.node_modules(app, '/Users/me/web')

      assert.equals('/Users/me/nm-cache', nm.source)
      assert.is_nil(nm.volume)
    end)

    it('mirrors the app read-only rather than granting itself more', function()
      local app = vim.tbl_extend('force', APP, {
        mounts = {
          {
            type = 'volume',
            name = 'nm',
            destination = '/app/node_modules',
            rw = false,
          },
        },
      })

      assert.is_true(javascript.node_modules(app, '/Users/me/web').readonly)
    end)

    it('does not claim a parent node_modules when the project is a subdirectory', function()
      -- A monorepo whose volume holds the *repo root* `node_modules`, with
      -- rift rooted at one package. Mounting it at the package path would
      -- put the wrong tree there and shadow a real per-package one.
      local app = vim.tbl_extend('force', APP, {
        workdir = '/src',
        mounts = {
          { type = 'bind', source = '/Users/me/repo', destination = '/src' },
          { type = 'volume', name = 'nm', destination = '/src/node_modules' },
        },
      })

      local nm = javascript.node_modules(app, '/Users/me/repo/packages/web')

      assert.is_nil(nm.volume, 'claimed the repo-root node_modules for a package')
    end)

    it('still trusts the workdir when nothing bind-mounts the project', function()
      -- The one case the mount table cannot answer: source baked into the
      -- image, so the workdir is the only statement of where the project is.
      local app = vim.tbl_extend('force', APP, {
        workdir = '/src',
        mounts = { { type = 'volume', name = 'nm', destination = '/src/node_modules' } },
      })

      assert.equals('nm', javascript.node_modules(app, '/Users/me/web').volume)
    end)

    it('ignores a node_modules volume belonging to somewhere else', function()
      local app = vim.tbl_extend('force', APP, {
        mounts = {
          { type = 'volume', name = 'other', destination = '/other/node_modules' },
        },
      })

      assert.is_nil(javascript.node_modules(app, '/Users/me/web').volume)
    end)

    it('reports no volume when node_modules is part of the bind mount', function()
      local app = vim.tbl_extend('force', APP, {
        mounts = { { type = 'bind', source = '/Users/me/web', destination = '/app' } },
      })

      local nm = javascript.node_modules(app, '/Users/me/web')

      assert.is_nil(nm.volume)
      assert.is_false(nm.host)
    end)
  end)

  describe('the version rule', function()
    ---@param ts string?
    ---@param files table?
    ---@return string[]
    local function servers_for(ts, files)
      root = project(files or { ['package.json'] = '{}' })
      _, restore = stub_system({ node = ts and { stdout = ts } or { code = 1 } })
      adapters.forget()
      return adapters.for_language(cfg(), 'javascript', { app = APP, root = root })
    end

    it('gives TypeScript 7 the native server', function()
      assert.same({ 'tsc' }, servers_for('7.0.2'))
    end)

    it('gives TypeScript 5 vtsls, because `--lsp` arrived in 7', function()
      assert.same({ 'vtsls' }, servers_for('5.6.3'))
    end)

    it('gives TypeScript 6 vtsls too', function()
      assert.same({ 'vtsls' }, servers_for('6.0.0'))
    end)

    it('gives a plain JavaScript project the native server', function()
      assert.same({ 'tsc' }, servers_for(nil, { ['package.json'] = '{}' }))
    end)

    it('gives a TypeScript project with nothing installed vtsls', function()
      local servers = servers_for(nil, { ['package.json'] = '{}', ['tsconfig.json'] = '{}' })
      assert.same({ 'vtsls' }, servers)
    end)

    it('picks exactly one checker, never a list', function()
      assert.equals(1, #servers_for('7.0.2'))
    end)

    it('is overridden by an explicit .rift.json entry', function()
      root = project({ ['package.json'] = '{}' })
      _, restore = stub_system({ node = { stdout = '7.0.2' } })
      adapters.forget()

      local c = cfg()
      c.adapters = { lsp = { javascript = { 'vtsls', 'tsc' } } }

      assert.same(
        { 'vtsls', 'tsc' },
        adapters.for_language(c, 'javascript', { app = APP, root = root })
      )
    end)

    it('falls back to vtsls when the rule cannot run at all', function()
      -- No `node` in the image: nothing can be resolved, and vtsls is the
      -- one that does not require TypeScript 7.
      root = project({ ['package.json'] = '{}' })
      _, restore = stub_system({})
      adapters.forget()

      assert.same(
        { 'vtsls' },
        adapters.for_language(cfg(), 'javascript', { app = APP, root = root })
      )
    end)

    it('does not probe when no context is supplied', function()
      local calls
      calls, restore = stub_system({ node = { stdout = '7.0.2' } })
      adapters.forget()

      local servers = adapters.for_language(cfg(), 'javascript')

      assert.same({ 'vtsls' }, servers, 'the static default should be used')
      assert.equals(0, #calls, 'a context-free lookup started a container')
    end)
  end)
end)
