--- The JavaScript language module, and the version rule it carries: which
--- server a project gets is decided by the TypeScript it depends on, because
--- `tsc --lsp` *is* that compiler.
local adapters = require('rift.adapters.lsp')
local javascript = require('rift.languages.javascript')
local languages = require('rift.languages')
local run = require('rift.run')
local H = require('tests.helpers')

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

local cfg = H.cfg

local index_of = H.index_of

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

    it('probes once for the same container', function()
      root = project({ ['package.json'] = '{}' })
      local calls
      calls, restore = stub_system({ node = { stdout = '7.0.2' } })

      languages.resolve(cfg(), APP, root, 'javascript')
      languages.resolve(cfg(), APP, root, 'javascript')

      assert.equals(1, #calls)
    end)

    it('asks again when the container is recreated from the same image', function()
      -- What the warning's own advice leads to: add a node_modules volume,
      -- `docker compose up`, same image, new container. The mounts are part
      -- of the answer, and the image id alone does not change with them.
      root = project({ ['package.json'] = '{}' })
      local calls
      calls, restore = stub_system({ node = { code = 1 } })
      assert.equals(1, #languages.warnings(cfg(), APP, root, 'javascript'))

      local recreated = vim.tbl_extend('force', APP, {
        id = string.rep('b', 64),
        mounts = { { type = 'volume', name = 'nm', destination = '/app/node_modules' } },
      })
      local resolved = languages.resolve(cfg(), recreated, root, 'javascript')

      assert.equals(2, #calls)
      assert.same({ { volume = 'nm', dst = root .. '/node_modules' } }, resolved.info.extra_mounts)
      assert.same({}, languages.warnings(cfg(), recreated, root, 'javascript'))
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

    it('says whether the container bind-mounts the project at all', function()
      -- What tells "nothing found, and nothing to find it through" (source
      -- and node_modules baked into the image) from a mounted project whose
      -- dependencies are simply not installed yet.
      local baked = javascript.node_modules(APP, '/Users/me/web')
      assert.is_false(baked.project_bound)
      assert.is_false(baked.host)
      assert.is_nil(baked.volume)
      assert.is_nil(baked.source)

      local mounted = javascript.node_modules(
        vim.tbl_extend('force', APP, {
          mounts = { { type = 'bind', source = '/Users/me/web', destination = '/app' } },
        }),
        '/Users/me/web'
      )
      assert.is_true(mounted.project_bound)
    end)
  end)

  describe('warnings()', function()
    ---@param app table
    ---@param files table?
    ---@return table[] warnings
    local function warnings_for(app, files)
      root = project(files or { ['package.json'] = '{}' })
      _, restore = stub_system({ node = { code = 1 } })
      return languages.warnings(cfg(), app, root, 'javascript')
    end

    it('says dependencies will not resolve when they are baked into the image', function()
      -- No bind mount, no volume, nothing on the host: `/app/node_modules`
      -- is an image layer, which nothing can mount at the project's path.
      local warnings = warnings_for(APP)

      assert.equals(1, #warnings)
      local w = warnings[1]
      assert.is_truthy(w.message:find('will not resolve', 1, true))
      assert.is_truthy(w.message:find('`web-app-1`', 1, true), 'does not name the container')
      assert.is_truthy(w.message:find('/app/node_modules', 1, true), 'does not say where they are')
      assert.is_truthy(w.message:find(root, 1, true), 'does not say where the server looks')
      -- rift has not looked inside the image, so it must not claim that
      -- anything is installed there: a package.json with no dependencies,
      -- or one this image never installs, takes this path too.
      assert.is_truthy(w.message:find('Any packages installed into the image', 1, true))
      local advice = table.concat(w.advice, '\n')
      assert.is_truthy(advice:find('bind-mount', 1, true))
      assert.is_truthy(advice:find('volume', 1, true))
      assert.is_truthy(advice:find('on the host', 1, true))
    end)

    it('does not name a path when the image has no working directory', function()
      local warnings = warnings_for(vim.tbl_extend('force', APP, { workdir = '' }))

      assert.equals(1, #warnings)
      assert.is_nil(warnings[1].message:find('/node_modules', 1, true))
    end)

    it('says nothing when the host has a node_modules', function()
      -- The tooling container sees it through rift's own project mount.
      assert.same({}, warnings_for(APP, { ['node_modules/x/package.json'] = '{}' }))
    end)

    it('says nothing when node_modules is on a volume', function()
      local app = vim.tbl_extend('force', APP, {
        mounts = { { type = 'volume', name = 'nm', destination = '/app/node_modules' } },
      })

      assert.same({}, warnings_for(app))
    end)

    it('says nothing when the project is bind-mounted and nothing is installed', function()
      -- Not this problem: the dependencies are not installed anywhere, and
      -- "bind-mount the project" is advice for someone who already has.
      root = project({ ['package.json'] = '{}' })
      _, restore = stub_system({ node = { code = 1 } })
      local app = vim.tbl_extend('force', APP, {
        mounts = { { type = 'bind', source = root, destination = '/app' } },
      })

      assert.same({}, languages.warnings(cfg(), app, root, 'javascript'))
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

    it('leaves the advice to the warning when nothing mounts the project', function()
      local notifications = {}
      local original_notify = vim.notify
      vim.notify = function(msg, level)
        notifications[#notifications + 1] = { msg = msg, level = level }
      end

      local ok, err = pcall(function()
        servers_for(nil, { ['package.json'] = '{}', ['tsconfig.json'] = '{}' })
        vim.wait(50, function()
          return false
        end)
      end)
      vim.notify = original_notify
      assert.is_true(ok, err)

      local said = vim.tbl_filter(function(n)
        return n.msg:find('attaching vtsls with a cached copy', 1, true) ~= nil
      end, notifications)
      assert.equals(1, #said)
      -- `run.extra_args` cannot mount an image path either; the warning
      -- names the ways out, once.
      assert.is_nil(said[1].msg:find('run.extra_args', 1, true))
    end)

    it('picks exactly one checker, never a list', function()
      assert.equals(1, #servers_for('7.0.2'))
    end)

    it('is overridden by an explicit .rift.json entry', function()
      root = project({ ['package.json'] = '{}' })
      _, restore = stub_system({ node = { stdout = '7.0.2' } })
      adapters.forget()

      local c = cfg()
      c.adapters = { lsp = { servers = { javascript = { 'vtsls', 'tsc' } } } }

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
