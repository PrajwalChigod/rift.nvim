--- Rust toolchain introspection, and the build directory that keeps
--- rust-analyzer's `cargo check` out of the developer's own `target/`.
local languages = require('rift.languages')
local rust = require('rift.languages.rust')
local run = require('rift.run')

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
local SYSROOT = '/usr/local/rustup/toolchains/1.83.0-aarch64-unknown-linux-gnu'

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
  return argv[index_of(argv, '--entrypoint') + 1]
end

--- Fake `vim.system`, answering one entrypoint and exiting 127 for anything
--- else, as docker does when the entrypoint is not in the image.
---@param results table[] `{ entrypoint, code?, stdout?, stderr? }`
local function stub_system(results)
  local original = vim.system
  local calls = {}

  vim.system = function(argv, opts)
    calls[#calls + 1] = { argv = argv, opts = opts }
    for _, r in ipairs(results) do
      if r.entrypoint == entrypoint(argv) then
        return {
          wait = function()
            return { code = r.code or 0, stdout = r.stdout or '', stderr = r.stderr or '' }
          end,
        }
      end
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

---@param env string[] `KEY=value` lines, as `.Config.Env` has them
---@return table app
local function with_env(env)
  return vim.tbl_extend('force', APP, { env = env })
end

describe('rift.languages.rust', function()
  local cache, original_cache_dir, restore, _

  before_each(function()
    -- `resolve` memoises per image for the session; without this each test
    -- after the first would read the previous test's answer.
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
  end)

  it('asks the image toolchain for its sysroot', function()
    local calls
    calls, restore = stub_system({ { entrypoint = 'rustc', stdout = SYSROOT .. '\n' } })

    local resolved = languages.resolve(cfg(), APP, ROOT, 'rust')

    assert.equals('rustc', resolved.info.rustc)
    assert.equals(SYSROOT, resolved.info.sysroot)
    assert.equals('/usr/local/cargo', resolved.info.cargo_home)
    assert.equals(ROOT, resolved.workdir)

    local argv = calls[1].argv
    assert.equals('rustc', entrypoint(argv))
    assert.is_truthy(index_of(argv, '--print'))
    assert.equals('sysroot', argv[index_of(argv, '--print') + 1])
  end)

  it('reports no toolchain without failing when `rustc` is missing', function()
    _, restore = stub_system({})

    local resolved = languages.resolve(cfg(), APP, ROOT, 'rust')

    -- Not an error: the adapter's `requires` preflight is what refuses, and
    -- it can say which server wanted `cargo` and why.
    assert.is_truthy(resolved)
    assert.is_nil(resolved.info.rustc)
    assert.is_nil(resolved.info.sysroot)
  end)

  it('treats an empty sysroot as no toolchain', function()
    _, restore = stub_system({ { entrypoint = 'rustc', stdout = '\n' } })

    local resolved = languages.resolve(cfg(), APP, ROOT, 'rust')

    assert.is_nil(resolved.info.rustc)
  end)

  describe('the build directory', function()
    it("points cargo at a directory in rift's host cache", function()
      _, restore = stub_system({ { entrypoint = 'rustc', stdout = SYSROOT } })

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
      _, restore = stub_system({ { entrypoint = 'rustc', stdout = SYSROOT } })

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
      _, restore = stub_system({ { entrypoint = 'rustc', stdout = SYSROOT } })

      local app = with_env({ 'PATH=/usr/bin', 'CARGO_TARGET_DIR=/build/target' })
      local resolved = languages.resolve(cfg(), app, ROOT, 'rust')

      -- The developer decided where their builds go; rift clones their
      -- runtime rather than arguing with it.
      assert.is_nil(resolved.env.CARGO_TARGET_DIR)
      assert.same({}, resolved.info.extra_mounts)
      assert.equals('/build/target', resolved.info.target_dir)
    end)

    it('is writable by a container running as another uid', function()
      _, restore = stub_system({ { entrypoint = 'rustc', stdout = SYSROOT } })

      local source = languages.resolve(cfg(), APP, ROOT, 'rust').info.extra_mounts[1].source
      local mode = assert(vim.uv.fs_stat(source)).mode

      -- `cargo check` fails outright if it cannot write here, and the app's
      -- user need not be the host's.
      assert.equals(7, bit.band(bit.rshift(mode, 3), 7))
      assert.equals(7, bit.band(mode, 7))
    end)
  end)
end)
