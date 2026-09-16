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
      end)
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
    it('returns nil for a path under a default Docker Desktop shared prefix', function()
      if vim.fn.has('linux') == 1 then
        return -- Linux always ok; the shared-prefix check doesn't apply
      end
      assert.is_nil(container.shareable('/Users/me/proj'))
    end)

    it('returns a warning for a path outside the shared prefixes', function()
      if vim.fn.has('linux') == 1 then
        return
      end
      local warning = container.shareable('/opt/proj')
      assert.is_not_nil(warning)
      assert.is_true(warning:find('/opt/proj', 1, true) ~= nil)
    end)
  end)
end)
