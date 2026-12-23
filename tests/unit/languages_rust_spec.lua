--- Rust toolchain introspection, the build directory that keeps
--- rust-analyzer's `cargo check` out of the developer's own `target/`, and
--- the std source rift delivers when the image has none.
local languages = require('rift.languages')
local log = require('rift.log')
local rust = require('rift.languages.rust')
local rust_src = require('rift.provision.rust_src')
local rift = require('rift')
local run = require('rift.run')
local volume = require('rift.volume')
local H = require('tests.helpers')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'myapp-app-1',
  image = 'sha256:' .. string.rep('a', 64),
  image_ref = 'myapp:latest',
  running = true,
  user = '',
  env = { 'PATH=/usr/local/cargo/bin:/usr/bin:/bin', 'CARGO_HOME=/usr/local/cargo' },
  workdir = '/app',
  mounts = {},
  platform = 'linux/arm64',
}

local ROOT = '/Users/me/proj'

local COMMIT = '48a229ceaefd4985c50990b14116b6d856af0985'
local SYSROOT = '/usr/local/rustup/toolchains/1.98.1-aarch64-unknown-linux-gnu'
local SRC_PROBE = SYSROOT .. '/lib/rustlib/src/rust/library/core/Cargo.toml'

--- `rustc -vV`, `rustc --print sysroot`, and a sysroot without the source
--- (docker's 127 for an entrypoint that is not there).
local RUSTC = {
  {
    entrypoint = 'rustc',
    arg = '-vV',
    stdout = table.concat({
      'rustc 1.98.1 (48a229cea 2026-09-01)',
      'binary: rustc',
      'commit-hash: ' .. COMMIT,
      'commit-date: 2026-09-01',
      'host: aarch64-unknown-linux-gnu',
      'release: 1.98.1',
      'LLVM version: 22.1.8',
      '',
    }, '\n'),
  },
  { entrypoint = 'rustc', arg = '--print', stdout = SYSROOT .. '\n' },
  { entrypoint = SRC_PROBE, code = 127 },
}

local cfg = H.cfg

local stub_system = H.stub_system

---@param env string[] `KEY=value` lines, as `.Config.Env` has them
---@return table app
local function with_env(env)
  return vim.tbl_extend('force', APP, { env = env })
end

describe('rift.languages.rust', function()
  local cache, original_cache_dir, restore, _
  local original_ensure, original_warn = rust_src.ensure, log.warn

  before_each(function()
    -- `resolve` memoises per container for the session; without this each test
    -- after the first would read the previous test's answer.
    languages.forget()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
    -- The volume paths have tests of their own below; these count calls.
    rift.options.volumes = false
  end)

  after_each(function()
    if restore then
      restore()
      restore = nil
    end
    rift.options.volumes = true
    run.cache_dir = original_cache_dir
    rust_src.ensure = original_ensure
    log.warn = original_warn
    vim.fn.delete(cache, 'rf')
  end)

  it('answers from the saved toolchain without asking the image', function()
    -- rust-analyzer resolves the toolchain through `cargo` on the image's
    -- `PATH`, and the preflight already checked `cargo` is there. The one
    -- question this module asks -- which `rustc`, and whether it has std's
    -- source -- is asked once per container and saved.
    _, restore = stub_system(RUSTC)
    languages.resolve(cfg(), APP, ROOT, 'rust')
    restore()
    languages.forget()

    local calls
    calls, restore = stub_system(RUSTC)
    local resolved = languages.resolve(cfg(), APP, ROOT, 'rust')

    assert.same({}, calls)
    assert.equals('/usr/local/cargo', resolved.info.cargo_home)
    assert.equals(ROOT, resolved.workdir)
    assert.equals('rift', resolved.info.std_source)
  end)

  describe("std's source", function()
    it('asks rustc which toolchain it is and whether its sysroot has the source', function()
      local calls
      calls, restore = stub_system(RUSTC)

      local resolved = languages.resolve(cfg(), APP, ROOT, 'rust')

      -- `rustc -vV` and `rustc --print sysroot`, then the sysroot's source.
      assert.equals(3, #calls)
      assert.equals(SRC_PROBE, H.entrypoint(calls[3].argv))
      assert.equals('rift', resolved.info.std_source)
      assert.same(
        { release = '1.98.1', commit = COMMIT, date = '2026-09-01' },
        resolved.info.toolchain
      )
      -- Nothing is downloaded or mounted by resolve: `:checkhealth` asks it too.
      assert.is_nil(resolved.env.RUST_SRC_PATH)
    end)

    it('leaves std to the image when its sysroot has the source', function()
      _, restore = stub_system({ RUSTC[1], RUSTC[2], { entrypoint = SRC_PROBE, code = 126 } })

      local resolved = languages.resolve(cfg(), APP, ROOT, 'rust')
      local ensured = 0
      rust_src.ensure = function()
        ensured = ensured + 1
      end
      resolved = languages.deliver(cfg(), APP, ROOT, 'rust', resolved)

      assert.equals('image', resolved.info.std_source)
      assert.equals(0, ensured)
      assert.is_nil(resolved.env.RUST_SRC_PATH)
    end)

    it('leaves a RUST_SRC_PATH the app sets alone, and asks nothing', function()
      local calls
      calls, restore = stub_system(RUSTC)

      local app = with_env({ 'PATH=/usr/bin', 'RUST_SRC_PATH=/src/rust/library' })
      local resolved = languages.resolve(cfg(), app, ROOT, 'rust')

      assert.same({}, calls)
      assert.equals('app_env', resolved.info.std_source)
    end)

    it('saves nothing when docker could not run the probe', function()
      _, restore = stub_system({ { entrypoint = 'rustc', code = 125, stderr = 'daemon gone' } })
      local resolved = languages.resolve(cfg(), APP, ROOT, 'rust')
      restore()
      languages.forget()

      assert.is_nil(resolved.info.std_source)

      local calls
      calls, restore = stub_system(RUSTC)
      resolved = languages.resolve(cfg(), APP, ROOT, 'rust')
      assert.equals(3, #calls)
      assert.equals('rift', resolved.info.std_source)
    end)

    it('asks again when the project changes its toolchain file', function()
      local root = H.scratch()
      _, restore = stub_system(RUSTC)
      languages.resolve(cfg(), APP, root, 'rust')
      restore()
      languages.forget()

      -- rustup picks the toolchain from this file, so the saved answer may
      -- be another toolchain's.
      vim.fn.writefile({ '[toolchain]', 'channel = "1.97.0"' }, root .. '/rust-toolchain.toml')
      local calls
      calls, restore = stub_system(RUSTC)
      languages.resolve(cfg(), APP, root, 'rust')
      vim.fn.delete(root, 'rf')

      assert.equals(3, #calls)
    end)

    describe('a toolchain file naming a toolchain the image lacks', function()
      local MISSING = {
        {
          entrypoint = 'rustc',
          code = 1,
          stderr = "error: toolchain '1.97.0-aarch64-unknown-linux-gnu' is not installed\n"
            .. 'help: run `rustup toolchain install` to install it\n',
        },
      }
      local root

      before_each(function()
        root = H.scratch()
        vim.fn.writefile({ '[toolchain]', 'channel = "1.97.0"' }, root .. '/rust-toolchain.toml')
      end)

      after_each(function()
        vim.fn.delete(root, 'rf')
      end)

      it('asks rustc with auto-install off, so rustup answers instead of installing', function()
        local calls
        calls, restore = stub_system(MISSING)

        local resolved = languages.resolve(cfg(), APP, root, 'rust')

        assert.equals('1.97.0-aarch64-unknown-linux-gnu', resolved.info.toolchain_missing)
        assert.is_nil(resolved.info.std_source)
        -- Both `rustc` probes, and nothing asked of a sysroot.
        assert.equals(2, #calls)
        for _, call in ipairs(calls) do
          local envfile = call.argv[H.index_of(call.argv, '--env-file') + 1]
          assert.is_true(
            vim.tbl_contains(vim.fn.readfile(envfile), 'RUSTUP_AUTO_INSTALL=0'),
            envfile
          )
        end
      end)

      it('says so, naming the file, the toolchain and both fixes', function()
        _, restore = stub_system(MISSING)

        local warnings = languages.warnings(cfg(), APP, root, 'rust')

        assert.equals(1, #warnings)
        local w = warnings[1]
        assert.is_truthy(w.message:find('rust-toolchain.toml asks for Rust toolchain', 1, true))
        assert.is_truthy(w.message:find('1.97.0-aarch64-unknown-linux-gnu', 1, true))
        assert.is_truthy(w.message:find('myapp:latest', 1, true))
        assert.is_truthy(w.advice[1]:find('`RUN rustup toolchain install 1.97.0`', 1, true))
        assert.is_truthy(w.advice[2]:find('RUSTUP_HOME (/usr/local/rustup)', 1, true))
      end)

      it('saves the answer, so a later session asks nothing', function()
        _, restore = stub_system(MISSING)
        languages.resolve(cfg(), APP, root, 'rust')
        restore()
        languages.forget()

        local calls
        calls, restore = stub_system(MISSING)
        local resolved = languages.resolve(cfg(), APP, root, 'rust')

        assert.same({}, calls)
        assert.equals('1.97.0-aarch64-unknown-linux-gnu', resolved.info.toolchain_missing)
      end)

      it('says nothing when the image has the toolchain', function()
        _, restore = stub_system(RUSTC)

        assert.same({}, languages.warnings(cfg(), APP, root, 'rust'))
      end)
    end)

    it('cannot match a source to a rustc without a commit hash', function()
      assert.is_nil(rust.parse_version('rustc 1.85.0\nrelease: 1.85.0\ncommit-hash: unknown\n'))
      assert.same(
        { release = '1.98.1', commit = COMMIT, date = '2026-09-01' },
        rust.parse_version(RUSTC[1].stdout)
      )
    end)

    it('mounts the source read-only and names it in RUST_SRC_PATH', function()
      _, restore = stub_system(RUSTC)
      local resolved = languages.resolve(cfg(), APP, ROOT, 'rust')
      rust_src.ensure = function(toolchain)
        assert.equals('1.98.1', toolchain.release)
        return '/cache/rust-src/1.98.1/rust'
      end

      resolved = languages.deliver(cfg(), APP, ROOT, 'rust', resolved)

      assert.equals('/opt/rift-rust-src/library', resolved.env.RUST_SRC_PATH)
      local mount = resolved.info.extra_mounts[#resolved.info.extra_mounts]
      assert.same(
        { source = '/cache/rust-src/1.98.1/rust', dst = '/opt/rift-rust-src', readonly = true },
        mount
      )
      -- The build directory is still there beside it.
      assert.equals(rust.TARGET_DIR, resolved.info.extra_mounts[1].dst)
    end)

    it('starts the server without it when it cannot be fetched, and says so once', function()
      _, restore = stub_system(RUSTC)
      local resolved = languages.resolve(cfg(), APP, ROOT, 'rust')
      local ensured, warned = 0, {}
      rust_src.ensure = function()
        ensured = ensured + 1
        return nil, 'offline'
      end
      log.warn = function(msg)
        warned[#warned + 1] = msg
      end

      local first = languages.deliver(cfg(), APP, ROOT, 'rust', vim.deepcopy(resolved))
      local second = languages.deliver(cfg(), APP, ROOT, 'rust', vim.deepcopy(resolved))

      assert.is_nil(first.env.RUST_SRC_PATH)
      assert.is_nil(second.env.RUST_SRC_PATH)
      assert.equals(1, ensured)
      assert.equals(1, #warned)
      assert.is_truthy(warned[1]:find('offline', 1, true))
      assert.is_truthy(warned[1]:find('rust-src', 1, true))
    end)
  end)

  describe("the project's crates", function()
    local OFFLINE = {
      entrypoint = 'cargo',
      code = 101,
      stderr = 'error: no matching package named `itoa` found\n'
        .. 'location searched: crates.io index\n'
        .. 'note: offline mode (via `--frozen`) can sometimes cause surprising resolution '
        .. 'failures\n',
    }
    local root

    --- The probes `languages.warnings` ran, by entrypoint.
    local function cargo_calls(calls)
      return vim.tbl_filter(function(call)
        return H.entrypoint(call.argv) == 'cargo'
      end, calls)
    end

    local function warnings(app)
      return languages.warnings(cfg(), app or APP, root, 'rust')
    end

    before_each(function()
      root = H.scratch()
      vim.fn.writefile(
        { '[[package]]', 'name = "itoa"', 'version = "1.0.19"' },
        root .. '/Cargo.lock'
      )
    end)

    after_each(function()
      vim.fn.delete(root, 'rf')
    end)

    it('says they are downloaded on every start when cargo cannot find them offline', function()
      local calls
      calls, restore = stub_system({ RUSTC[1], RUSTC[2], RUSTC[3], OFFLINE })

      local said = warnings()

      assert.equals(1, #said)
      assert.is_truthy(said[1].message:find('downloads this project', 1, true), said[1].message)
      assert.is_truthy(
        said[1].message:find('/usr/local/cargo/registry is not on a volume', 1, true)
      )
      assert.is_truthy(said[1].advice[1]:find('named volume', 1, true))
      assert.is_truthy(said[1].advice[2]:find(':RiftSnapshot', 1, true))

      -- For the image's own target, as rust-analyzer filters it, and
      -- without letting cargo write a lock file into the project.
      local probe = cargo_calls(calls)[1].argv
      assert.is_true(vim.tbl_contains(probe, '--frozen'))
      local i = H.index_of(probe, '--filter-platform')
      assert.equals('aarch64-unknown-linux-gnu', probe[i + 1])
      local envfile = probe[H.index_of(probe, '--env-file') + 1]
      assert.is_true(vim.tbl_contains(vim.fn.readfile(envfile), 'RUSTUP_AUTO_INSTALL=0'))
    end)

    it('says nothing when cargo has them all', function()
      _, restore = stub_system({ RUSTC[1], RUSTC[2], RUSTC[3], { entrypoint = 'cargo' } })

      assert.same({}, warnings())
    end)

    it('saves the answer for the image and the lock file', function()
      _, restore = stub_system({ RUSTC[1], RUSTC[2], RUSTC[3], OFFLINE })
      warnings()
      restore()
      languages.forget()

      local calls
      calls, restore = stub_system({ RUSTC[1], RUSTC[2], RUSTC[3], OFFLINE })
      assert.equals(1, #warnings())
      assert.same({}, cargo_calls(calls))

      -- A new lock file is a new question.
      restore()
      languages.forget()
      vim.fn.writefile(
        { '[[package]]', 'name = "itoa"', 'version = "1.0.20"' },
        root .. '/Cargo.lock'
      )
      calls, restore = stub_system({ RUSTC[1], RUSTC[2], RUSTC[3], OFFLINE })
      warnings()
      assert.equals(1, #cargo_calls(calls))
    end)

    it('asks nothing when the registry is on a volume of the app', function()
      local calls
      calls, restore = stub_system({ RUSTC[1], RUSTC[2], RUSTC[3], OFFLINE })
      local app = vim.tbl_extend('force', APP, {
        mounts = {
          { type = 'volume', name = 'registry', destination = '/usr/local/cargo/registry' },
        },
      })

      assert.same({}, warnings(app))
      assert.same({}, cargo_calls(calls))
    end)

    it('still asks when a git dependency lives outside that volume', function()
      vim.fn.writefile({
        '[[package]]',
        'name = "x"',
        'source = "git+https://example.com/x#abc"',
      }, root .. '/Cargo.lock')
      local calls
      calls, restore = stub_system({ RUSTC[1], RUSTC[2], RUSTC[3], OFFLINE })
      local app = vim.tbl_extend('force', APP, {
        mounts = {
          { type = 'volume', name = 'registry', destination = '/usr/local/cargo/registry' },
        },
      })

      assert.equals(1, #warnings(app))
      assert.equals(1, #cargo_calls(calls))
    end)

    it('says nothing, and asks once a session, when cargo fails for another reason', function()
      local stale = {
        entrypoint = 'cargo',
        code = 101,
        stderr = 'error: the lock file needs to be updated but --frozen was passed to prevent this',
      }
      local calls
      calls, restore = stub_system({ RUSTC[1], RUSTC[2], RUSTC[3], stale })

      assert.same({}, warnings())
      assert.same({}, warnings())
      assert.equals(1, #cargo_calls(calls))

      -- Nothing saved: a later session asks again.
      restore()
      languages.forget()
      calls, restore = stub_system({ RUSTC[1], RUSTC[2], RUSTC[3], stale })
      warnings()
      assert.equals(1, #cargo_calls(calls))
    end)

    it('asks nothing without a Cargo.lock', function()
      vim.fn.delete(root .. '/Cargo.lock')
      local calls
      calls, restore = stub_system({ RUSTC[1], RUSTC[2], RUSTC[3], OFFLINE })

      assert.same({}, warnings())
      assert.same({}, cargo_calls(calls))
    end)

    it('asks nothing when the toolchain itself is missing', function()
      local calls
      calls, restore = stub_system({
        {
          entrypoint = 'rustc',
          code = 1,
          stderr = "error: toolchain '1.97.0-aarch64-unknown-linux-gnu' is not installed",
        },
        OFFLINE,
      })

      local said = warnings()

      assert.equals(1, #said)
      assert.is_truthy(said[1].message:find('asks for Rust toolchain', 1, true))
      assert.same({}, cargo_calls(calls))
    end)
  end)

  describe('the build directory', function()
    it("points cargo at a directory in rift's host cache", function()
      _, restore = stub_system({})

      local resolved = languages.resolve(cfg(), APP, ROOT, 'rust')

      assert.equals(rust.TARGET_DIR, resolved.env.CARGO_TARGET_DIR)
      assert.equals(1, #resolved.info.extra_mounts)

      local mount = resolved.info.extra_mounts[1]
      assert.equals(rust.TARGET_DIR, mount.dst)
      -- Never inside the project: rift's whole footprint on disk is its own
      -- cache, and a `cargo check` writing into the repo would break that.
      assert.is_nil(mount.source:match('^' .. vim.pesc(ROOT)))
      assert.is_truthy(mount.source:match('^' .. vim.pesc(cache) .. '/target/'))
      assert.equals(1, vim.fn.isdirectory(mount.source))
    end)

    it('keys the directory by project and platform', function()
      _, restore = stub_system({})

      local mine = languages.resolve(cfg(), APP, ROOT, 'rust').info.extra_mounts[1].source
      languages.forget()
      local other =
        languages.resolve(cfg(), APP, '/Users/me/other/proj', 'rust').info.extra_mounts[1].source
      languages.forget()
      local amd = languages.resolve(
        cfg(),
        vim.tbl_extend('force', APP, { platform = 'linux/amd64' }),
        ROOT,
        'rust'
      ).info.extra_mounts[1].source

      -- Two checkouts sharing a basename must not share a build directory,
      -- and an amd64 image under Rosetta builds for a different target than
      -- a native arm64 one.
      assert.are_not.equals(mine, other)
      assert.are_not.equals(mine, amd)
      assert.is_truthy(mine:match('/proj%-'))
    end)

    it('yields to a CARGO_TARGET_DIR the app already sets', function()
      _, restore = stub_system({})

      local app = with_env({ 'PATH=/usr/bin', 'CARGO_TARGET_DIR=/build/target' })
      local resolved = languages.resolve(cfg(), app, ROOT, 'rust')

      -- The developer decided where their builds go; rift clones their
      -- runtime rather than arguing with it.
      assert.is_nil(resolved.env.CARGO_TARGET_DIR)
      assert.same({}, resolved.info.extra_mounts)
      assert.equals('/build/target', resolved.info.target_dir)
    end)

    it('is writable by a container running as another uid', function()
      _, restore = stub_system({})

      local source = languages.resolve(cfg(), APP, ROOT, 'rust').info.extra_mounts[1].source
      local mode = assert(vim.uv.fs_stat(source)).mode

      -- `cargo check` fails outright if it cannot write here, and the app's
      -- user need not be the host's.
      assert.equals(7, bit.band(bit.rshift(mode, 3), 7))
      assert.equals(7, bit.band(mode, 7))
    end)
  end)

  describe('on Docker volumes', function()
    local original_target, original_src

    before_each(function()
      rift.options.volumes = true
      original_target, original_src = volume.rust_target, volume.rust_src
    end)

    after_each(function()
      volume.rust_target, volume.rust_src = original_target, original_src
    end)

    it("builds in the volume's target/ once it is ready, and drops the host folder", function()
      local host = cache .. '/target/linux-arm64/' .. run.project_key(ROOT)
      vim.fn.mkdir(host .. '/debug', 'p')
      volume.rust_target = function()
        return 'rift-target-x'
      end

      local resolved = rust.resolve(cfg(), APP, ROOT)

      assert.equals('/opt/rift-target/target', resolved.env.CARGO_TARGET_DIR)
      assert.same(
        { { volume = 'rift-target-x', dst = '/opt/rift-target' } },
        resolved.info.extra_mounts
      )
      assert.equals(0, vim.fn.isdirectory(host))
    end)

    it('keeps the host folder until the volume is ready', function()
      volume.rust_target = function()
        return nil
      end

      local resolved = rust.resolve(cfg(), APP, ROOT)

      assert.equals('/opt/rift-target', resolved.env.CARGO_TARGET_DIR)
      assert.is_string(resolved.info.extra_mounts[1].source)
    end)

    it("mounts std's volume with the host copy beside it once it is ready", function()
      rust_src.ensure = function()
        return '/cache/rust-src/1.98.1-48a229cea/rust-src/lib/rustlib/src/rust'
      end
      volume.rust_src = function()
        return 'rift-rust-src-1.98.1-48a229cea'
      end
      local resolved = {
        env = {},
        info = {
          std_source = 'rift',
          toolchain = { release = '1.98.1', commit = COMMIT },
          extra_mounts = {},
        },
      }

      rust.deliver(cfg(), APP, ROOT, resolved)

      assert.same({
        volume = 'rift-rust-src-1.98.1-48a229cea',
        host = '/cache/rust-src/1.98.1-48a229cea/rust-src/lib/rustlib/src/rust',
        dst = rust_src.MOUNT,
        readonly = true,
      }, resolved.info.extra_mounts[1])
    end)
  end)
end)
