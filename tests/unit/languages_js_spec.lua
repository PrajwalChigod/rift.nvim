--- The JavaScript language module, and the version rule it carries: which
--- server a project gets is decided by the TypeScript it depends on, because
--- `tsc --lsp` *is* that compiler.
local adapters = require('rift.adapters.lsp')
local javascript = require('rift.languages.javascript')
local languages = require('rift.languages')
local provision = require('rift.provision')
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

--- Fake `vim.system`: answers the `node` probe, and the same probe run on
--- rift's own Node (`/opt/rift/node`) when `rift_node` says how; 127 for
--- anything else, which is docker saying the entrypoint is not in the image.
---@param opts { node: table?, rift_node: table? }
local function stub_system(opts)
  local original = vim.system
  local calls = {}

  vim.system = function(argv, sopts)
    calls[#calls + 1] = { argv = argv, opts = sopts }
    local answer = (entrypoint(argv) == 'node' and opts.node)
      or (entrypoint(argv) == '/opt/rift/node' and opts.rift_node)
    if answer then
      return {
        wait = function()
          return { code = answer.code or 0, stdout = answer.stdout or '', stderr = '' }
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
  local cache, original_cache_dir, original_node, restore, root, _
  --- What `provision.node` answers: unavailable unless a test says, so no
  --- test downloads a Node.
  local rift_node

  before_each(function()
    rift_node = nil
    original_node = provision.node
    provision.node = function()
      if rift_node then
        return rift_node, nil
      end
      return nil, 'stubbed: no Node for rift'
    end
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
    provision.node = original_node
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

    it("asks rift's own Node when the image has none", function()
      -- `ts_ls` runs on rift's Node, so an image without one is no reason
      -- not to know which TypeScript the project is on.
      root = project({ ['package.json'] = '{}', ['tsconfig.json'] = '{}' })
      rift_node = '/opt/rift/node'
      local calls
      calls, restore = stub_system({ rift_node = { stdout = '5.8.3\n' } })

      local resolved = languages.resolve(cfg(), APP, root, 'javascript')

      assert.equals('5.8.3', resolved.info.typescript)
      assert.is_false(resolved.info.node, 'the image still has no node of its own')
      assert.equals('node', entrypoint(calls[1].argv))
      assert.equals('/opt/rift/node', entrypoint(calls[2].argv))
    end)

    it("does not fetch rift's Node when the image has its own", function()
      root = project({ ['package.json'] = '{}' })
      local fetched = false
      provision.node = function()
        fetched = true
        return '/opt/rift/node', nil
      end
      _, restore = stub_system({ node = { code = 1 } })

      languages.resolve(cfg(), APP, root, 'javascript')

      assert.is_false(fetched, 'a node that answered (even "not installed") is the answer')
    end)

    it("learns nothing, and does not throw, when rift's Node cannot be had either", function()
      root = project({ ['package.json'] = '{}', ['tsconfig.json'] = '{}' })
      local calls
      calls, restore = stub_system({})

      local resolved = languages.resolve(cfg(), APP, root, 'javascript')

      assert.is_nil(resolved.info.typescript)
      assert.is_false(resolved.info.node)
      assert.equals(1, #calls, 'nothing to run the second probe with')
    end)
  end)

  describe('the saved TypeScript answer', function()
    --- A container that bind-mounts the project, `node_modules` and all.
    local function bound(over)
      return vim.tbl_extend('force', APP, {
        mounts = { { type = 'bind', source = root, destination = '/app' } },
      }, over or {})
    end

    --- What the probe prints for a TypeScript in the project's own
    --- `node_modules`: the version, then the file it read.
    local function found(version)
      return { stdout = version .. '\n' .. root .. '/node_modules/typescript/package.json\n' }
    end

    --- A later Neovim: nothing memoised, only what was saved on disk.
    local function next_session()
      languages.forget()
    end

    local function installed(version)
      return project({
        ['package.json'] = '{}',
        ['node_modules/typescript/package.json'] = '{"version":"' .. version .. '"}',
      })
    end

    it('asks the image nothing in a later session', function()
      root = installed('7.0.2')
      local calls
      calls, restore = stub_system({ node = found('7.0.2') })

      assert.equals('7.0.2', languages.resolve(cfg(), bound(), root, 'javascript').info.typescript)
      next_session()
      local resolved = languages.resolve(cfg(), bound(), root, 'javascript')

      assert.equals(1, #calls)
      assert.equals('7.0.2', resolved.info.typescript)
      assert.is_true(resolved.info.node)
      assert.is_true(resolved.info.asked)
    end)

    it('asks again once the TypeScript it read has changed', function()
      root = installed('5.8.3')
      _, restore = stub_system({ node = found('5.8.3') })
      languages.resolve(cfg(), bound(), root, 'javascript')
      next_session()

      -- `npm install typescript@7` rewrites the file.
      vim.fn.writefile(
        { '{"version":"7.0.2","x":1}' },
        root .. '/node_modules/typescript/package.json'
      )
      restore()
      local calls
      calls, restore = stub_system({ node = found('7.0.2') })
      local resolved = languages.resolve(cfg(), bound(), root, 'javascript')

      assert.equals(1, #calls)
      assert.equals('7.0.2', resolved.info.typescript)
    end)

    it('saves "no TypeScript" too, until something is installed', function()
      -- A Python project with a `package.json` for its front-end tooling:
      -- the probe ran on every start, though nothing is TypeScript.
      root = project({ ['package.json'] = '{}' })
      local calls
      calls, restore = stub_system({ node = { code = 1 } })
      languages.resolve(cfg(), bound(), root, 'javascript')
      next_session()
      local again = languages.resolve(cfg(), bound(), root, 'javascript')
      assert.equals(1, #calls)
      assert.is_nil(again.info.typescript)
      assert.is_true(again.info.asked)

      next_session()
      vim.fn.mkdir(root .. '/node_modules/typescript', 'p')
      languages.resolve(cfg(), bound(), root, 'javascript')
      assert.equals(2, #calls)
    end)

    it('probes every time when node_modules is on a volume', function()
      -- `npm install` in the container changes it, and the host never sees.
      root = installed('7.0.2')
      local calls
      calls, restore = stub_system({ node = found('7.0.2') })
      local app = bound({
        mounts = {
          { type = 'bind', source = root, destination = '/app' },
          { type = 'volume', name = 'nm', destination = '/app/node_modules' },
        },
      })

      languages.resolve(cfg(), app, root, 'javascript')
      next_session()
      languages.resolve(cfg(), app, root, 'javascript')

      assert.equals(2, #calls)
    end)

    it('probes every time when a parent of the project is mounted as well', function()
      -- A TypeScript hoisted above the root could appear without the
      -- project's files changing.
      root = installed('7.0.2')
      local calls
      calls, restore = stub_system({ node = found('7.0.2') })
      local app = bound({
        mounts = { { type = 'bind', source = vim.fs.dirname(root), destination = '/repo' } },
      })

      languages.resolve(cfg(), app, root, 'javascript')
      next_session()
      languages.resolve(cfg(), app, root, 'javascript')

      assert.equals(2, #calls)
    end)

    it('probes every time with NODE_PATH set, or a TypeScript outside the project', function()
      root = installed('7.0.2')
      local calls
      calls, restore = stub_system({ node = found('7.0.2') })
      local node_path = bound({ env = { 'PATH=/usr/bin', 'NODE_PATH=/opt/lib' } })
      languages.resolve(cfg(), node_path, root, 'javascript')
      next_session()
      languages.resolve(cfg(), node_path, root, 'javascript')
      assert.equals(2, #calls)

      restore()
      calls, restore =
        stub_system({ node = { stdout = '7.0.2\n/usr/lib/node_modules/typescript/package.json' } })
      next_session()
      languages.resolve(cfg(), bound(), root, 'javascript')
      next_session()
      languages.resolve(cfg(), bound(), root, 'javascript')
      assert.equals(2, #calls)
    end)

    it('saves nothing docker could not answer', function()
      root = installed('7.0.2')
      local calls
      calls, restore = stub_system({ node = { code = 125 } })

      languages.resolve(cfg(), bound(), root, 'javascript')
      next_session()
      languages.resolve(cfg(), bound(), root, 'javascript')

      assert.equals(2, #calls)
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

    it("mounts each workspace package's own node_modules at its host path too", function()
      -- A pnpm workspace in compose: the root's node_modules and each
      -- package's on a volume of its own. Without the second mount a
      -- package's own dependencies do not resolve.
      root = project({})
      _, restore = stub_system({ node = { stdout = '5.8.3' } })
      local app = vim.tbl_extend('force', APP, {
        mounts = {
          { type = 'bind', source = root, destination = '/app' },
          { type = 'volume', name = 'b_nm', destination = '/app/packages/b/node_modules' },
          { type = 'volume', name = 'root_nm', destination = '/app/node_modules' },
          { type = 'volume', name = 'a_nm', destination = '/app/packages/a/node_modules' },
        },
      })

      local resolved = languages.resolve(cfg(), app, root, 'javascript')

      assert.same({
        { volume = 'root_nm', dst = root .. '/node_modules' },
        { volume = 'a_nm', dst = root .. '/packages/a/node_modules' },
        { volume = 'b_nm', dst = root .. '/packages/b/node_modules' },
      }, resolved.info.extra_mounts)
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

    describe("a workspace package's own", function()
      local ROOT = '/Users/me/ws'

      it('is found under the bind mount, by the host path it belongs at', function()
        local app = vim.tbl_extend('force', APP, {
          mounts = {
            { type = 'bind', source = ROOT, destination = '/app' },
            { type = 'volume', name = 'a_nm', destination = '/app/packages/a/node_modules' },
          },
        })

        local nm = javascript.node_modules(app, ROOT)

        assert.is_nil(nm.volume, "a package's node_modules is not the root's")
        assert.same({
          {
            volume = 'a_nm',
            destination = '/app/packages/a/node_modules',
            host = ROOT .. '/packages/a/node_modules',
          },
        }, nm.nested)
      end)

      it('is handled like a volume when it is bind-mounted from elsewhere', function()
        local app = vim.tbl_extend('force', APP, {
          mounts = {
            { type = 'bind', source = ROOT, destination = '/app' },
            {
              type = 'bind',
              source = '/Users/me/nm-a',
              destination = '/app/packages/a/node_modules',
              rw = false,
            },
          },
        })

        assert.same({
          {
            source = '/Users/me/nm-a',
            destination = '/app/packages/a/node_modules',
            host = ROOT .. '/packages/a/node_modules',
            readonly = true,
          },
        }, javascript.node_modules(app, ROOT).nested)
      end)

      it('is found under the workdir when nothing bind-mounts the project', function()
        local app = vim.tbl_extend('force', APP, {
          workdir = '/src',
          mounts = {
            { type = 'volume', name = 'a_nm', destination = '/src/packages/a/node_modules' },
          },
        })

        local nested = javascript.node_modules(app, ROOT).nested
        assert.equals(1, #nested)
        assert.equals(ROOT .. '/packages/a/node_modules', nested[1].host)
      end)

      it("leaves out another service's, outside the project", function()
        local app = vim.tbl_extend('force', APP, {
          mounts = {
            { type = 'bind', source = ROOT, destination = '/app' },
            { type = 'bind', source = '/Users/me/other', destination = '/other' },
            { type = 'volume', name = 'o_nm', destination = '/other/pkg/node_modules' },
            { type = 'volume', name = 'x_nm', destination = '/elsewhere/node_modules' },
          },
        })

        assert.same({}, javascript.node_modules(app, ROOT).nested)
      end)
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
    local TS_PROJECT = { ['package.json'] = '{}', ['tsconfig.json'] = '{}' }

    ---@param ts string? what the project's `typescript` answers, nil for none
    ---@param files table?
    ---@param app_for (fun(root: string): table)? the app, given the project root
    ---@return rift.lsp.Decision
    local function decide(ts, files, app_for)
      root = project(files or { ['package.json'] = '{}' })
      _, restore = stub_system({ node = ts and { stdout = ts } or { code = 1 } })
      adapters.forget()
      local app = app_for and app_for(root) or APP
      return adapters.select(cfg(), 'javascript', { app = app, root = root })
    end

    ---@return string[]
    local function servers_for(ts, files, app_for)
      return decide(ts, files, app_for).servers
    end

    --- An app that bind-mounts the project, so "nothing found" means
    --- "nothing installed" rather than "out of reach".
    local function bound(r)
      return vim.tbl_extend('force', APP, {
        mounts = { { type = 'bind', source = r, destination = '/app' } },
      })
    end

    it('gives TypeScript 7 the native server, and says nothing about it', function()
      local d = decide('7.0.2')
      assert.same({ 'tsc' }, d.servers)
      assert.is_nil(d.note)
    end)

    it('gives TypeScript 5 ts_ls, because `--lsp` arrived in 7', function()
      assert.same({ 'ts_ls' }, servers_for('5.8.3'))
    end)

    it('gives TypeScript 6 ts_ls too', function()
      assert.same({ 'ts_ls' }, servers_for('6.0.0'))
    end)

    it('says why it chose ts_ls, as information', function()
      local note = decide('5.8.3').note
      assert.equals('info', note.level)
      assert.is_truthy(note.message:find('TypeScript 5.8.3', 1, true), note.message)
      assert.is_truthy(note.message:find('ts_ls', 1, true), note.message)
    end)

    it('gives a plain JavaScript project the native server', function()
      assert.same({ 'tsc' }, servers_for(nil, { ['package.json'] = '{}' }))
    end)

    it(
      "credits a plain JavaScript project's server to rift's default, not its toolchain",
      function()
        -- No TypeScript and no tsconfig.json: the project said nothing, so
        -- `:checkhealth` must not say its toolchain chose `tsc` (Django's
        -- package.json is the shape that showed it).
        local d = decide(nil, { ['package.json'] = '{}' })

        assert.same({ 'tsc' }, d.servers)
        assert.equals('default', d.source)
        assert.is_nil(d.note)
      end
    )

    it('still credits the project when its own TypeScript decided', function()
      assert.equals('rule', decide('7.0.2').source)
      assert.equals('rule', decide('5.8.3').source)
    end)

    it('attaches nothing to a TypeScript project with no TypeScript to run', function()
      -- `ts_ls` will not start without the project's own TypeScript, and
      -- `tsc` would check a project on an unknown older one against 7. The
      -- static default must not stand in for that decision.
      local d = decide(nil, TS_PROJECT, bound)

      assert.same({}, d.servers)
      assert.equals('rule', d.source)
      assert.equals('warn', d.note.level)
      assert.is_truthy(d.note.message:find('no TypeScript server', 1, true), d.note.message)
      assert.is_truthy(d.note.message:find('tsconfig.json', 1, true), d.note.message)
    end)

    it('tells a project with nothing installed to install it', function()
      local advice = table.concat(decide(nil, TS_PROJECT, bound).note.advice, '\n')

      assert.is_truthy(advice:find('install', 1, true), advice)
      assert.is_truthy(advice:find('run.extra_args', 1, true), advice)
    end)

    it('tells a project whose node_modules lacks typescript to add it', function()
      local files = vim.tbl_extend('force', TS_PROJECT, { ['node_modules/x/package.json'] = '{}' })
      local advice = table.concat(decide(nil, files).note.advice, '\n')

      assert.is_truthy(advice:find('`typescript`', 1, true), advice)
      assert.is_nil(advice:find('run.extra_args', 1, true), advice)
    end)

    it('names the mounts, not run.extra_args, when nothing mounts the project', function()
      -- The baked-in shape: no `docker run` flag reaches an image layer.
      local advice = table.concat(decide(nil, TS_PROJECT).note.advice, '\n')

      assert.is_truthy(advice:find('bind-mount', 1, true), advice)
      assert.is_truthy(advice:find('volume', 1, true), advice)
      assert.is_nil(advice:find('run.extra_args', 1, true), advice)
    end)

    it('says so when it could not ask at all', function()
      -- No `node` in the image, and none of rift's to be had.
      root = project(TS_PROJECT)
      _, restore = stub_system({})
      adapters.forget()

      local d = adapters.select(cfg(), 'javascript', { app = bound(root), root = root })

      assert.same({}, d.servers)
      assert.is_truthy(table.concat(d.note.advice, '\n'):find('node', 1, true))
    end)

    it('picks exactly one checker, never a list', function()
      assert.equals(1, #servers_for('7.0.2'))
      assert.equals(1, #servers_for('5.8.3'))
    end)

    it('is overridden by an explicit .rift.json entry', function()
      root = project({ ['package.json'] = '{}' })
      _, restore = stub_system({ node = { stdout = '7.0.2' } })
      adapters.forget()

      local c = cfg()
      c.adapters = { lsp = { servers = { javascript = { 'ts_ls', 'tsc' } } } }

      local d = adapters.select(c, 'javascript', { app = APP, root = root })
      assert.same({ 'ts_ls', 'tsc' }, d.servers)
      assert.is_nil(d.note, 'an explicit list is a decision, not something to explain')
    end)

    it('gives a plain JavaScript project the native server when it cannot ask', function()
      -- `tsc` needs no runtime, and nothing pins an older TypeScript.
      root = project({ ['package.json'] = '{}' })
      _, restore = stub_system({})
      adapters.forget()

      assert.same({ 'tsc' }, adapters.for_language(cfg(), 'javascript', { app = APP, root = root }))
    end)

    it('does not probe when no context is supplied', function()
      local calls
      calls, restore = stub_system({ node = { stdout = '7.0.2' } })
      adapters.forget()

      local servers = adapters.for_language(cfg(), 'javascript')

      assert.same({ 'tsc' }, servers, 'the static default should be used')
      assert.equals(0, #calls, 'a context-free lookup started a container')
    end)
  end)
end)
