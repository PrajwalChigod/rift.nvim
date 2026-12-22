local docker = require('rift.docker')

--- Replace `vim.system` for the duration of one test; returns a restorer.
---@param fn function
---@return function restore
local function stub_system(fn)
  local original = vim.system
  vim.system = fn
  return function()
    vim.system = original
  end
end

--- Build a `vim.system(...)` result object stubbing `:wait()`.
---@param result { code: integer, stdout: string?, stderr: string? }
local function system_result(result)
  return {
    wait = function()
      return { code = result.code, stdout = result.stdout or '', stderr = result.stderr or '' }
    end,
  }
end

describe('rift.docker', function()
  it('argv() respects docker.bin and docker.args', function()
    local cfg = { docker = { bin = 'podman', args = { '--context', 'remote' } } }
    local argv = docker.argv(cfg, 'inspect', 'abc123')
    assert.same({ 'podman', '--context', 'remote', 'inspect', 'abc123' }, argv)
  end)

  it('argv() with no extra docker.args', function()
    local cfg = { docker = { bin = 'docker', args = {} } }
    local argv = docker.argv(cfg, 'version')
    assert.same({ 'docker', 'version' }, argv)
  end)

  it('run() never throws when the docker binary cannot be spawned', function()
    local restore = stub_system(function()
      error('ENOENT: no such file or directory')
    end)
    local cfg = { docker = { bin = 'docker', args = {} } }

    local ok, stdout, code, stderr = pcall(docker.run, cfg, { 'version' })
    restore()

    assert.is_true(ok)
    assert.equals('', stdout)
    assert.equals(1, code)
    assert.is_true(stderr ~= nil and stderr ~= '')
  end)

  it('json() parses a single JSON array', function()
    local restore = stub_system(function()
      return system_result({ code = 0, stdout = '[{"a":1},{"a":2}]' })
    end)
    local cfg = { docker = { bin = 'docker', args = {} } }

    local decoded, err = docker.json(cfg, { 'compose', 'ps', '--format', 'json' })
    restore()

    assert.is_nil(err)
    assert.equals(2, #decoded)
    assert.equals(1, decoded[1].a)
    assert.equals(2, decoded[2].a)
  end)

  it('json() parses newline-delimited JSON objects', function()
    local restore = stub_system(function()
      return system_result({ code = 0, stdout = '{"a":1}\n{"a":2}\n' })
    end)
    local cfg = { docker = { bin = 'docker', args = {} } }

    local decoded, err = docker.json(cfg, { 'compose', 'ps', '--format', 'json' })
    restore()

    assert.is_nil(err)
    assert.equals(2, #decoded)
    assert.equals(1, decoded[1].a)
    assert.equals(2, decoded[2].a)
  end)

  it('json() returns nil, err on non-zero exit', function()
    local restore = stub_system(function()
      return system_result({ code = 1, stderr = 'no such container' })
    end)
    local cfg = { docker = { bin = 'docker', args = {} } }

    local decoded, err = docker.json(cfg, { 'inspect', 'missing' })
    restore()

    assert.is_nil(decoded)
    assert.equals('no such container', err)
  end)

  it('json() returns nil, err on undecodable output', function()
    local restore = stub_system(function()
      return system_result({ code = 0, stdout = 'not json at all' })
    end)
    local cfg = { docker = { bin = 'docker', args = {} } }

    local decoded, err = docker.json(cfg, { 'inspect', 'x' })
    restore()

    assert.is_nil(decoded)
    assert.is_not_nil(err)
  end)

  describe('ps()', function()
    local cfg = { docker = { bin = 'docker', args = {} } }

    it('builds the filters and a tab-joined template, and splits the rows', function()
      local seen
      local restore = stub_system(function(argv)
        seen = argv
        return system_result({ code = 0, stdout = 'abc\t42\trift-proj-ty-42\ndef\t\tother\n' })
      end)

      local rows = docker.ps(cfg, {
        filters = { 'label=rift.project=/p' },
        fields = { '.ID', '.Label "rift.session"', '.Names' },
      })
      restore()

      assert.same({
        'docker',
        'ps',
        '--filter',
        'label=rift.project=/p',
        '--format',
        '{{.ID}}\t{{.Label "rift.session"}}\t{{.Names}}',
      }, seen)
      -- An empty field is `''`, never nil, so callers index without guards.
      assert.same({ { 'abc', '42', 'rift-proj-ty-42' }, { 'def', '', 'other' } }, rows)
    end)

    it('passes -a through and is empty when docker fails', function()
      local seen
      local restore = stub_system(function(argv)
        seen = argv
        return system_result({ code = 1, stderr = 'no daemon' })
      end)
      local rows = docker.ps(cfg, { all = true, fields = { '.ID' } })
      restore()

      assert.same({}, rows)
      assert.is_true(vim.tbl_contains(seen, '-a'))
    end)
  end)

  describe('events()', function()
    local cfg = { docker = { bin = 'docker', args = { '--context', 'default' } } }

    --- Capture the `vim.system` call `events` makes and let the test push
    --- stdout chunks and the exit through the callbacks it was given.
    local function capture()
      local seen = {}
      local restore = stub_system(function(argv, opts, on_exit)
        seen.argv, seen.opts, seen.on_exit = argv, opts, on_exit
        return { kill = function() end }
      end)
      return seen, restore
    end

    local function wait_for(cond)
      vim.wait(500, cond, 5)
    end

    it('follows die and destroy for exactly the bound container', function()
      local seen, restore = capture()
      docker.events(cfg, 'abc123', function() end, function() end)
      restore()

      assert.same({
        'docker',
        '--context',
        'default',
        'events',
        '--filter',
        'container=abc123',
        '--filter',
        'event=die',
        '--filter',
        'event=destroy',
        '--format',
        '{{json .}}',
      }, seen.argv)
    end)

    it('reports each action once, whatever way stdout is chunked', function()
      local seen, restore = capture()
      local actions = {}
      docker.events(cfg, 'abc123', function(action)
        actions[#actions + 1] = action
      end, function() end)
      restore()

      local die = '{"Type":"container","Action":"die","Actor":{"ID":"abc123"}}'
      local destroy = '{"Type":"container","Action":"destroy","Actor":{"ID":"abc123"}}'
      -- One line split in two, then two lines in one chunk.
      seen.opts.stdout(nil, die:sub(1, 20))
      seen.opts.stdout(nil, die:sub(21) .. '\n' .. destroy .. '\n')
      wait_for(function()
        return #actions == 2
      end)

      assert.same({ 'die', 'destroy' }, actions)
    end)

    it('reads the older `status` key and ignores lines it cannot decode', function()
      local seen, restore = capture()
      local actions = {}
      docker.events(cfg, 'abc123', function(action)
        actions[#actions + 1] = action
      end, function() end)
      restore()

      seen.opts.stdout(nil, 'not json\n{"status":"die","id":"abc123"}\n[1,2]\n')
      wait_for(function()
        return #actions == 1
      end)

      assert.same({ 'die' }, actions)
    end)

    it('reports the exit with its stderr', function()
      local seen, restore = capture()
      local exited
      docker.events(cfg, 'abc123', function() end, function(code, stderr)
        exited = { code = code, stderr = stderr }
      end)
      restore()

      seen.on_exit({ code = 1, signal = 0, stdout = '', stderr = 'daemon went away' })
      wait_for(function()
        return exited ~= nil
      end)

      assert.same({ code = 1, stderr = 'daemon went away' }, exited)
    end)

    it('returns nil and the error when the binary cannot be spawned', function()
      local restore = stub_system(function()
        error('ENOENT: no such file or directory')
      end)
      local ok, handle, err = pcall(docker.events, cfg, 'abc123', function() end, function() end)
      restore()

      assert.is_true(ok)
      assert.is_nil(handle)
      assert.is_truthy(err:find('ENOENT', 1, true))
    end)
  end)

  describe('unreachable()', function()
    it('tells an engine binary that cannot run from a daemon that is not running', function()
      -- Real wording, one per engine and version.
      assert.equals(
        'cli',
        docker.unreachable(
          "vim/_core/system:324: ENOENT: no such file or directory (cmd): '/nonexistent/docker'"
        )
      )
      for _, daemon in ipairs({
        'Cannot connect to the Docker daemon at unix:///var/run/docker.sock. '
          .. 'Is the docker daemon running?',
        'failed to connect to the docker API at unix:///tmp/x.sock; check if the path is correct '
          .. 'and if the daemon is running: dial unix /tmp/x.sock: '
          .. 'connect: no such file or directory',
        'error during connect: Get "http://127.0.0.1:2375/v1.47/containers/json": '
          .. 'dial tcp 127.0.0.1:2375: connect: connection refused',
        'Cannot connect to Podman. Please verify your connection to the Linux system',
      }) do
        assert.equals('daemon', docker.unreachable(daemon), daemon)
      end
    end)

    it('leaves the command its own error when the daemon answered', function()
      assert.is_nil(docker.unreachable('error: no such object: rift-q-does-not-exist'))
      assert.is_nil(docker.unreachable('Error response from daemon: No such container: myapp'))
      assert.is_nil(docker.unreachable(nil))
    end)

    it('names the fix for each, and nothing for the command own error', function()
      local cfg = { docker = { bin = 'podman', args = {} } }

      local cli = docker.unreachable_message(
        cfg,
        "vim/_core/system:324: ENOENT: no such file or directory (cmd): 'podman'"
      )
      assert.is_truthy(cli:find('`podman` could not be run (ENOENT:', 1, true))
      assert.is_truthy(cli:find('docker.bin', 1, true))

      local daemon = docker.unreachable_message(
        cfg,
        'Cannot connect to the Docker daemon at unix:///var/run/docker.sock.\nmore detail'
      )
      assert.is_truthy(daemon:find("Docker isn't running", 1, true))
      assert.is_nil(daemon:find('more detail', 1, true))
      assert.is_truthy(daemon:find(':RiftConnect', 1, true))

      assert.is_nil(docker.unreachable_message(cfg, 'error: no such object: x'))
    end)
  end)

  it('describe() renders an argv as one line and anything else as a string', function()
    assert.equals('docker run --rm', docker.describe({ 'docker', 'run', '--rm' }))
    assert.equals('nil', docker.describe(nil))
    assert.is_truthy(docker.describe(function() end):find('^function'))
  end)

  describe('available()', function()
    it('returns whether the daemon answered, its version and the stderr', function()
      local restore = stub_system(function()
        return system_result({ code = 0, stdout = '27.0.0\n' })
      end)
      local cfg = { docker = { bin = 'docker', args = {} } }

      local ok, version, stderr = docker.available(cfg)
      restore()

      assert.is_true(ok)
      assert.equals('27.0.0', version)
      assert.equals('', stderr)
    end)

    it('keeps the stderr of a daemon that did not answer', function()
      local restore = stub_system(function()
        return system_result({ code = 1, stderr = 'Cannot connect to the Docker daemon\n' })
      end)
      local cfg = { docker = { bin = 'docker', args = {} } }

      local ok, version, stderr = docker.available(cfg)
      restore()

      assert.is_false(ok)
      assert.equals('', version)
      assert.equals('Cannot connect to the Docker daemon', stderr)
    end)
  end)

  describe('engine_of()', function()
    it('names the desktop engines by what docker info says about itself', function()
      assert.equals('docker-desktop', docker.engine_of('Docker Desktop', 'docker-desktop'))
      assert.equals('orbstack', docker.engine_of('OrbStack', 'orbstack'))
      assert.equals('colima', docker.engine_of('Ubuntu 24.04.1 LTS', 'colima'))
      assert.equals('colima', docker.engine_of('Ubuntu 24.04.1 LTS', 'colima-work'))
    end)

    it('names nothing else: a native engine has no VM to advise about', function()
      assert.is_nil(docker.engine_of('Debian GNU/Linux 13 (trixie)', 'buildbox'))
      assert.is_nil(docker.engine_of('Ubuntu 24.04.1 LTS', 'colimabox'))
      assert.is_nil(docker.engine_of(nil, nil))
    end)
  end)

  describe('arch_of()', function()
    it("uses Docker's spelling, accepting the kernel's", function()
      assert.equals('amd64', docker.arch_of('amd64\n'))
      assert.equals('amd64', docker.arch_of('x86_64'))
      assert.equals('arm64', docker.arch_of(' arm64 '))
      assert.equals('arm64', docker.arch_of('AARCH64'))
    end)

    it('names nothing rift has no build for', function()
      assert.is_nil(docker.arch_of('s390x'))
      assert.is_nil(docker.arch_of(''))
      assert.is_nil(docker.arch_of(nil))
    end)
  end)

  describe('engine_arch()', function()
    it('asks docker version once per binary, for the server side', function()
      local calls, seen = 0, nil
      local restore = stub_system(function(argv)
        calls = calls + 1
        seen = argv
        return system_result({ code = 0, stdout = 'arm64\n' })
      end)
      local cfg = { docker = { bin = 'docker-arch-spec', args = {} } }

      local first, second = docker.engine_arch(cfg), docker.engine_arch(cfg)
      restore()

      assert.equals('arm64', first)
      assert.equals('arm64', second)
      assert.equals(1, calls)
      assert.same({ 'docker-arch-spec', 'version', '--format', '{{.Server.Arch}}' }, seen)
    end)

    it('asks again after a failure: an engine still starting answers later', function()
      local up = false
      local restore = stub_system(function()
        if up then
          return system_result({ code = 0, stdout = 'amd64\n' })
        end
        return system_result({ code = 1, stderr = 'Cannot connect to the Docker daemon\n' })
      end)
      local cfg = { docker = { bin = 'docker-arch-starting', args = {} } }

      local before = docker.engine_arch(cfg)
      up = true
      local after = docker.engine_arch(cfg)
      restore()

      assert.is_nil(before)
      assert.equals('amd64', after)
    end)

    it('is nil, and stays so, for an architecture rift has no build for', function()
      local calls = 0
      local restore = stub_system(function()
        calls = calls + 1
        return system_result({ code = 0, stdout = 'riscv64\n' })
      end)
      local cfg = { docker = { bin = 'docker-arch-riscv', args = {} } }

      local first, second = docker.engine_arch(cfg), docker.engine_arch(cfg)
      restore()

      assert.is_nil(first)
      assert.is_nil(second)
      assert.equals(1, calls)
    end)
  end)

  describe('engine()', function()
    it('asks docker info once per binary and answers from that', function()
      local calls = 0
      local restore = stub_system(function()
        calls = calls + 1
        return system_result({ code = 0, stdout = 'OrbStack\torbstack\n' })
      end)
      local cfg = { docker = { bin = 'docker-engine-spec', args = {} } }

      local first, second = docker.engine(cfg), docker.engine(cfg)
      restore()

      assert.equals('orbstack', first)
      assert.equals('orbstack', second)
      assert.equals(1, calls)
    end)

    it('is nil when the daemon does not answer', function()
      local restore = stub_system(function()
        return system_result({ code = 1, stderr = 'Cannot connect to the Docker daemon\n' })
      end)

      local engine = docker.engine({ docker = { bin = 'docker-engine-down', args = {} } })
      restore()

      assert.is_nil(engine)
    end)

    it('asks again after a failure: an engine still starting answers later', function()
      local up = false
      local restore = stub_system(function()
        if up then
          return system_result({ code = 0, stdout = 'OrbStack\torbstack\n' })
        end
        return system_result({ code = 1, stderr = 'Cannot connect to the Docker daemon\n' })
      end)
      local cfg = { docker = { bin = 'docker-engine-starting', args = {} } }

      local before = docker.engine(cfg)
      up = true
      local after = docker.engine(cfg)
      restore()

      assert.is_nil(before)
      assert.equals('orbstack', after)
    end)

    it('keeps each field in its place when the first one is empty', function()
      local restore = stub_system(function()
        return system_result({ code = 0, stdout = '\tcolima\n' })
      end)

      local engine = docker.engine({ docker = { bin = 'docker-engine-no-os', args = {} } })
      restore()

      assert.equals('colima', engine)
    end)

    it('asks again when DOCKER_CONTEXT names another engine', function()
      local original_context = vim.env.DOCKER_CONTEXT
      local stdout = 'Docker Desktop\tdocker-desktop\n'
      local restore = stub_system(function()
        return system_result({ code = 0, stdout = stdout })
      end)
      local cfg = { docker = { bin = 'docker-engine-context', args = {} } }

      vim.env.DOCKER_CONTEXT = nil
      local before = docker.engine(cfg)
      vim.env.DOCKER_CONTEXT = 'orbstack'
      stdout = 'OrbStack\torbstack\n'
      local after = docker.engine(cfg)
      restore()
      vim.env.DOCKER_CONTEXT = original_context

      assert.equals('docker-desktop', before)
      assert.equals('orbstack', after)
    end)
  end)

  describe('remote()', function()
    local original_run, original_host, original_context, calls, endpoint
    local bins = 0

    --- A config nobody has asked about yet: the answer is memoised per binary.
    local function fresh_cfg()
      bins = bins + 1
      return { docker = { bin = 'docker-' .. bins, args = {} } }
    end

    before_each(function()
      original_run, original_host = docker.run, vim.env.DOCKER_HOST
      original_context = vim.env.DOCKER_CONTEXT
      calls, endpoint = {}, ''
      vim.env.DOCKER_HOST, vim.env.DOCKER_CONTEXT = nil, nil
      docker.run = function(_, args)
        calls[#calls + 1] = args
        return endpoint .. '\n', 0, ''
      end
    end)

    after_each(function()
      docker.run = original_run
      vim.env.DOCKER_HOST, vim.env.DOCKER_CONTEXT = original_host, original_context
    end)

    it('is nil for an endpoint on this machine', function()
      for _, local_endpoint in ipairs({
        'unix:///var/run/docker.sock',
        'npipe:////./pipe/docker_engine',
        '',
        'tcp://127.0.0.1:2375',
        'tcp://localhost:2375',
      }) do
        endpoint = local_endpoint
        assert.is_nil(docker.remote(fresh_cfg()), local_endpoint)
      end
    end)

    it('names the endpoint when it is on another machine', function()
      for _, remote_endpoint in ipairs({ 'ssh://box', 'tcp://10.0.0.5:2376' }) do
        endpoint = remote_endpoint
        local message = docker.remote(fresh_cfg())
        assert.is_string(message, remote_endpoint)
        assert.is_truthy(message:find(remote_endpoint, 1, true))
      end
    end)

    it('does not take a host that only starts like localhost for a local one', function()
      endpoint = 'tcp://localhost.example.com:2376'
      assert.is_string(docker.remote(fresh_cfg()))
      endpoint = 'tcp://127.0.0.10:2376'
      assert.is_string(docker.remote(fresh_cfg()))
    end)

    it('prefers DOCKER_HOST over the context and skips asking the CLI', function()
      vim.env.DOCKER_HOST = 'ssh://build-box'
      endpoint = 'unix:///var/run/docker.sock'

      local message = docker.remote(fresh_cfg())

      assert.is_truthy(message:find('ssh://build-box', 1, true))
      assert.same({}, calls)
    end)

    it('asks the CLI for the current context', function()
      local cfg = { docker = { bin = 'docker-args', args = { '--context', 'colima' } } }
      endpoint = 'unix:///Users/me/.colima/docker.sock'

      assert.is_nil(docker.remote(cfg))

      assert.equals(1, #calls)
      assert.same({ 'context', 'inspect', '--format', '{{.Endpoints.docker.Host}}' }, calls[1])
    end)

    it('asks once per engine, and separately for another binary or context', function()
      local cfg = fresh_cfg()
      endpoint = 'ssh://box'
      assert.is_string(docker.remote(cfg))
      endpoint = 'unix:///var/run/docker.sock'
      assert.is_string(docker.remote(cfg))
      assert.equals(1, #calls)

      local other = { docker = { bin = cfg.docker.bin, args = { '--context', 'local' } } }
      assert.is_nil(docker.remote(other))
      assert.equals(2, #calls)
    end)

    it('asks again when DOCKER_CONTEXT changes', function()
      local cfg = fresh_cfg()
      endpoint = 'ssh://box'
      assert.is_string(docker.remote(cfg))

      vim.env.DOCKER_CONTEXT = 'orbstack'
      endpoint = 'unix:///Users/me/.orbstack/run/docker.sock'
      assert.is_nil(docker.remote(cfg))
      assert.equals(2, #calls)
    end)

    it('treats an unanswered `context inspect` as a local engine', function()
      docker.run = function()
        return '', 1, 'unknown command'
      end
      assert.is_nil(docker.remote(fresh_cfg()))
    end)
  end)
end)
