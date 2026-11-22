local container = require('rift.container')
local H = require('tests.helpers')

local function read_fixture(name)
  return table.concat(vim.fn.readfile('tests/fixtures/' .. name), '\n')
end

--- Fake `vim.system`: given a list of `{ match = fn(argv), stdout, code, stderr }`
--- handlers, dispatch on argv and return a `:wait()`-able stub. Errors on any
--- argv nothing matches, so an untested docker call fails loudly.
---@param handlers table[]
---@return function restore
local function stub_docker(handlers)
  local original = vim.system
  vim.system = function(argv)
    for _, h in ipairs(handlers) do
      if h.match(argv) then
        return {
          wait = function()
            return { code = h.code or 0, stdout = h.stdout or '', stderr = h.stderr or '' }
          end,
        }
      end
    end
    error('unexpected docker invocation: ' .. table.concat(argv, ' '))
  end
  return function()
    vim.system = original
  end
end

local function is_inspect(argv)
  return argv[2] == 'inspect'
end

local function is_image_inspect(argv)
  return argv[2] == 'image' and argv[3] == 'inspect'
end

local function is_compose_ps(argv)
  return argv[2] == 'compose' and argv[3] == 'ps'
end

local function is_ps(argv)
  return argv[2] == 'ps'
end

local PLATFORM_HANDLER = { match = is_image_inspect, stdout = 'linux/arm64\n' }

local scratch_dir = H.scratch

local cfg = { docker = { bin = 'docker', args = {} } }

describe('rift.container', function()
  describe('inspect()', function()
    it('parses every field of the app table from a running-container fixture', function()
      local restore = stub_docker({
        { match = is_inspect, stdout = read_fixture('inspect_running.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.inspect(cfg, 'myapp-app-1')
      restore()

      assert.is_nil(err)
      assert.equals('3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c', app.id)
      assert.equals('myapp-app-1', app.name)
      -- image is always the sha, never the tag
      assert.is_true(vim.startswith(app.image, 'sha256:'))
      assert.equals('myapp:latest', app.image_ref)
      assert.is_true(app.running)
      assert.equals('1000:1000', app.user)
      assert.same({
        'PATH=/usr/local/bin:/usr/bin:/bin',
        'PYTHONUNBUFFERED=1',
        'VIRTUAL_ENV=/opt/venv',
      }, app.env)
      assert.equals('/app', app.workdir)
      assert.same({
        { type = 'bind', source = '/Users/me/proj', destination = '/app', rw = true },
        {
          type = 'volume',
          name = 'myapp_node_modules',
          source = '/var/lib/docker/volumes/myapp_node_modules/_data',
          destination = '/app/node_modules',
          rw = true,
        },
      }, app.mounts)
      assert.same({ project = 'myapp', service = 'app' }, app.compose)
      assert.equals('linux/arm64', app.platform)
    end)

    it('reports running = false for a stopped container, without erroring', function()
      local restore = stub_docker({
        { match = is_inspect, stdout = read_fixture('inspect_stopped.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.inspect(cfg, 'myapp-worker-1')
      restore()

      assert.is_nil(err)
      assert.is_false(app.running)
    end)

    it('leaves compose nil for a container with no compose labels', function()
      local restore = stub_docker({
        { match = is_inspect, stdout = read_fixture('inspect_no_compose.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.inspect(cfg, 'plain-run')
      restore()

      assert.is_nil(err)
      assert.is_nil(app.compose)
    end)

    it('returns nil, err when docker inspect fails', function()
      local restore = stub_docker({
        { match = is_inspect, code = 1, stderr = 'Error: No such object: missing' },
      })

      local app, err = container.inspect(cfg, 'missing')
      restore()

      assert.is_nil(app)
      assert.is_not_nil(err)
    end)
  end)

  -- Docker Desktop's daemon stores every bind as `/host_mnt/<host path>`
  -- and its proxy rewrites it back, but not always: with a bind and a
  -- second `-v` it sometimes stores them swapped and misses the bind, and a
  -- container created past the proxy (its raw socket, or an explicit
  -- `/host_mnt/...` source) has nothing to rewrite from. Measured
  -- 2026-10-29 by Claude Code.
  describe('a bind source with Docker Desktop /host_mnt prefix', function()
    --- Paths the stubbed `vim.uv.fs_stat` reports: `true` exists, `false`
    --- does not; any other path asks the real filesystem.
    local fake, original_fs_stat

    before_each(function()
      fake = {}
      original_fs_stat = vim.uv.fs_stat
      vim.uv.fs_stat = function(p, ...)
        if fake[p] ~= nil then
          return fake[p] and { type = 'directory' } or nil
        end
        return original_fs_stat(p, ...)
      end
    end)

    after_each(function()
      vim.uv.fs_stat = original_fs_stat
    end)

    --- `docker inspect` output for one container with these mounts.
    ---@param mounts table[]
    ---@return string
    local function inspect_with(mounts)
      local one = vim.json.decode(read_fixture('inspect_no_compose.json'))[1]
      one.Mounts = mounts
      return vim.json.encode({ one })
    end

    --- The `source` of each of `mounts` after `container.inspect`.
    ---@param mounts table[]
    ---@return string[]
    local function sources(mounts)
      local restore = stub_docker({
        { match = is_inspect, stdout = inspect_with(mounts) },
        PLATFORM_HANDLER,
      })
      local app = assert(container.inspect(cfg, 'plain-run'))
      restore()
      return vim.tbl_map(function(m)
        return m.source
      end, app.mounts)
    end

    local function bind(source)
      return { Type = 'bind', Source = source, Destination = '/app', RW = true }
    end

    it('strips the prefix when only the host path exists, as on macOS', function()
      fake['/host_mnt/Users/me/proj'] = false
      fake['/Users/me/proj'] = true

      assert.same({ '/Users/me/proj' }, sources({ bind('/host_mnt/Users/me/proj') }))
    end)

    it('strips it the same way for a Linux-shaped host path', function()
      -- Whether Docker Desktop for Linux reports `/host_mnt` is unknown;
      -- if it does, this is what it looks like.
      fake['/host_mnt/home/me/proj'] = false
      fake['/home/me/proj'] = true

      assert.same({ '/home/me/proj' }, sources({ bind('/host_mnt/home/me/proj') }))
    end)

    it('keeps a /host_mnt directory that exists on this host, as on a native engine', function()
      fake['/host_mnt/data'] = true
      fake['/data'] = true

      assert.same({ '/host_mnt/data' }, sources({ bind('/host_mnt/data') }))
    end)

    it('keeps the source when neither path exists, so nothing is guessed', function()
      fake['/host_mnt/gone'] = false
      fake['/gone'] = false

      assert.same({ '/host_mnt/gone' }, sources({ bind('/host_mnt/gone') }))
    end)

    it('leaves a look-alike prefix and a bare /host_mnt alone', function()
      fake['/host_mntx/Users/me/proj'] = false
      fake['/Users/me/proj'] = true
      fake['/host_mnt'] = false

      assert.same(
        { '/host_mntx/Users/me/proj', '/host_mnt' },
        sources({ bind('/host_mntx/Users/me/proj'), bind('/host_mnt') })
      )
    end)

    it("never touches a volume's source", function()
      fake['/host_mnt/var/lib/docker/volumes/nm/_data'] = false
      fake['/var/lib/docker/volumes/nm/_data'] = true

      assert.same(
        { '/host_mnt/var/lib/docker/volumes/nm/_data' },
        sources({
          {
            Type = 'volume',
            Name = 'nm',
            Source = '/host_mnt/var/lib/docker/volumes/nm/_data',
            Destination = '/app/node_modules',
            RW = true,
          },
        })
      )
    end)

    it('finds the project mount, so discovery binds the container', function()
      fake['/host_mnt/Users/me/proj'] = false
      fake['/Users/me/proj'] = true
      local restore = stub_docker({
        { match = is_ps, stdout = '6c7d8e9f0a1b\n' },
        { match = is_inspect, stdout = inspect_with({ bind('/host_mnt/Users/me/proj') }) },
        PLATFORM_HANDLER,
      })

      local app, err = container.discover(cfg, '/Users/me/proj')
      restore()

      assert.is_nil(err)
      assert.equals('plain-run', app.name)
      local m = assert(container.project_mount(app, '/Users/me/proj'))
      assert.equals('/Users/me/proj', m.source)
    end)
  end)

  -- compose takes a bind's source from the shell's `$PWD`, so a stack
  -- started from `~/Projects/app` stores that spelling even when the
  -- directory is `~/projects/app` on disk. macOS accepts both; Neovim's
  -- `getcwd()` and buffer names are always the on-disk spelling, and a
  -- string comparison of the two never matches.
  describe("a bind source spelled differently from the host's filesystem", function()
    --- Paths the stubbed `vim.uv.fs_realpath` resolves (`false`: not on
    --- this host); any other path asks the real filesystem.
    local real, original_realpath

    before_each(function()
      real = {}
      original_realpath = vim.uv.fs_realpath
      vim.uv.fs_realpath = function(p, ...)
        if real[p] ~= nil then
          return real[p] or nil
        end
        return original_realpath(p, ...)
      end
    end)

    after_each(function()
      vim.uv.fs_realpath = original_realpath
    end)

    local function inspect_with(mounts)
      local one = vim.json.decode(read_fixture('inspect_no_compose.json'))[1]
      one.Mounts = mounts
      return vim.json.encode({ one })
    end

    local function bind(source)
      return { Type = 'bind', Source = source, Destination = '/app', RW = true }
    end

    local function inspected(mounts)
      local restore = stub_docker({
        { match = is_inspect, stdout = inspect_with(mounts) },
        PLATFORM_HANDLER,
      })
      local app = assert(container.inspect(cfg, 'plain-run'))
      restore()
      return app
    end

    it('reads the source back in the spelling the filesystem has', function()
      real['/Users/me/Projects/app'] = '/Users/me/projects/app'

      local app = inspected({ bind('/Users/me/Projects/app') })

      assert.equals('/Users/me/projects/app', app.mounts[1].source)
    end)

    it("finds the project mount from Neovim's spelling of the root", function()
      real['/Users/me/Projects/app'] = '/Users/me/projects/app'

      local app = inspected({ bind('/Users/me/Projects/app') })

      local m = assert(container.project_mount(app, '/Users/me/projects/app'))
      assert.equals('/Users/me/projects/app', m.source)
    end)

    it('keeps a source this host does not have, such as a path inside the VM', function()
      real['/opt/vm-only'] = false

      local app = inspected({ bind('/opt/vm-only') })

      assert.equals('/opt/vm-only', app.mounts[1].source)
    end)

    it('respells a source after stripping /host_mnt', function()
      real['/Users/me/Projects/app'] = '/Users/me/projects/app'
      local original_fs_stat = vim.uv.fs_stat
      vim.uv.fs_stat = function(p, ...)
        if p == '/host_mnt/Users/me/Projects/app' then
          return nil
        elseif p == '/Users/me/Projects/app' then
          return { type = 'directory' }
        end
        return original_fs_stat(p, ...)
      end

      local ok, app = pcall(inspected, { bind('/host_mnt/Users/me/Projects/app') })
      vim.uv.fs_stat = original_fs_stat

      assert(ok, app)
      assert.equals('/Users/me/projects/app', app.mounts[1].source)
    end)

    it('resolves a symlinked source to the directory it names, as getcwd() does', function()
      local dir = scratch_dir()
      vim.fn.mkdir(dir .. '/real', 'p')
      assert(vim.uv.fs_symlink(dir .. '/real', dir .. '/link'))

      local app = inspected({ bind(dir .. '/link') })

      assert.equals(original_realpath(dir .. '/real'), app.mounts[1].source)
    end)

    describe('and a root reached through the same symlink', function()
      --- `<dir>/link -> <dir>/real`, the project at `<dir>/real/app`, and
      --- the root as `nvim <dir>/link/app/main.go` spells it.
      local dir, root

      before_each(function()
        dir = scratch_dir()
        vim.fn.mkdir(dir .. '/real/app', 'p')
        assert(vim.uv.fs_symlink(dir .. '/real', dir .. '/link'))
        root = dir .. '/link/app'
      end)

      after_each(function()
        vim.fn.delete(dir, 'rf')
      end)

      local function resolved(mounts)
        local restore = stub_docker({
          { match = is_inspect, stdout = inspect_with(mounts) },
          PLATFORM_HANDLER,
        })
        local named = vim.tbl_extend('force', cfg, { container = { name = 'plain-run' } })
        local app, err = container.resolve(named, root)
        restore()
        return assert(app, err and err.message)
      end

      it('still finds the project mount', function()
        local app = inspected({ bind(root) })

        assert.is_truthy(container.project_mount(app, root))
      end)

      it("gives the app the root's spelling, so its paths map to Neovim's buffers", function()
        assert.equals(root, resolved({ bind(root) }).mounts[1].source)
      end)

      it("respells a source above the root, and one below it, the root's way", function()
        local app = resolved({
          { Type = 'bind', Source = dir .. '/link', Destination = '/w', RW = true },
          { Type = 'bind', Source = root .. '/src', Destination = '/w/app/src', RW = true },
        })

        assert.equals(dir .. '/link', app.mounts[1].source)
        assert.equals(root .. '/src', app.mounts[2].source)
        assert.is_truthy(container.project_mount(app, root))
      end)

      it('leaves a source outside the project as the filesystem spells it', function()
        vim.fn.mkdir(dir .. '/real/other', 'p')

        local app = resolved({ bind(dir .. '/link/other') })

        assert.equals(original_realpath(dir .. '/real/other'), app.mounts[1].source)
      end)
    end)

    it("never touches a volume's source", function()
      real['/var/lib/docker/volumes/nm/_data'] = '/elsewhere'

      local app = inspected({
        {
          Type = 'volume',
          Name = 'nm',
          Source = '/var/lib/docker/volumes/nm/_data',
          Destination = '/app/node_modules',
          RW = true,
        },
      })

      assert.equals('/var/lib/docker/volumes/nm/_data', app.mounts[1].source)
    end)
  end)

  describe('discover() — explicit binding', function()
    it('binds by compose_service', function()
      local explicit_cfg =
        vim.tbl_deep_extend('force', cfg, { container = { compose_service = 'app' } })
      local root = scratch_dir()

      local restore = stub_docker({
        { match = is_compose_ps, stdout = read_fixture('compose_ps_array.json') },
        { match = is_inspect, stdout = read_fixture('inspect_running.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.discover(explicit_cfg, root)
      restore()
      vim.fn.delete(root, 'rf')

      assert.is_nil(err)
      assert.equals('myapp-app-1', app.name)
    end)

    it('says Docker is not running, rather than that the container is missing', function()
      local restore = stub_docker({
        {
          match = is_inspect,
          code = 1,
          stderr = 'Cannot connect to the Docker daemon at unix:///var/run/docker.sock. '
            .. 'Is the docker daemon running?',
        },
      })
      local bound = vim.tbl_extend('force', cfg, { container = { name = 'myapp-app-1' } })

      local app, err = container.discover(bound, scratch_dir())
      restore()

      assert.is_nil(app)
      assert.equals('docker', err.kind)
      assert.is_truthy(err.message:find("Docker isn't running", 1, true))
      assert.is_nil(err.message:find('not found', 1, true))
    end)

    it('binds by name directly, skipping compose entirely', function()
      local explicit_cfg =
        vim.tbl_deep_extend('force', cfg, { container = { name = 'myapp-app-1' } })
      local root = scratch_dir()

      local restore = stub_docker({
        { match = is_inspect, stdout = read_fixture('inspect_running.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.discover(explicit_cfg, root)
      restore()
      vim.fn.delete(root, 'rf')

      assert.is_nil(err)
      assert.equals('myapp-app-1', app.name)
    end)

    it('returns kind = "none" when the named compose service is not in the project', function()
      local explicit_cfg =
        vim.tbl_deep_extend('force', cfg, { container = { compose_service = 'missing-service' } })
      local root = scratch_dir()

      local restore = stub_docker({
        { match = is_compose_ps, stdout = read_fixture('compose_ps_array.json') },
      })

      local app, err = container.discover(explicit_cfg, root)
      restore()
      vim.fn.delete(root, 'rf')

      assert.is_nil(app)
      assert.equals('none', err.kind)
    end)

    it('still binds a stopped explicit compose service (compose ps runs with --all)', function()
      local explicit_cfg =
        vim.tbl_deep_extend('force', cfg, { container = { compose_service = 'worker' } })
      local root = scratch_dir()

      local saw_all = false
      local restore = stub_docker({
        {
          match = function(argv)
            if is_compose_ps(argv) then
              saw_all = vim.list_contains(argv, '--all')
              return true
            end
            return false
          end,
          stdout = read_fixture('compose_ps_array.json'),
        },
        { match = is_inspect, stdout = read_fixture('inspect_stopped.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.discover(explicit_cfg, root)
      restore()
      vim.fn.delete(root, 'rf')

      assert.is_nil(err)
      assert.is_true(saw_all)
      assert.is_false(app.running)
    end)

    it('still binds a stopped explicit container by name (LSP can start from the image)', function()
      local explicit_cfg =
        vim.tbl_deep_extend('force', cfg, { container = { name = 'myapp-worker-1' } })
      local root = scratch_dir()

      local restore = stub_docker({
        { match = is_inspect, stdout = read_fixture('inspect_stopped.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.discover(explicit_cfg, root)
      restore()
      vim.fn.delete(root, 'rf')

      assert.is_nil(err)
      assert.is_false(app.running)
    end)

    it('prefers the running service when compose ps lists a stopped one first', function()
      local explicit_cfg =
        vim.tbl_deep_extend('force', cfg, { container = { compose_service = 'app' } })
      local inspected
      local restore = stub_docker({
        {
          match = is_compose_ps,
          stdout = vim.json.encode({
            { ID = 'old111', Service = 'app', State = 'exited' },
            { ID = 'new222', Service = 'app', State = 'running' },
          }),
        },
        {
          match = function(argv)
            if is_inspect(argv) then
              inspected = argv[3]
              return true
            end
            return false
          end,
          stdout = read_fixture('inspect_running.json'),
        },
        PLATFORM_HANDLER,
      })

      local _, err = container.resolve(explicit_cfg, scratch_dir())
      restore()

      assert.is_nil(err)
      assert.equals('new222', inspected)
    end)
  end)

  describe('resolve() — labels and id', function()
    local labelled = vim.tbl_deep_extend(
      'force',
      cfg,
      { container = { compose_service = 'app', compose_project = 'myapp' } }
    )

    --- Records every argv and which ref `docker inspect` was asked for.
    ---@param handlers table[]
    local function recording(handlers)
      local seen = { calls = {}, inspected = {} }
      local wrapped = {}
      for _, h in ipairs(handlers) do
        wrapped[#wrapped + 1] = vim.tbl_extend('force', h, {
          match = function(argv)
            if not h.match(argv) then
              return false
            end
            seen.calls[#seen.calls + 1] = argv
            if is_inspect(argv) then
              seen.inspected[#seen.inspected + 1] = argv[3]
            end
            return true
          end,
        })
      end
      return seen, stub_docker(wrapped)
    end

    local function label_ps(stdout, code)
      return {
        match = function(argv)
          return is_ps(argv) and vim.list_contains(argv, '-a')
        end,
        stdout = stdout,
        code = code,
      }
    end

    it('finds a compose service by its labels, with no compose file and no compose ps', function()
      local seen, restore = recording({
        label_ps('3f2a9c1b7e44\trunning\n'),
        { match = is_inspect, stdout = read_fixture('inspect_running.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.resolve(labelled, scratch_dir())
      restore()

      assert.is_nil(err)
      assert.equals('myapp-app-1', app.name)
      assert.same({ '3f2a9c1b7e44' }, seen.inspected)
      local ps = seen.calls[1]
      assert.is_true(vim.list_contains(ps, 'label=com.docker.compose.project=myapp'))
      assert.is_true(vim.list_contains(ps, 'label=com.docker.compose.service=app'))
      for _, argv in ipairs(seen.calls) do
        assert.is_false(is_compose_ps(argv), table.concat(argv, ' '))
      end
    end)

    it("hands back the app as rift's servers see it, binds moved onto a worktree", function()
      local _, restore = recording({
        label_ps('3f2a9c1b7e44\trunning\n'),
        { match = is_inspect, stdout = read_fixture('inspect_running.json') },
        PLATFORM_HANDLER,
      })
      local worktree = require('rift.worktree')
      local original = worktree.rebase
      local asked
      worktree.rebase = function(app, root)
        asked = root
        return vim.tbl_extend('force', app, { other_checkout = '/code/c-main' })
      end
      local root = scratch_dir()

      local app = container.resolve(labelled, root)
      worktree.rebase = original
      restore()

      assert.equals(root, asked)
      assert.equals('/code/c-main', app.other_checkout)
    end)

    it('prefers the running container when the labels match several', function()
      local seen, restore = recording({
        label_ps('old111\texited\nnew222\trunning\n'),
        { match = is_inspect, stdout = read_fixture('inspect_running.json') },
        PLATFORM_HANDLER,
      })

      local _, err = container.resolve(labelled, scratch_dir())
      restore()

      assert.is_nil(err)
      assert.same({ 'new222' }, seen.inspected)
    end)

    it('takes a stopped container when it is the only match', function()
      local seen, restore = recording({
        label_ps('old111\texited\n'),
        { match = is_inspect, stdout = read_fixture('inspect_stopped.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.resolve(labelled, scratch_dir())
      restore()

      assert.is_nil(err)
      assert.is_false(app.running)
      assert.same({ 'old111' }, seen.inspected)
    end)

    it('falls back to the name, then the id, when no container carries the labels', function()
      local bound = vim.tbl_deep_extend(
        'force',
        labelled,
        { container = { name = 'myapp-app-1', id = 'aaa111aaa111' } }
      )
      local seen, restore = recording({
        label_ps(''),
        {
          match = function(argv)
            return is_inspect(argv) and argv[3] == 'myapp-app-1'
          end,
          code = 1,
          stderr = 'Error: No such object: myapp-app-1',
        },
        {
          match = function(argv)
            return is_inspect(argv) and argv[3] == 'aaa111aaa111'
          end,
          stdout = read_fixture('inspect_running.json'),
        },
        PLATFORM_HANDLER,
      })

      local app, err = container.resolve(bound, scratch_dir())
      restore()

      assert.is_nil(err)
      assert.equals('myapp-app-1', app.name)
      assert.same({ 'myapp-app-1', 'aaa111aaa111' }, seen.inspected)
      -- A compose project is known, so `docker compose ps` in the root
      -- could only answer for a different project.
      for _, argv in ipairs(seen.calls) do
        assert.is_false(is_compose_ps(argv), table.concat(argv, ' '))
      end
    end)

    it('names the service when nothing resolves', function()
      local _, restore = recording({ label_ps('') })

      local app, err = container.resolve(labelled, scratch_dir())
      restore()

      assert.is_nil(app)
      assert.equals('none', err.kind)
      assert.is_truthy(err.message:find('`app`', 1, true), err.message)
      assert.is_truthy(err.message:find('`myapp`', 1, true), err.message)
    end)

    it(
      'falls back from compose ps to the name for a file written before compose_project',
      function()
        local old = vim.tbl_deep_extend(
          'force',
          cfg,
          { container = { compose_service = 'app', name = 'myapp-app-1' } }
        )
        local seen, restore = recording({
          -- Compose finds no project file in the root.
          { match = is_compose_ps, code = 1, stderr = 'no configuration file provided: not found' },
          { match = is_inspect, stdout = read_fixture('inspect_running.json') },
          PLATFORM_HANDLER,
        })

        local app, err = container.resolve(old, scratch_dir())
        restore()

        assert.is_nil(err)
        assert.equals('myapp-app-1', app.name)
        assert.same({ 'myapp-app-1' }, seen.inspected)
      end
    )

    it('falls back from a service compose ps does not list to the name', function()
      local old = vim.tbl_deep_extend(
        'force',
        cfg,
        { container = { compose_service = 'gone', name = 'myapp-app-1' } }
      )
      local seen, restore = recording({
        { match = is_compose_ps, stdout = read_fixture('compose_ps_array.json') },
        { match = is_inspect, stdout = read_fixture('inspect_running.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.resolve(old, scratch_dir())
      restore()

      assert.is_nil(err)
      assert.equals('myapp-app-1', app.name)
      assert.same({ 'myapp-app-1' }, seen.inspected)
    end)

    it('says Docker is not running when compose ps cannot reach the daemon', function()
      local old = vim.tbl_deep_extend(
        'force',
        cfg,
        { container = { compose_service = 'app', name = 'myapp-app-1' } }
      )
      local _, restore = recording({
        {
          match = is_compose_ps,
          code = 1,
          stderr = 'Cannot connect to the Docker daemon at unix:///var/run/docker.sock. '
            .. 'Is the docker daemon running?',
        },
      })

      local app, err = container.resolve(old, scratch_dir())
      restore()

      assert.is_nil(app)
      assert.equals('docker', err.kind)
    end)

    it('resolves a binding that carries only an id', function()
      local bound = vim.tbl_deep_extend('force', cfg, { container = { id = 'aaa111aaa111' } })
      local seen, restore = recording({
        { match = is_inspect, stdout = read_fixture('inspect_running.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.resolve(bound, scratch_dir())
      restore()

      assert.is_nil(err)
      assert.equals('myapp-app-1', app.name)
      assert.same({ 'aaa111aaa111' }, seen.inspected)
    end)

    it('says a missing id may have been recreated', function()
      local bound =
        vim.tbl_deep_extend('force', cfg, { container = { id = 'aaa111aaa111bbb222bbb222' } })
      local _, restore = recording({
        {
          match = is_inspect,
          code = 1,
          stderr = 'Error: No such object: aaa111aaa111bbb222bbb222',
        },
      })

      local app, err = container.resolve(bound, scratch_dir())
      restore()

      assert.is_nil(app)
      assert.equals('none', err.kind)
      assert.is_truthy(err.message:find('aaa111aaa111 not found', 1, true), err.message)
      assert.is_nil(err.message:find('bbb222', 1, true), err.message)
      assert.is_truthy(err.message:find(':RiftInit', 1, true), err.message)
    end)

    it('is what discover() uses for an id-only binding too', function()
      local bound = vim.tbl_deep_extend('force', cfg, { container = { id = 'aaa111aaa111' } })
      local seen, restore = recording({
        { match = is_inspect, stdout = read_fixture('inspect_running.json') },
        PLATFORM_HANDLER,
      })

      local _, err = container.discover(bound, scratch_dir())
      restore()

      assert.is_nil(err)
      assert.same({ 'aaa111aaa111' }, seen.inspected)
    end)
  end)

  describe('discover() — compose auto-detect', function()
    local function with_compose_file(fn)
      local root = scratch_dir()
      local fd = io.open(root .. '/docker-compose.yml', 'w')
      fd:write('services:\n  app:\n    image: myapp:latest\n')
      fd:close()
      local ok, err = pcall(fn, root)
      vim.fn.delete(root, 'rf')
      if not ok then
        error(err, 0)
      end
    end

    for _, name in ipairs({
      'docker-compose.yml',
      'docker-compose.yaml',
      'compose.yml',
      'compose.yaml',
    }) do
      it('recognises ' .. name, function()
        local root = scratch_dir()
        vim.fn.writefile({ 'services: {}' }, root .. '/' .. name)
        local asked = false
        local restore = stub_docker({
          {
            match = function(argv)
              asked = asked or is_compose_ps(argv)
              return is_compose_ps(argv)
            end,
            stdout = '',
          },
          { match = is_ps, stdout = '' },
        })

        container.discover(cfg, root)
        restore()
        vim.fn.delete(root, 'rf')

        assert.is_true(asked)
      end)
    end

    it('binds the single running service (array output)', function()
      with_compose_file(function(root)
        local restore = stub_docker({
          { match = is_compose_ps, stdout = read_fixture('compose_ps_array.json') },
          { match = is_inspect, stdout = read_fixture('inspect_running.json') },
          PLATFORM_HANDLER,
        })

        local app, err = container.discover(cfg, root)
        restore()

        assert.is_nil(err)
        assert.equals('myapp-app-1', app.name)
      end)
    end)

    it('binds the single running service (NDJSON output)', function()
      with_compose_file(function(root)
        local restore = stub_docker({
          { match = is_compose_ps, stdout = read_fixture('compose_ps_ndjson.json') },
          { match = is_inspect, stdout = read_fixture('inspect_running.json') },
          PLATFORM_HANDLER,
        })

        local app, err = container.discover(cfg, root)
        restore()

        assert.is_nil(err)
        assert.equals('myapp-app-1', app.name)
      end)
    end)

    it('returns kind = "ambiguous" when several services are running', function()
      with_compose_file(function(root)
        local both_running = read_fixture('compose_ps_array.json'):gsub('"exited"', '"running"')
        local restore = stub_docker({
          { match = is_compose_ps, stdout = both_running },
        })

        local app, err = container.discover(cfg, root)
        restore()

        assert.is_nil(app)
        assert.equals('ambiguous', err.kind)
        assert.equals(2, #err.candidates)
      end)
    end)

    it('returns kind = "none" when compose ps prints nothing (no containers created)', function()
      with_compose_file(function(root)
        local restore = stub_docker({
          { match = is_compose_ps, stdout = '' },
        })

        local app, err = container.discover(cfg, root)
        restore()

        assert.is_nil(app)
        assert.equals('none', err.kind)
        assert.truthy(err.message:find(':RiftInit <container>', 1, true))
      end)
    end)

    it("names a running container of another checkout when a worktree's stack is not up", function()
      local scratch = scratch_dir()
      local main, wt = scratch .. '/c-main', scratch .. '/c-feat'
      local function git(dir, ...)
        local result = vim.system({ 'git', '-C', dir, ... }):wait()
        assert(result.code == 0, result.stderr)
      end
      vim.fn.mkdir(main, 'p')
      git(main, 'init', '-q', '-b', 'main')
      vim.fn.writefile({ 'services: {}' }, main .. '/compose.yml')
      git(main, 'add', '.')
      git(main, '-c', 'user.email=r@x.invalid', '-c', 'user.name=r', 'commit', '-q', '-m', 'i')
      git(main, 'worktree', 'add', '-q', wt, '-b', 'feat')

      local of_main = read_fixture('inspect_no_compose.json')
        :gsub('/plain%-run', '/c-main-app-1')
        :gsub('/Users/me/proj', main)
      local real_system = vim.system
      local restore = stub_docker({
        { match = is_compose_ps, stdout = '' },
        { match = is_ps, stdout = '6c7d8e9f0a1b\n' },
        { match = is_inspect, stdout = of_main },
      })
      local stubbed = vim.system
      vim.system = function(argv, ...)
        if argv[1] == 'git' then
          return real_system(argv, ...)
        end
        return stubbed(argv, ...)
      end

      local app, err = container.discover(cfg, wt)
      restore()
      vim.fn.delete(scratch, 'rf')

      assert.is_nil(app)
      assert.equals('none', err.kind)
      assert.truthy(err.message:find('`c-main-app-1` runs another checkout', 1, true))
      assert.truthy(err.message:find('`:RiftInit c-main-app-1` binds it', 1, true))
    end)

    it("never names rift's own containers as another checkout's app", function()
      local scratch = scratch_dir()
      local main, wt = scratch .. '/c-main', scratch .. '/c-feat'
      local function git(dir, ...)
        local result = vim.system({ 'git', '-C', dir, ... }):wait()
        assert(result.code == 0, result.stderr)
      end
      vim.fn.mkdir(main, 'p')
      git(main, 'init', '-q', '-b', 'main')
      vim.fn.writefile({ 'services: {}' }, main .. '/compose.yml')
      git(main, 'add', '.')
      git(main, '-c', 'user.email=r@x.invalid', '-c', 'user.name=r', 'commit', '-q', '-m', 'i')
      git(main, 'worktree', 'add', '-q', wt, '-b', 'feat')

      -- A Neovim open in the main checkout: its gopls mounts that checkout
      -- at its host path, as every tooling container does.
      local app = vim.json.decode(read_fixture('inspect_no_compose.json'))[1]
      app.Name = '/c-main-app-1'
      app.Mounts[1].Source = main
      local tooling = vim.deepcopy(app)
      tooling.Id = 'bbb'
      tooling.Name = '/rift-c-main-gopls-4242-ab12'
      tooling.Config.Labels = { ['rift.kind'] = 'lsp', ['rift.project'] = main }
      tooling.Mounts = { { Type = 'bind', Source = main, Destination = main, RW = true } }

      local real_system = vim.system
      local restore = stub_docker({
        { match = is_compose_ps, stdout = '' },
        { match = is_ps, stdout = 'bbb\n6c7d8e9f0a1b\n' },
        { match = is_inspect, stdout = vim.json.encode({ tooling, app }) },
      })
      local stubbed = vim.system
      vim.system = function(argv, ...)
        if argv[1] == 'git' then
          return real_system(argv, ...)
        end
        return stubbed(argv, ...)
      end

      local found, err = container.discover(cfg, wt)
      restore()
      vim.fn.delete(scratch, 'rf')

      assert.is_nil(found)
      assert.truthy(err.message:find('`c-main-app-1` runs another checkout', 1, true))
      assert.is_nil(err.message:find('rift-c-main-gopls', 1, true), err.message)
    end)

    it('returns kind = "stopped" when no service is running', function()
      with_compose_file(function(root)
        local none_running = read_fixture('compose_ps_array.json'):gsub('"running"', '"exited"')
        local restore = stub_docker({
          { match = is_compose_ps, stdout = none_running },
        })

        local app, err = container.discover(cfg, root)
        restore()

        assert.is_nil(app)
        assert.equals('stopped', err.kind)
      end)
    end)
  end)

  describe('discover() — bind-mount fallback', function()
    it('binds the single running container whose bind mount covers root', function()
      local root = '/Users/me/proj'
      local restore = stub_docker({
        { match = is_ps, stdout = '6c7d8e9f0a1b\n' },
        { match = is_inspect, stdout = read_fixture('inspect_no_compose.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.discover(cfg, root)
      restore()

      assert.is_nil(err)
      assert.equals('plain-run', app.name)
    end)

    it(
      'inspects every running container in one call, and the platform of candidates only',
      function()
        local root = '/Users/me/proj'
        local calls = {}
        local restore = stub_docker({
          { match = is_ps, stdout = 'aaa\nbbb\n' },
          {
            match = function(argv)
              if is_inspect(argv) then
                calls[#calls + 1] = argv
                return true
              end
              return false
            end,
            -- Two entries back, as `docker inspect a b` prints them; only the
            -- first mounts the project.
            stdout = (function()
              local one = vim.json.decode(read_fixture('inspect_no_compose.json'))[1]
              local other = vim.deepcopy(one)
              other.Id = 'bbb'
              other.Name = '/other'
              other.Mounts = {}
              return vim.json.encode({ one, other })
            end)(),
          },
          {
            match = function(argv)
              if is_image_inspect(argv) then
                calls[#calls + 1] = argv
                return true
              end
              return false
            end,
            stdout = 'linux/arm64\n',
          },
        })

        local app, err = container.discover(cfg, root)
        restore()

        assert.is_nil(err)
        assert.equals('plain-run', app.name)
        assert.equals('linux/arm64', app.platform)
        assert.equals(2, #calls)
        assert.same({ 'docker', 'inspect', 'aaa', 'bbb' }, calls[1])
        assert.equals('image', calls[2][2])
      end
    )

    it("binds the app, not rift's own containers that mount the project too", function()
      local root = '/Users/me/proj'
      -- Another Neovim already serves this project: its tooling container
      -- mounts the project at its host path.
      local app = vim.json.decode(read_fixture('inspect_no_compose.json'))[1]
      local tooling = vim.deepcopy(app)
      tooling.Id = 'bbb'
      tooling.Name = '/rift-proj-pyright-4242-ab12'
      tooling.Config.Labels = { ['rift.kind'] = 'lsp', ['rift.project'] = root }
      tooling.Mounts = { { Type = 'bind', Source = root, Destination = root, RW = true } }
      local restore = stub_docker({
        { match = is_ps, stdout = 'bbb\n6c7d8e9f0a1b\n' },
        { match = is_inspect, stdout = vim.json.encode({ tooling, app }) },
        PLATFORM_HANDLER,
      })

      local found, err = container.discover(cfg, root)
      restore()

      assert.is_nil(err)
      assert.equals('plain-run', found.name)
    end)

    it('returns kind = "none" when no running container mounts root', function()
      local root = '/Users/me/somewhere-else'
      local restore = stub_docker({
        { match = is_ps, stdout = '6c7d8e9f0a1b\n' },
        { match = is_inspect, stdout = read_fixture('inspect_no_compose.json') },
        PLATFORM_HANDLER,
      })

      local app, err = container.discover(cfg, root)
      restore()

      assert.is_nil(app)
      assert.equals('none', err.kind)
    end)

    it('says Docker is not running when docker ps cannot reach the daemon', function()
      local restore = stub_docker({
        {
          match = is_ps,
          code = 1,
          stderr = 'failed to connect to the docker API at unix:///tmp/x.sock; '
            .. 'check if the path is correct and if the daemon is running',
        },
      })

      local app, err = container.discover(cfg, scratch_dir())
      restore()

      assert.is_nil(app)
      assert.equals('docker', err.kind)
      assert.is_truthy(err.message:find("Docker isn't running", 1, true))
    end)

    it('returns kind = "none" when no containers are running at all', function()
      local root = '/Users/me/proj'
      local restore = stub_docker({
        { match = is_ps, stdout = '' },
      })

      local app, err = container.discover(cfg, root)
      restore()

      assert.is_nil(app)
      assert.equals('none', err.kind)
    end)
  end)

  describe('project_mount()', function()
    local app = {
      mounts = {
        { type = 'bind', source = '/Users/me/proj', destination = '/app', rw = true },
        { type = 'volume', name = 'x', destination = '/app/node_modules' },
      },
    }

    it('matches an exact root', function()
      local m = container.project_mount(app, '/Users/me/proj')
      assert.is_not_nil(m)
      assert.equals('/app', m.destination)
    end)

    it('matches when the mount source is a parent of root', function()
      local m = container.project_mount(app, '/Users/me/proj/subdir')
      assert.is_not_nil(m)
      assert.equals('/app', m.destination)
    end)

    it('returns nil when nothing covers root', function()
      local m = container.project_mount(app, '/Users/me/other')
      assert.is_nil(m)
    end)
  end)

  describe('shareable()', function()
    local original_has

    before_each(function()
      -- The check is macOS's: Linux has no VM in the way.
      original_has = vim.fn.has
      vim.fn.has = function(feature)
        if feature == 'linux' then
          return 0
        end
        return original_has(feature)
      end
    end)

    after_each(function()
      vim.fn.has = original_has
    end)

    it('returns nil for a path under a default Docker Desktop shared prefix', function()
      assert.is_nil(container.shareable('/Users/me/proj', 'docker-desktop'))
    end)

    it("warns about a path outside Docker Desktop's shared prefixes", function()
      local warning = container.shareable('/opt/proj', 'docker-desktop')
      assert.is_truthy(warning:find('/opt/proj', 1, true))
      assert.is_truthy(warning:find('Docker Desktop', 1, true))
    end)

    it("warns about a path outside colima's home directory mount", function()
      local home = vim.uv.os_homedir()
      assert.is_nil(container.shareable(home .. '/proj', 'colima'))
      assert.is_truthy(container.shareable('/opt/proj', 'colima'):find('--mount', 1, true))
    end)

    it(
      'guesses nothing for OrbStack, which shares the whole Mac, or an engine it cannot name',
      function()
        assert.is_nil(container.shareable('/opt/proj', 'orbstack'))
        assert.is_nil(container.shareable('/opt/proj', nil))
      end
    )

    it('is nil on Linux whatever the engine', function()
      vim.fn.has = original_has
      if vim.fn.has('linux') == 1 then
        assert.is_nil(container.shareable('/opt/proj', 'docker-desktop'))
      end
    end)
  end)

  describe('share_warning()', function()
    local original_has, linux

    before_each(function()
      original_has = vim.fn.has
      vim.fn.has = function(feature)
        if feature == 'linux' then
          return linux and 1 or 0
        end
        return original_has(feature)
      end
    end)

    after_each(function()
      vim.fn.has = original_has
    end)

    it('asks the daemon nothing on Linux, which has no VM to share into', function()
      linux = true
      -- No handlers: any docker call fails the test.
      local restore = stub_docker({})
      local ok, warning = pcall(container.share_warning, cfg, '/opt/proj')
      restore()

      assert.is_true(ok, tostring(warning))
      assert.is_nil(warning)
    end)

    it('judges the path by the engine the daemon names elsewhere', function()
      linux = false
      local restore = stub_docker({
        {
          match = function(argv)
            return argv[2] == 'info'
          end,
          stdout = 'Docker Desktop\tdocker-desktop\n',
        },
      })
      local warning = container.share_warning(
        { docker = { bin = 'docker-share-warning', args = {} } },
        '/opt/proj'
      )
      restore()

      assert.is_truthy(warning:find('Docker Desktop', 1, true))
    end)
  end)
end)
