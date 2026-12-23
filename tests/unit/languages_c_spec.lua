--- The C-family toolchain module: where the compilation database is, where
--- clangd's background index is redirected to, and the one value C++ changes.
local c = require('rift.languages.c')
local languages = require('rift.languages')
local run = require('rift.run')
local H = require('tests.helpers')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'build-1',
  image = 'sha256:' .. string.rep('a', 64),
  image_ref = 'gcc:14',
  running = true,
  user = '',
  env = { 'PATH=/usr/local/bin:/usr/bin:/bin' },
  workdir = '/src',
  mounts = {},
  platform = 'linux/amd64',
}

local cfg = H.cfg

local entrypoint = H.entrypoint

--- Answer one entrypoint; exit 127 for anything else, as docker does.
local function stub_system(results)
  local original = vim.system
  local calls = {}
  vim.system = function(argv)
    calls[#calls + 1] = argv
    for _, r in ipairs(results) do
      if r.entrypoint == entrypoint(argv) then
        return {
          wait = function()
            return { code = r.code or 0, stdout = r.stdout or '', stderr = '' }
          end,
        }
      end
    end
    return {
      wait = function()
        return { code = 127, stdout = '', stderr = 'not found' }
      end,
    }
  end
  return calls, function()
    vim.system = original
  end
end

describe('rift.languages.c', function()
  local cache, project, original_cache_dir, restore, _, warnings, original_warn

  before_each(function()
    languages.forget()
    cache = vim.fn.tempname()
    project = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    vim.fn.mkdir(project, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
    warnings = {}
    original_warn = require('rift.log').warn
    require('rift.log').warn = function(msg)
      warnings[#warnings + 1] = msg
    end
  end)

  after_each(function()
    if restore then
      restore()
      restore = nil
    end
    require('rift.log').warn = original_warn
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
    vim.fn.delete(project, 'rf')
  end)

  ---@param rel string directory under the project, `.` for the root
  local function write_db(rel)
    local dir = rel == '.' and project or (project .. '/' .. rel)
    vim.fn.mkdir(dir, 'p')
    vim.fn.writefile({ '[]' }, dir .. '/compile_commands.json')
    return dir
  end

  describe('the compilation database', function()
    it('finds one at the project root', function()
      local dir = write_db('.')
      _, restore = stub_system({ { entrypoint = 'cc', stdout = 'cc (GCC) 14.2.0\n' } })

      local resolved = languages.resolve(cfg(), APP, project, 'c')

      assert.equals(dir, resolved.info.compile_commands)
      assert.same({}, warnings)
    end)

    it('finds one in a conventional build directory', function()
      local dir = write_db('build')
      _, restore = stub_system({ { entrypoint = 'cc', stdout = 'cc\n' } })

      assert.equals(dir, languages.resolve(cfg(), APP, project, 'c').info.compile_commands)
    end)

    it('takes an explicit build_dir and looks nowhere else', function()
      write_db('build')
      local chosen = write_db('out/release')
      _, restore = stub_system({ { entrypoint = 'cc', stdout = 'cc\n' } })

      local conf = cfg({ languages = { c = { build_dir = 'out/release' } } })
      assert.equals(chosen, languages.resolve(conf, APP, project, 'c').info.compile_commands)
    end)

    it('warns, naming the fix, when there is none', function()
      _, restore = stub_system({ { entrypoint = 'cc', stdout = 'cc\n' } })

      local resolved = languages.resolve(cfg(), APP, project, 'c')

      -- Not an error: clangd runs without one, it just guesses flags.
      assert.is_nil(resolved.info.compile_commands)
      assert.equals(1, #warnings)
      assert.is_truthy(warnings[1]:match('CMAKE_EXPORT_COMPILE_COMMANDS'), warnings[1])
      assert.is_truthy(warnings[1]:match('build_dir'), warnings[1])
    end)
  end)

  describe('the build_dir key for C++', function()
    it('honours languages.cpp.build_dir for cpp', function()
      write_db('build')
      local chosen = write_db('out/cpp')
      _, restore = stub_system({ { entrypoint = 'c++', stdout = 'c++\n' } })

      local conf = cfg({ languages = { cpp = { build_dir = 'out/cpp' } } })
      assert.equals(chosen, languages.resolve(conf, APP, project, 'cpp').info.compile_commands)
    end)

    it('falls back to languages.c.build_dir for cpp', function()
      local chosen = write_db('out/c')
      _, restore = stub_system({ { entrypoint = 'c++', stdout = 'c++\n' } })

      local conf = cfg({ languages = { c = { build_dir = 'out/c' } } })
      assert.equals(chosen, languages.resolve(conf, APP, project, 'cpp').info.compile_commands)
    end)

    it('is not read for c', function()
      local c_dir = write_db('out/c')
      write_db('out/cpp')
      _, restore = stub_system({ { entrypoint = 'cc', stdout = 'cc\n' } })

      local conf = cfg({
        languages = { c = { build_dir = 'out/c' }, cpp = { build_dir = 'out/cpp' } },
      })
      assert.equals(c_dir, languages.resolve(conf, APP, project, 'c').info.compile_commands)
    end)

    it('names the key for the language being resolved when there is no database', function()
      _, restore = stub_system({ { entrypoint = 'c++', stdout = 'c++\n' } })

      languages.resolve(cfg(), APP, project, 'cpp')

      assert.equals(1, #warnings)
      assert.is_truthy(warnings[1]:find('languages.cpp.build_dir', 1, true), warnings[1])
    end)

    it('names languages.c.build_dir for c', function()
      _, restore = stub_system({ { entrypoint = 'cc', stdout = 'cc\n' } })

      languages.resolve(cfg(), APP, project, 'c')

      assert.is_truthy(warnings[1]:find('languages.c.build_dir', 1, true), warnings[1])
    end)
  end)

  describe('the background index', function()
    it('redirects it out of the project and into the cache', function()
      _, restore = stub_system({ { entrypoint = 'cc', stdout = 'cc\n' } })

      local resolved = languages.resolve(cfg(), APP, project, 'c')
      local mount = resolved.info.extra_mounts[1]

      -- clangd has no flag to move its index, so rift mounts over the path
      -- it insists on using: the root's, with no database to sit beside.
      assert.equals(project .. '/.cache/clangd', mount.dst)
      assert.is_truthy(mount.source:match('^' .. vim.pesc(cache) .. '/index/'))
      assert.is_nil(mount.source:match('^' .. vim.pesc(project)))
      assert.equals(1, vim.fn.isdirectory(mount.source))
    end)

    it('follows the compilation database into the build directory', function()
      -- clangd keeps its index beside the database it reads. With the
      -- database in `build/` (every CMake project) a mount at the root stayed
      -- empty and the index went into the developer's build directory.
      local dir = write_db('build')
      _, restore = stub_system({ { entrypoint = 'cc', stdout = 'cc\n' } })

      local mount = languages.resolve(cfg(), APP, project, 'c').info.extra_mounts[1]

      assert.equals(dir .. '/.cache/clangd', mount.dst)
      assert.equals(c.index_dir(project), mount.source)
    end)

    it('follows a configured build_dir', function()
      local dir = write_db('out/debug')
      _, restore = stub_system({ { entrypoint = 'c++', stdout = 'c++\n' } })

      local conf = cfg({ languages = { cpp = { build_dir = 'out/debug' } } })
      local mount = languages.resolve(conf, APP, project, 'cpp').info.extra_mounts[1]

      assert.equals(dir .. '/.cache/clangd', mount.dst)
    end)

    it('creates the mountpoint itself, before Docker can', function()
      -- A native Linux daemon creates a missing mountpoint as root, and the
      -- developer's `rm -rf build` then fails on it.
      local dir = write_db('build')
      _, restore = stub_system({ { entrypoint = 'cc', stdout = 'cc\n' } })
      assert.equals(0, vim.fn.isdirectory(dir .. '/.cache/clangd'))

      local mount = languages.resolve(cfg(), APP, project, 'c').info.extra_mounts[1]

      assert.equals(1, vim.fn.isdirectory(mount.dst))
      assert.same({}, vim.fn.glob(mount.dst .. '/*', false, true))
      assert.equals(vim.uv.getuid(), assert(vim.uv.fs_stat(mount.dst)).uid)
    end)

    it("creates clangd's storage directory as the developer, before clangd can", function()
      -- clangd makes it 0750 as the container's user (root) otherwise, and on
      -- a native Linux engine the developer can then neither read nor delete
      -- the shards (RIFT-3).
      write_db('build')
      _, restore = stub_system({ { entrypoint = 'cc', stdout = 'cc\n' } })

      languages.resolve(cfg(), APP, project, 'c')

      local dir = c.index_dir(project) .. '/index'
      local stat = assert(vim.uv.fs_stat(dir))
      assert.equals('directory', stat.type)
      assert.equals(vim.uv.getuid(), stat.uid)
      assert.equals(511, bit.band(stat.mode, 511))
      assert.equals(dir, c.storage_dir(project))
    end)

    it('leaves an existing storage directory as it is', function()
      local dir = c.index_dir(project) .. '/index'
      vim.fn.mkdir(dir, 'p')
      vim.uv.fs_chmod(dir, 448) -- 0700
      vim.fn.writefile({}, dir .. '/shard.idx')

      assert.equals(dir, c.storage_dir(project))
      assert.equals(448, bit.band(assert(vim.uv.fs_stat(dir)).mode, 511))
      assert.equals(1, vim.fn.filereadable(dir .. '/shard.idx'))
    end)

    it('is writable by a container running as another uid', function()
      local mode = assert(vim.uv.fs_stat(c.index_dir(project))).mode
      assert.equals(7, bit.band(bit.rshift(mode, 3), 7))
      assert.equals(7, bit.band(mode, 7))
    end)

    it('is per project, and shared across architectures', function()
      local other = vim.fn.tempname()
      vim.fn.mkdir(other, 'p')
      assert.are_not.equals(c.index_dir(project), c.index_dir(other))
      -- An index is derived from the source, not the target triple.
      assert.equals(c.index_dir(project), c.index_dir(project))
      vim.fn.delete(other, 'rf')
    end)
  end)

  it('asks the image nothing, for C or C++', function()
    -- clangd takes its flags from the compilation database and its builtin
    -- headers from rift's mount. Nothing read a `cc --version` probe, and it
    -- cost a container on every start (~150 ms measured).
    for _, lang in ipairs({ 'c', 'cpp' }) do
      languages.forget()
      local calls
      calls, restore = stub_system({})
      languages.resolve(cfg(), APP, project, lang)
      restore()
      restore = nil
      assert.same({}, calls, lang)
    end
  end)
end)
