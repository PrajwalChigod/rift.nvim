local adapters = require('rift.adapters.lsp')
local adapters_ty = require('rift.adapters.lsp.ty')
local config = require('rift.config')
local container = require('rift.container')
local docker = require('rift.docker')
local health = require('rift.health')
local guard = require('rift.lsp.guard')
local lsp = require('rift.lsp')
local lsp_health = require('rift.lsp.health')
local run = require('rift.run')
local session = require('rift.session')
local H = require('tests.helpers')

local IMAGE = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'

--- A pid that is certainly not running: above every platform's pid_max.
local DEAD_PID = 4000000

local scratch = H.scratch

local function app_table(over)
  return vim.tbl_extend('force', {
    id = 'aaa111aaa111',
    name = 'myapp-app-1',
    image = IMAGE,
    image_ref = 'myapp:latest',
    running = true,
    user = '',
    env = {},
    workdir = '/app',
    mounts = {},
    platform = 'linux/arm64',
  }, over or {})
end

describe('rift.health', function()
  local root, cache, report, docker_calls, docker_responses, resolved_app, resolve_err
  --- What `docker.endpoint` and `docker.remote` answer.
  local endpoint, remote_message
  --- Host tools `vim.fn.executable` reports missing: none unless a test says,
  --- so no test depends on what this machine has installed.
  local missing
  local originals = {}

  --- Every line the check emitted, in order. `vim.health`'s functions are
  --- replaced field by field rather than the table itself: the modules under
  --- test captured the table at require time.
  local function stub_health()
    local function push(level)
      return function(msg, advice)
        report[#report + 1] = { level = level, msg = msg, advice = advice }
      end
    end
    vim.health.start = push('start')
    vim.health.ok = push('ok')
    vim.health.info = push('info')
    vim.health.warn = push('warn')
    vim.health.error = push('error')
  end

  --- Lines of one level, or every line but the section header.
  ---@param level string?
  ---@return table[]
  local function lines(level)
    return vim.tbl_filter(function(line)
      return level and line.level == level or (not level and line.level ~= 'start')
    end, report)
  end

  --- Lines whose message matches `pattern`, at any level.
  local function matching(pattern)
    return vim.tbl_filter(function(line)
      return line.msg:match(pattern) ~= nil
    end, report)
  end

  local function bound_config(over)
    return vim.tbl_deep_extend('force', {
      version = 1,
      docker = { bin = 'docker', args = {} },
      run = { extra_args = {} },
      languages = { enabled = { 'python' } },
      container = { name = 'myapp-app-1', id = 'aaa111aaa111', image = IMAGE },
    }, over or {})
  end

  before_each(function()
    root, cache = scratch(), scratch()
    report, docker_calls = {}, {}
    remote_message = nil
    resolved_app, resolve_err = app_table(), nil
    docker_responses = {
      version = { '27.3.1', 0 },
      info = { '/usr/bin/docker-init', 0 },
      ps = { '', 0 },
    }

    originals = {
      health = {
        start = vim.health.start,
        ok = vim.health.ok,
        info = vim.health.info,
        warn = vim.health.warn,
        error = vim.health.error,
      },
      docker_run = docker.run,
      docker_available = docker.available,
      docker_endpoint = docker.endpoint,
      docker_remote = docker.remote,
      resolve = container.resolve,
      probe = run.probe,
      cache_dir = run.cache_dir,
      config_root = config.root,
      settings_files = health.settings_files,
      attached = lsp.attached,
      requires = adapters_ty.requires,
      executable = vim.fn.executable,
      has = vim.fn.has,
    }

    stub_health()

    missing = {}
    vim.fn.executable = function(bin)
      return missing[bin] and 0 or 1
    end

    docker.run = function(_, args)
      docker_calls[#docker_calls + 1] = args
      local response = docker_responses[args[1]] or { '', 0 }
      return response[1] or '', response[2] or 0, response[3] or ''
    end

    -- A local engine unless a test says otherwise.
    endpoint = 'unix:///var/run/docker.sock'
    docker.endpoint = function()
      return endpoint
    end
    docker.remote = function()
      return remote_message
    end

    container.resolve = function()
      return resolved_app, resolve_err
    end

    -- The file-sharing probe finds no `cat` unless a test says otherwise.
    run.probe = function()
      return nil, 'missing', 127
    end

    run.cache_dir = function()
      return cache
    end

    config.root = function()
      return root
    end

    -- No Docker Desktop settings unless a test writes one.
    health.settings_files = function()
      return { root .. '/settings-store.json' }
    end

    lsp.attached = {}
  end)

  after_each(function()
    for name, fn in pairs(originals.health) do
      vim.health[name] = fn
    end
    docker.run = originals.docker_run
    docker.available = originals.docker_available
    docker.endpoint = originals.docker_endpoint
    docker.remote = originals.docker_remote
    container.resolve = originals.resolve
    run.probe = originals.probe
    run.cache_dir = originals.cache_dir
    config.root = originals.config_root
    health.settings_files = originals.settings_files
    lsp.attached = originals.attached
    adapters_ty.requires = originals.requires
    vim.fn.executable = originals.executable
    vim.fn.has = originals.has
  end)

  describe('synchronized_dirs()', function()
    it('reads a list of host paths', function()
      local dirs = health.synchronized_dirs('{"SynchronizedDirectories":["/Users/me/proj"]}')
      assert.same({ '/Users/me/proj' }, dirs)
    end)

    it('reads objects naming the host side, whichever key they use', function()
      local dirs = health.synchronized_dirs([[
        {"SynchronizedDirectories":[{"host":"/Users/me/a"},{"path":"/Users/me/b"}]}
      ]])
      assert.same({ '/Users/me/a', '/Users/me/b' }, dirs)
    end)

    it('reads a wrapper object with paths', function()
      local dirs = health.synchronized_dirs('{"SynchronizedDirectories":{"paths":["/Users/me/c"]}}')
      assert.same({ '/Users/me/c' }, dirs)
    end)

    it('is empty for a settings file that says nothing about shares', function()
      assert.same({}, health.synchronized_dirs('{"AutoStart":true}'))
    end)

    it('is empty rather than throwing on a document it cannot read', function()
      assert.same({}, health.synchronized_dirs('not json at all'))
      assert.same({}, health.synchronized_dirs('[]'))
    end)
  end)

  describe('covering()', function()
    it('matches the directory itself and anything under it', function()
      assert.equals('/Users/me', health.covering({ '/Users/me' }, '/Users/me'))
      assert.equals('/Users/me', health.covering({ '/Users/me' }, '/Users/me/proj'))
    end)

    it('does not match a sibling that merely shares a prefix', function()
      assert.is_nil(health.covering({ '/Users/me/proj' }, '/Users/me/proj2'))
    end)

    it('is nil when nothing is shared', function()
      assert.is_nil(health.covering({}, '/Users/me/proj'))
    end)
  end)

  describe('share_type()', function()
    local MOUNTS = table.concat({
      'overlay / overlay rw,relatime 0 0',
      'mac /Users/me/proj virtiofs rw,relatime 0 0',
      'grpcfuse /Users/me/my\\040proj fuse.grpcfuse rw,nosuid 0 0',
      '/dev/vda1 /opt/rift ext4 ro 0 0',
      'console=hvc0 sailor.x=1',
    }, '\n')

    it("names the filesystem of the project's own mount", function()
      assert.equals('virtiofs', health.share_type(MOUNTS, '/Users/me/proj'))
    end)

    it('reads the octal escapes /proc/mounts writes for a space', function()
      assert.equals('fuse.grpcfuse', health.share_type(MOUNTS, '/Users/me/my proj'))
    end)

    it('is nil for a path nothing mounts, and for a parent of a mount', function()
      assert.is_nil(health.share_type(MOUNTS, '/Users/me'))
      assert.is_nil(health.share_type('', '/Users/me/proj'))
    end)
  end)

  describe('docker_vmm()', function()
    it("recognises Docker VMM's kernel command line by its sailor parameters", function()
      assert.is_true(health.docker_vmm('console=hvc0 sailor.foo=bar virtiofs.poll_us=200'))
    end)

    it('is false for any other kernel', function()
      assert.is_false(health.docker_vmm('init=/opt/orb/vinit console=hvc0 quiet'))
      assert.is_false(health.docker_vmm('mysailor.x=1'))
    end)
  end)

  describe('check()', function()
    it('stops at an unreachable daemon, with one red line naming it', function()
      assert.is_true(config.save(root, bound_config()))
      docker_responses.version = { '', 1, 'Cannot connect to the Docker daemon' }

      health.check()

      -- The version line, the host tools, then the one error.
      assert.equals(3, #lines())
      assert.equals(1, #lines('error'))
      assert.equals(1, #matching('rift%.nvim ' .. vim.pesc(require('rift').version)))
      assert.equals(1, #matching('Cannot connect to the Docker daemon'))
      assert.equals(1, #matching('`docker version` failed'))
      assert.same(
        {},
        vim.tbl_filter(function(call)
          return call[1] ~= 'version'
        end, docker_calls)
      )
    end)

    it('asks docker.available whether the daemon answers, and shows its version', function()
      local asked = 0
      docker.available = function()
        asked = asked + 1
        return true, '99.1.2', ''
      end

      health.check()

      assert.equals(1, asked)
      assert.equals(1, #matching('docker daemon reachable %(server 99%.1%.2%)'))
      assert.same(
        {},
        vim.tbl_filter(function(call)
          return call[1] == 'version'
        end, docker_calls)
      )
    end)

    it("puts docker.available's stderr in the message when the daemon does not answer", function()
      docker.available = function()
        return false, '', 'permission denied on /var/run/docker.sock'
      end

      health.check()

      assert.equals(1, #lines('error'))
      assert.equals(
        1,
        #matching('`docker version` failed: permission denied on /var/run/docker%.sock')
      )
    end)

    it('says a local engine is local, with its endpoint', function()
      endpoint = 'unix:///Users/me/.colima/docker.sock'

      health.check()

      assert.same({}, lines('error'))
      assert.equals(
        1,
        #matching('docker engine is local %(unix:///Users/me/%.colima/docker%.sock%)')
      )
    end)

    it('shows an error for a remote engine and carries on', function()
      endpoint = 'ssh://build-box'
      remote_message = 'rift: the docker engine at ssh://build-box is remote'

      health.check()

      local errors = lines('error')
      assert.equals(1, #errors)
      assert.equals(remote_message, errors[1].msg)
      assert.equals(0, #matching('docker engine is local'))
      -- The rest of the report still runs.
      assert.equals(1, #matching('`%-%-init` available'))
    end)

    it('reports an unbound project in a handful of lines, none red', function()
      health.check()

      assert.is_true(#lines() >= 6 and #lines() <= 7)
      assert.same({}, lines('error'))
      assert.same({}, lines('warn'))
      assert.equals(1, #matching('not bound; run :RiftInit'))
    end)

    it('treats a .rift.json that names no container as unbound', function()
      assert.is_true(config.save(root, { version = 1, languages = { enabled = { 'python' } } }))

      health.check()

      assert.same({}, lines('error'))
      assert.equals(1, #matching('not bound; run :RiftInit'))
    end)

    it('reports an unparseable .rift.json and resolves nothing after it', function()
      vim.fn.writefile({ '{ this is not json' }, config.path(root))
      container.resolve = function()
        error('resolve must not run for a file that does not parse')
      end

      health.check()

      assert.equals(1, #matching('is not valid JSON'))
      assert.equals(1, #lines('error'))
    end)

    --- `health.check()` with `.rift.json` holding `json`, notifications
    --- swallowed: the refused file is also logged, which is not under test.
    local function check_with(json)
      vim.fn.writefile({ json }, config.path(root))
      container.resolve = function()
        error('resolve must not run for a file rift refuses')
      end
      local original = vim.notify
      vim.notify = function() end
      local ok, err = pcall(health.check)
      vim.notify = original
      assert.is_true(ok, err)
    end

    it('reports a .rift.json from a newer schema instead of crashing', function()
      check_with('{"version": 2, "container": {"name": "x"}}')

      assert.equals(1, #lines('error'))
      assert.equals(1, #matching('schema version 2'))
      -- The docker checks still ran, with the fallback binary.
      assert.equals(1, #matching('docker daemon reachable'))
    end)

    it('reports a .rift.json that is a list instead of crashing', function()
      check_with('[]')

      assert.equals(1, #lines('error'))
      assert.equals(1, #matching('is not a JSON object'))
    end)

    it('reports the key a wrong-type .rift.json gets wrong', function()
      check_with('{"container": {"name": "x"}, "run": {"extra_args": "--gpus all"}}')

      assert.equals(1, #lines('error'))
      assert.equals(1, #matching('run%.extra_args: expected a list of strings'))
    end)

    it('says in one line that every host tool is there', function()
      health.check()

      assert.equals(1, #matching('host tools'))
      assert.equals('ok', matching('host tools')[1].level)
      assert.same({}, lines('warn'))
    end)

    it('warns about a missing host tool, naming the servers that need it', function()
      missing.unzip = true

      health.check()

      local warned = matching('`unzip`')
      assert.equals(1, #warned)
      assert.equals('warn', warned[1].level)
      assert.is_truthy(warned[1].msg:find('clangd', 1, true), warned[1].msg)
      assert.is_nil(warned[1].msg:find('biome', 1, true), warned[1].msg)
      assert.equals(0, #matching('host tools present'))
    end)

    it('accepts sha256sum where shasum is missing', function()
      missing.shasum = true

      health.check()

      assert.equals(0, #matching('`shasum`'))
      missing['sha256sum'] = true
      report = {}

      health.check()

      assert.equals(1, #matching('`shasum`'))
    end)

    it('does not ask for xz off Linux, where tar reads it itself', function()
      vim.fn.has = function(feature)
        if feature == 'linux' then
          return 0
        end
        return originals.has(feature)
      end
      missing.xz = true

      health.check()

      assert.equals(0, #matching('`xz`'))

      vim.fn.has = function(feature)
        if feature == 'linux' then
          return 1
        end
        return originals.has(feature)
      end
      report = {}

      health.check()

      assert.equals(1, #matching('`xz`'))
      assert.is_truthy(matching('`xz`')[1].msg:find('pyright', 1, true))
    end)

    it('warns when the daemon reports no init binary', function()
      docker_responses.info = { '', 0 }

      health.check()

      assert.equals(1, #matching('no init binary'))
    end)

    describe("the daemon's memory", function()
      local function on_docker_desktop()
        vim.fn.has = function(feature)
          if feature == 'linux' then
            return 0
          end
          return originals.has(feature)
        end
      end

      before_each(function()
        -- 7.65 GiB, what an "8 GB" Docker Desktop VM reports.
        docker_responses.info = { '/usr/bin/docker-init\t8214155264\t8\n', 0 }
      end)

      it('is reported with the CPUs, from the same call as the init binary', function()
        health.check()

        assert.equals(1, #matching('docker has 7%.7 GiB of memory and 8 CPUs'))
        assert.equals(1, #matching('`%-%-init` available %(/usr/bin/docker%-init%)$'))
        local infos = vim.tbl_filter(function(call)
          return call[1] == 'info'
        end, docker_calls)
        assert.equals(1, #infos)
      end)

      it('still reads the memory when there is no init binary', function()
        docker_responses.info = { '\t8214155264\t8\n', 0 }

        health.check()

        assert.equals(1, #matching('no init binary'))
        assert.equals(1, #matching('docker has 7%.7 GiB'))
      end)

      it('is left out when the daemon does not say', function()
        docker_responses.info = { '/usr/bin/docker-init\n', 0 }

        health.check()

        assert.equals(0, #matching('GiB'))
      end)

      it("says what it means for a Rust project's cargo check on Docker Desktop", function()
        on_docker_desktop()
        docker_responses.info =
          { '/usr/bin/docker-init\t8214155264\t8\tDocker Desktop\tdocker-desktop\n', 0 }
        assert.is_true(config.save(root, bound_config({ languages = { enabled = { 'rust' } } })))

        health.check()

        local note = matching("rust%-analyzer's `cargo check` runs within those 7%.7 GiB")
        assert.equals(1, #note)
        assert.equals('info', note[1].level)
        assert.is_truthy(
          note[1].msg:find('Docker Desktop → Settings → Resources → Memory', 1, true)
        )
      end)

      it("names each engine's own memory setting, and none it cannot name", function()
        on_docker_desktop()
        assert.is_true(config.save(root, bound_config({ languages = { enabled = { 'rust' } } })))
        local function advice_for(os_name, name)
          docker_responses.info = {
            string.format('/usr/bin/docker-init\t8214155264\t8\t%s\t%s\n', os_name, name),
            0,
          }
          report = {}
          health.check()
          return matching('cargo check')[1].msg
        end

        assert.is_truthy(advice_for('OrbStack', 'orbstack'):find('OrbStack → Settings', 1, true))
        assert.is_truthy(advice_for('Ubuntu 24.04 LTS', 'colima'):find('--memory', 1, true))
        local other = advice_for('Ubuntu 24.04 LTS', 'buildbox')
        assert.is_truthy(other:find("the memory of docker's VM", 1, true))
        assert.is_nil(other:find('Docker Desktop', 1, true))
      end)

      it('says nothing of the kind for another language, or on Linux', function()
        on_docker_desktop()
        assert.is_true(config.save(root, bound_config()))
        health.check()
        assert.equals(0, #matching('cargo check'))

        vim.fn.has = function(feature)
          if feature == 'linux' then
            return 1
          end
          return originals.has(feature)
        end
        assert.is_true(config.save(root, bound_config({ languages = { enabled = { 'rust' } } })))
        report = {}
        health.check()
        assert.equals(0, #matching('cargo check'))
      end)
    end)

    it('reports the bound container, its mount and no strays', function()
      assert.is_true(config.save(root, bound_config()))
      resolved_app = app_table({
        mounts = { { type = 'bind', source = root, destination = '/app', rw = true } },
      })

      health.check()

      assert.same({}, lines('error'))
      assert.equals(1, #matching('bound to `myapp%-app%-1`'))
      assert.equals(1, #matching('mounts the project at /app'))
      assert.equals(1, #matching('no stray tooling containers'))
    end)

    describe('the container watcher', function()
      local original_current, original_watching

      before_each(function()
        original_current, original_watching = session.current, session.watching
        assert.is_true(config.save(root, bound_config()))
      end)

      after_each(function()
        session.current, session.watching = original_current, original_watching
      end)

      it('is reported while this Neovim is connected and watching', function()
        session.current = function()
          return { root = root }
        end
        session.watching = function()
          return true
        end

        health.check()

        assert.equals(1, #matching('watching container for changes'))
        assert.equals(0, #matching('not watching'))
      end)

      it('warns, with the way out, when connected but not watching', function()
        session.current = function()
          return { root = root }
        end
        session.watching = function()
          return false
        end

        health.check()

        local warning = matching('not watching the container')
        assert.equals(1, #warning)
        assert.equals(':RiftConnect', warning[1].advice[1]:match(':RiftConnect'))
      end)

      it('says nothing when this Neovim has not connected', function()
        session.current = function()
          return nil
        end

        health.check()

        assert.equals(0, #matching('watching'))
        assert.equals(0, #matching('not watching'))
      end)
    end)

    it('warns about a stopped container without calling it an error', function()
      assert.is_true(config.save(root, bound_config()))
      resolved_app = app_table({ running = false })

      health.check()

      assert.same({}, lines('error'))
      assert.equals(1, #matching('is stopped'))
    end)

    it('warns when no bind mount covers the project', function()
      assert.is_true(config.save(root, bound_config()))

      health.check()

      local said = matching('no bind mount covering')
      assert.equals(1, #said)
      -- "LSP is unaffected" was not true for a language whose dependencies
      -- live in the project directory.
      assert.is_nil(table.concat(said[1].advice, '\n'):find('unaffected', 1, true))
    end)

    it('names the other checkout a worktree is bound to, not a mount of the project', function()
      assert.is_true(config.save(root, bound_config()))
      -- As `resolve` hands it back: the bind already moved onto this worktree.
      resolved_app = app_table({
        mounts = {
          {
            type = 'bind',
            source = root,
            destination = '/src',
            rw = true,
            moved_from = '/code/c-main',
          },
        },
        other_checkout = '/code/c-main',
      })

      health.check()

      local said = matching('runs the code in /code/c%-main')
      assert.equals(1, #said)
      assert.truthy(table.concat(said[1].advice, '\n'):find('at /src', 1, true))
      assert.equals(0, #matching('mounts the project'))
    end)

    it('is red when the bound container cannot be resolved', function()
      assert.is_true(config.save(root, bound_config()))
      resolved_app = nil
      resolve_err = { kind = 'none', message = 'rift: container `myapp-app-1` not found' }

      health.check()

      assert.equals(1, #lines('error'))
      assert.equals(1, #matching('not found'))
    end)

    it('says nothing about snapshots when there are none', function()
      assert.is_true(config.save(root, bound_config()))

      health.check()

      assert.same({}, matching('snapshot'))
    end)

    it('counts the snapshot images of the app container and removes nothing', function()
      assert.is_true(config.save(root, bound_config()))
      docker_responses.image = { 'sha256:aaaa\nsha256:bbbb\n', 0 }

      health.check()

      local found = matching('2 snapshot image%(s%)')
      assert.equals(1, #found)
      assert.equals('info', found[1].level)
      assert.is_truthy(found[1].advice[1]:find(':RiftCleanup', 1, true))
      for _, call in ipairs(docker_calls) do
        assert.is_false(call[1] == 'image' and call[2] == 'rm')
      end
    end)

    it('counts strays from dead sessions and removes nothing', function()
      assert.is_true(config.save(root, bound_config()))
      docker_responses.ps = {
        table.concat({
          'c0ffee01\t' .. vim.fn.getpid() .. '\trift-proj-ty-' .. vim.fn.getpid(),
          'c0ffee02\t' .. DEAD_PID .. '\trift-proj-ty-' .. DEAD_PID,
          -- Another host's: whether its Neovim is alive is not ours to say.
          'c0ffee03\t' .. DEAD_PID .. '-abc123\trift-proj-ty-x\tlsp\tsome-other-host',
        }, '\n'),
        0,
      }

      health.check()

      assert.equals(1, #matching('1 tooling container%(s%) left behind'))
      assert.same(
        {},
        vim.tbl_filter(function(call)
          return call[1] == 'rm'
        end, docker_calls)
      )
    end)

    describe("the engine's VM, on macOS", function()
      local probes

      --- `docker info` as `engine` answers it, on a Mac.
      local function on_mac(os_name, name)
        vim.fn.has = function(feature)
          if feature == 'linux' then
            return 0
          end
          return originals.has(feature)
        end
        docker_responses.info = {
          string.format('/usr/bin/docker-init\t8214155264\t8\t%s\t%s\n', os_name, name),
          0,
        }
      end

      --- The probe answers `/proc/mounts` with the project on `fstype`, then
      --- `cmdline`.
      local function shared_over(fstype, cmdline)
        run.probe = function(_, _, _, entrypoint, args)
          probes[#probes + 1] = { entrypoint = entrypoint, args = args }
          return string.format(
            'overlay / overlay rw 0 0\nshare %s %s rw 0 0\n%s\n',
            root:gsub(' ', '\\040'),
            fstype,
            cmdline or 'console=hvc0'
          ),
            nil,
            0
        end
      end

      before_each(function()
        probes = {}
        assert.is_true(config.save(root, bound_config()))
      end)

      it('names a synchronized file share the project sits on, on Docker Desktop', function()
        on_mac('Docker Desktop', 'docker-desktop')
        vim.fn.writefile({
          vim.json.encode({ SynchronizedDirectories = { vim.fs.normalize(root) } }),
        }, root .. '/settings-store.json')

        health.check()

        assert.equals(1, #matching('on the synchronized file share'))
      end)

      it('warns about gRPC FUSE, with the measured cost and the setting that fixes it', function()
        on_mac('Docker Desktop', 'docker-desktop')
        shared_over('fuse.grpcfuse')

        health.check()

        local warning = matching('over gRPC FUSE')
        assert.equals(1, #warning)
        assert.equals('warn', warning[1].level)
        assert.is_truthy(warning[1].msg:find('3.5-4x slower than VirtioFS', 1, true))
        assert.is_truthy(warning[1].advice[1]:find('VirtioFS', 1, true))
        assert.same({ entrypoint = 'cat', args = { '/proc/mounts', '/proc/cmdline' } }, probes[1])
      end)

      it(
        "says what Docker VMM trades, and points a Docker Desktop user at OrbStack's numbers",
        function()
          on_mac('Docker Desktop', 'docker-desktop')
          shared_over('fakeowner', 'console=hvc0 sailor.x=1')

          health.check()

          assert.equals(1, #matching('runs on Docker VMM'))
          assert.equals(1, #matching('over fakeowner$'))
          assert.equals(1, #matching("OrbStack's file sharing measured 2%-3x faster"))
          -- The figures of the table it points at, `:h rift-macos-performance`.
          assert.equals(1, #matching('2%.2%-2%.5 s instead of 6%.9%-7%.2 s'))
          assert.same({}, lines('error'))
        end
      )

      it('says nothing about Docker Desktop on OrbStack, and names the share it uses', function()
        on_mac('OrbStack', 'orbstack')
        shared_over('virtiofs', 'console=hvc0 sailor.x=1')

        health.check()

        assert.equals(1, #matching('^engine: OrbStack$'))
        assert.equals(1, #matching("reaches docker's VM over virtiofs"))
        assert.same({}, matching('Docker Desktop'))
        assert.same({}, matching('synchronized file share'))
        assert.same({}, matching('Docker VMM'))
      end)

      it('says the share was not checked when the image has no cat', function()
        on_mac('OrbStack', 'orbstack')

        health.check()

        assert.equals(1, #matching('not checked: the image has no `cat`'))
      end)

      it('runs no probe against a remote daemon', function()
        on_mac('Docker Desktop', 'docker-desktop')
        shared_over('virtiofs')
        remote_message = 'rift: the docker engine at ssh://box is remote'

        health.check()

        assert.same({}, probes)
      end)

      it('runs none of it on Linux', function()
        shared_over('ext4')

        if vim.fn.has('linux') == 1 then
          health.check()
          assert.same({}, probes)
          assert.same({}, matching('synchronized file share'))
        end
      end)
    end)
  end)
end)

describe('rift.lsp.health', function()
  local root, cache, report, docker_responses, resolved_app, resolve_err
  local originals = {}

  local function stub_health()
    local function push(level)
      return function(msg, advice)
        report[#report + 1] = { level = level, msg = msg, advice = advice }
      end
    end
    vim.health.start = push('start')
    vim.health.ok = push('ok')
    vim.health.info = push('info')
    vim.health.warn = push('warn')
    vim.health.error = push('error')
  end

  local function lines(level)
    return vim.tbl_filter(function(line)
      return level and line.level == level or (not level and line.level ~= 'start')
    end, report)
  end

  local function matching(pattern)
    return vim.tbl_filter(function(line)
      return line.msg:match(pattern) ~= nil
    end, report)
  end

  local function bound_config(over)
    return vim.tbl_deep_extend('force', {
      version = 1,
      docker = { bin = 'docker', args = {} },
      run = { extra_args = {} },
      languages = { enabled = { 'python' } },
      container = { name = 'myapp-app-1', id = 'aaa111aaa111', image = IMAGE },
    }, over or {})
  end

  --- Put the `ty` artifact where `run.bin_mount` will look for it.
  local function install_artifact()
    local dir = cache .. '/bin/linux-arm64'
    vim.fn.mkdir(dir, 'p')
    vim.fn.writefile({ '' }, dir .. '/ty')
  end

  before_each(function()
    root, cache = scratch(), scratch()
    report = {}
    resolved_app, resolve_err = app_table(), nil
    docker_responses = { ps = { '', 0 } }

    originals = {
      health = {
        start = vim.health.start,
        ok = vim.health.ok,
        info = vim.health.info,
        warn = vim.health.warn,
        error = vim.health.error,
      },
      docker_run = docker.run,
      resolve = container.resolve,
      probe = run.probe,
      cache_dir = run.cache_dir,
      config_root = config.root,
      attached = lsp.attached,
      requires = adapters_ty.requires,
      foreign_clients = lsp.foreign_clients,
      client = lsp.client,
    }

    stub_health()
    -- The requires check goes through `lsp.requirement`, memoised per
    -- image: a test that stubs the probe must not inherit an earlier answer.
    lsp.forget()
    -- No container answers a unit test: docker could not run the probe.
    run.probe = function()
      return nil, 'probe exited 125', 125, ''
    end

    docker.run = function(_, args)
      local response = docker_responses[args[1]] or { '', 0 }
      return response[1] or '', response[2] or 0, response[3] or ''
    end
    container.resolve = function()
      return resolved_app, resolve_err
    end
    run.cache_dir = function()
      return cache
    end
    config.root = function()
      return root
    end
    lsp.attached = {}

    assert.is_true(config.save(root, bound_config()))
  end)

  after_each(function()
    for name, fn in pairs(originals.health) do
      vim.health[name] = fn
    end
    docker.run = originals.docker_run
    container.resolve = originals.resolve
    run.probe = originals.probe
    run.cache_dir = originals.cache_dir
    config.root = originals.config_root
    lsp.attached = originals.attached
    adapters_ty.requires = originals.requires
    lsp.foreign_clients = originals.foreign_clients
    lsp.client = originals.client
  end)

  describe('lsp.owns_cmd()', function()
    local cfg = { docker = { bin = 'docker', args = {} } }

    it('recognises a rift docker run argv', function()
      assert.is_true(lsp.owns_cmd(cfg, { 'docker', 'run', '--rm', '-i' }))
    end)

    it('accounts for docker.args between the binary and `run`', function()
      local remote = { docker = { bin = 'docker', args = { '--context', 'colima' } } }
      assert.is_true(lsp.owns_cmd(remote, { 'docker', '--context', 'colima', 'run', '--rm' }))
      assert.is_false(lsp.owns_cmd(remote, { 'docker', 'run', '--rm' }))
    end)

    it('rejects another plugins cmd, a podman one, and a function', function()
      assert.is_false(lsp.owns_cmd(cfg, { 'ty', 'server' }))
      assert.is_false(lsp.owns_cmd(cfg, { 'podman', 'run' }))
      assert.is_false(lsp.owns_cmd(cfg, { 'docker' }))
      assert.is_false(lsp.owns_cmd(cfg, function() end))
      assert.is_false(lsp.owns_cmd(cfg, nil))
    end)
  end)

  describe('check()', function()
    -- First, deliberately: `vim.lsp.config` entries cannot be removed once
    -- set, so the tests below that register `ty` would leak into this one.
    it('says a server is not registered before any connect', function()
      assert.is_nil(vim.lsp.config['ty'])
      install_artifact()

      lsp_health.check()

      assert.equals(1, #matching('ty: not registered yet'))
    end)

    it('reports the cached artifact for the images platform', function()
      install_artifact()

      lsp_health.check()

      assert.equals(1, #matching('ty: /opt/rift/ty present for linux/arm64 %(latest%)'))
      assert.same({}, lines('error'))
    end)

    it('checks the versioned path a pinned server runs, not the shared link', function()
      -- The link is `latest`'s, and every project on the machine shares it:
      -- a check that looked at it would pass while the pin was missing.
      install_artifact()
      assert.is_true(config.save(
        root,
        bound_config({
          adapters = { lsp = { overrides = { ty = { version = 'v0.0.70' } } } },
        })
      ))

      lsp_health.check()

      assert.equals(1, #matching('ty: no ty in the cache for linux/arm64'))

      local dir = cache .. '/bin/linux-arm64/versions/ty/v0.0.70'
      vim.fn.mkdir(dir, 'p')
      vim.fn.writefile({ '' }, dir .. '/ty')
      report = {}

      lsp_health.check()

      assert.equals(
        1,
        #matching('ty: /opt/rift/versions/ty/v0.0.70/ty present for linux/arm64 %(v0.0.70%)')
      )
      assert.same({}, lines('error'))
    end)

    it('is red when the artifact is not in the cache', function()
      lsp_health.check()

      assert.equals(1, #matching('ty: no ty in the cache for linux/arm64'))
      assert.equals(1, #lines('error'))
    end)

    it('is red when a js bundle has its node but not its bundle', function()
      -- `bin` is only the runtime for a js_bundle. A cache with node in it
      -- and no bundle would otherwise look complete and fail at attach.
      assert.is_true(
        config.save(
          root,
          bound_config({ adapters = { lsp = { servers = { python = 'pyright' } } } })
        )
      )
      local dir = cache .. '/bin/linux-arm64'
      vim.fn.mkdir(dir, 'p')
      vim.fn.writefile({ '' }, dir .. '/node-gnu')

      lsp_health.check()

      -- The runtime is present, so only the bundle is reported missing --
      -- and the message names which half it was.
      assert.equals(1, #matching('pyright: no pyright bundle in the cache'))
      assert.equals(1, #lines('error'))
    end)

    it('is happy when both halves of a js bundle are cached', function()
      assert.is_true(
        config.save(
          root,
          bound_config({ adapters = { lsp = { servers = { python = 'pyright' } } } })
        )
      )
      local dir = cache .. '/bin/linux-arm64'
      vim.fn.mkdir(dir .. '/lib/js/pyright', 'p')
      vim.fn.writefile({ '' }, dir .. '/node-gnu')
      vim.fn.writefile({ '' }, dir .. '/lib/js/pyright/langserver.index.js')

      lsp_health.check()

      -- The runtime is the entrypoint; the bundle travels beside it.
      assert.equals(1, #matching('pyright: /opt/rift/node%-gnu present for'))
      assert.same({}, lines('error'))
    end)

    it("says rift's Node runs through rift's runtime in a musl image without libstdc++", function()
      assert.is_true(
        config.save(
          root,
          bound_config({ adapters = { lsp = { servers = { python = 'pyright' } } } })
        )
      )
      local dir = cache .. '/bin/linux-arm64'
      vim.fn.mkdir(dir .. '/lib/js/pyright', 'p')
      vim.fn.writefile({ '' }, dir .. '/node-musl')
      vim.fn.writefile({ '' }, dir .. '/lib/js/pyright/langserver.index.js')
      run.probe = function(_, _, _, entrypoint)
        if entrypoint == '/opt/rift/node-musl' then
          return nil,
            'missing',
            127,
            'Error loading shared library libgcc_s.so.1: No such file or directory'
        end
        -- musl's loader, which exits 1 on `--version`.
        return nil, 'probe exited 1', 1, ''
      end

      lsp_health.check()

      -- RIFT-52: no longer a refusal. The attach serves it through rift's
      -- runtime, and health says so, with the package as the alternative.
      local reported = matching("runs rift's glibc Node through rift's own runtime")
      assert.equals(1, #reported)
      assert.equals('info', reported[1].level)
      assert.is_truthy(reported[1].msg:find('libgcc_s.so.1', 1, true), reported[1].msg)
      assert.is_truthy(reported[1].advice[1]:find('apk add --no-cache libstdc++', 1, true))
      assert.same({}, matching('cannot run in container'))
    end)

    it('is red when the image has no binary the adapter requires', function()
      install_artifact()
      adapters_ty.requires = { { bin = 'go', why = 'gopls resolves dependencies via `go list`' } }
      run.probe = function()
        return nil, 'missing'
      end

      lsp_health.check()

      local reported = matching('`go` is not present in image')
      assert.equals(1, #reported)
      -- The adapter's own `why` is the advice, so the report says what the
      -- binary is for rather than only that it is absent.
      assert.is_truthy(
        vim.tbl_contains(reported[1].advice, 'gopls resolves dependencies via `go list`')
      )
    end)

    it('accepts a required binary that exits non-zero for --version', function()
      install_artifact()
      adapters_ty.requires = { { bin = 'go', why = 'because' } }
      run.probe = function()
        return nil, 'flag provided but not defined: --version'
      end

      lsp_health.check()

      assert.equals(1, #matching('`go` present in the image'))
      assert.same({}, lines('error'))
    end)

    it('is not bound before :RiftInit', function()
      assert.is_true(config.save(root, { version = 1 }))

      lsp_health.check()

      assert.equals(1, #matching('not bound; run :RiftInit'))
      assert.same({}, lines('error'))
    end)

    it('warns when no language is enabled and none can be inferred', function()
      assert.is_true(config.save(root, bound_config({ languages = { enabled = {} } })))

      lsp_health.check()

      assert.equals(1, #matching('no language detected'))
    end)

    it('is red when an attached clients tooling container is gone', function()
      install_artifact()
      lsp.attached = {
        ty = {
          container = 'rift-proj-ty-1',
          cfg = {},
          root = root,
          exit = { code = 1, signal = 0 },
        },
      }

      lsp_health.check()

      local gone = matching('tooling container rift%-proj%-ty%-1 is gone')
      assert.equals(1, #gone)
      assert.equals('error', gone[1].level)
      assert.is_truthy(table.concat(gone[1].advice, '\n'):find('exit code 1', 1, true))
    end)

    it('says a server that has not started yet waits for its filetype, not that it died', function()
      -- A server rift enabled for a language whose files are not open, such as
      -- `tsc` for the `package.json` in a Python project. Neovim starts it on
      -- the first buffer of its filetype; until then there is no client and no
      -- container, and nothing has gone wrong.
      install_artifact()
      lsp.attached = {
        ty = { container = 'rift-proj-ty-1', cfg = {}, root = root, filetypes = { 'python' } },
      }
      lsp.client = function()
        return nil
      end

      lsp_health.check()

      assert.same({}, matching('is gone'))
      assert.same({}, lines('error'))
      local waiting = matching('^ty: enabled; starts when a python buffer is opened')
      assert.equals(1, #waiting)
      assert.equals('info', waiting[1].level)
    end)

    it('says a server stopped on request is stopped, not that it died', function()
      -- `:lsp stop`, whatever the exit code: `tsc` exits 1 even then.
      install_artifact()
      lsp.attached = {
        ty = {
          container = 'rift-proj-ty-1',
          cfg = {},
          root = root,
          filetypes = { 'python' },
          exit = { code = 1, signal = 0, stopped = true },
        },
      }
      lsp.client = function()
        return nil
      end

      lsp_health.check()

      assert.same({}, lines('error'))
      local stopped = matching('^ty: stopped on request')
      assert.equals(1, #stopped)
      assert.equals('info', stopped[1].level)
    end)

    it('is red when the client is up but its tooling container is gone', function()
      install_artifact()
      lsp.attached = {
        ty = { container = 'rift-proj-ty-1', cfg = {}, root = root, filetypes = { 'python' } },
      }
      lsp.client = function()
        return { initialized = true }
      end

      lsp_health.check()

      local gone = matching('tooling container rift%-proj%-ty%-1 is gone')
      assert.equals(1, #gone)
      assert.equals('error', gone[1].level)
    end)

    it('is happy when the tooling container is in docker ps', function()
      install_artifact()
      lsp.attached = { ty = { container = 'rift-proj-ty-1', cfg = {}, root = root } }
      docker_responses.ps = { 'c0ffee01\t' .. vim.fn.getpid() .. '\trift-proj-ty-1', 0 }

      lsp_health.check()

      assert.equals(1, #matching('tooling container rift%-proj%-ty%-1 is running'))
      assert.same({}, lines('error'))
    end)

    it('warns when rift was set up after a server it would have held had started', function()
      install_artifact()
      local late = guard.late
      guard.late = function()
        return { 'ty' }
      end

      local ok, err = pcall(lsp_health.check)
      guard.late = late
      assert.is_true(ok, tostring(err))

      local warning = matching('^ty already running when rift was set up')
      assert.equals(1, #warning)
      assert.equals('warn', warning[1].level)
    end)

    it('warns about a host type checker on the project, and only lists the rest', function()
      install_artifact()
      lsp.attached = { ty = { container = 'rift-proj-ty-1', cfg = {}, root = root } }
      docker_responses.ps = { 'c0ffee01\t' .. vim.fn.getpid() .. '\trift-proj-ty-1', 0 }

      local asked_root
      lsp.foreign_clients = function(_, r)
        asked_root = r
        local function host(name, cmd)
          return {
            name = name,
            cmd = cmd,
            filetypes = { 'python' },
            alongside = { 'ty' },
            adapter = (adapters.get(name)),
          }
        end
        return {
          host('pylsp', { 'pylsp' }),
          host('pyright', { 'pyright-langserver', '--stdio' }),
          host('ruff', { 'ruff', 'server' }),
        }
      end

      lsp_health.check()

      assert.equals(root, asked_root)

      local pyright =
        matching("^pyright: attached to python buffers from the host, beside rift's ty")
      assert.equals(1, #pyright)
      assert.equals('warn', pyright[1].level)
      assert.is_true(vim.tbl_contains(pyright[1].advice, 'cmd: pyright-langserver --stdio'))

      assert.equals('info', matching('^pylsp: attached')[1].level)
      assert.equals('info', matching('^ruff: attached')[1].level)
    end)

    it('reports what a language warns about, with its advice', function()
      install_artifact()
      local languages = require('rift.languages')
      local original_warnings = languages.warnings
      languages.warnings = function(_, _, _, lang)
        return {
          {
            message = lang .. ' packages will not resolve: nothing mounts them',
            advice = { 'bind-mount the project', 'or install them on the host' },
          },
        }
      end

      local ok, err = pcall(lsp_health.check)
      languages.warnings = original_warnings
      assert.is_true(ok, err)

      local said = matching('^python packages will not resolve')
      assert.equals(1, #said)
      assert.equals('warn', said[1].level)
      assert.same({ 'bind-mount the project', 'or install them on the host' }, said[1].advice)
    end)

    it("reports what a language's rule says about its choice, not 'no adapter yet'", function()
      install_artifact()
      local languages = require('rift.languages')
      local original_default = languages.default_servers
      languages.default_servers = function(_, _, _, lang)
        return {}, {
          level = 'warn',
          message = 'no checker for ' .. lang .. ': nothing to run it with',
          advice = { 'install it' },
        }
      end

      local ok, err = pcall(lsp_health.check)
      languages.default_servers = original_default
      assert.is_true(ok, err)

      local said = matching('^no checker for python')
      assert.equals(1, #said)
      assert.equals('warn', said[1].level)
      assert.same({ 'install it' }, said[1].advice)
      -- The rule decided on nothing; it is not that rift lacks an adapter.
      assert.equals(0, #matching('no LSP adapter yet'))
    end)

    it('names the primary that answers for the language', function()
      install_artifact()

      lsp_health.check()

      assert.equals(1, #matching('python: ty answers for this language'))
    end)

    it('reports the checker that was passed over, and how to keep it', function()
      install_artifact()

      -- Both enabled in this Neovim, nothing explicit in .rift.json: the
      -- one-primary rule picks ty and this report has to say so, or a
      -- pyright user sees a server silently missing and no reason why.
      local original = vim.lsp.is_enabled
      vim.lsp.is_enabled = function(name)
        return name == 'ty' or name == 'pyright'
      end
      adapters.forget()

      lsp_health.check()

      vim.lsp.is_enabled = original
      adapters.forget()

      assert.equals(1, #matching('python: ty answers for this language; pyright passed over'))
      assert.same({}, lines('error'))
    end)

    it('warns about an attached server the project no longer asks for', function()
      -- The old blind spot: the per-server checks walk the *desired* set, so
      -- a stale client was invisible to every one of them and the report
      -- called it healthy.
      install_artifact()
      lsp.attached = { pyright = { container = 'rift-proj-pyright-1', cfg = {}, root = root } }
      docker_responses.ps = { 'c0ffee01\t' .. vim.fn.getpid() .. '\trift-proj-pyright-1', 0 }

      lsp_health.check()

      assert.equals(1, #matching('pyright: attached, but not a server this project asks for'))
    end)

    it('recognises the config it wrote itself', function()
      install_artifact()
      vim.lsp.config('ty', { cmd = { 'docker', 'run', '--rm', '-i' } })

      lsp_health.check()

      assert.equals(1, #matching("ty: vim.lsp.config is rift's"))
    end)

    it("warns when the registered cmd is not rift's, without blaming a plugin", function()
      -- The usual writer is the user's own config, registering its servers
      -- after rift connected.
      install_artifact()
      vim.lsp.config('ty', { cmd = { 'ty', 'server' } })

      lsp_health.check()

      local warned = matching('ty: configured with a cmd rift did not write')
      assert.equals(1, #warned)
      assert.equals(0, #matching('another plugin'))
      assert.is_true(
        vim.tbl_contains(warned[1].advice, "run :RiftConnect to put rift's config back")
      )
    end)

    it("counts the later writes the guard kept rift's cmd over", function()
      install_artifact()
      guard.apply('ty', { cmd = { 'docker', 'run', '--rm', '-i' } })
      vim.lsp.config['ty'] = { cmd = { 'ty', 'server' } }

      lsp_health.check()
      guard.reset()

      assert.equals(1, #matching("ty: vim.lsp.config is rift's"))
      assert.equals(1, #matching("ty: kept rift's cmd over 1 later vim.lsp.config write$"))
    end)

    it('says later writes are guarded while rift has servers attached', function()
      install_artifact()
      guard.apply('rift_health_guarded', { cmd = { 'docker', 'run' } })

      lsp_health.check()
      guard.reset()

      local said = matching("later vim.lsp.config writes to rift's servers keep rift's cmd")
      assert.equals(1, #said)
      assert.equals('ok', said[1].level)
    end)

    it('warns when the guard could not install', function()
      install_artifact()
      local status = guard.status
      guard.status = function()
        return 'unavailable'
      end

      lsp_health.check()
      guard.status = status

      local warned = matching('vim.lsp.config writes are not guarded on this Neovim')
      assert.equals(1, #warned)
      assert.equals('warn', warned[1].level)
    end)
  end)
end)
