--- std's source for rust-analyzer: which tarball holds a toolchain's
--- `rust-src`, and installing it only when it is that toolchain's.
local provision = require('rift.provision')
local run = require('rift.run')
local rust_src = require('rift.provision.rust_src')
local H = require('tests.helpers')

local COMMIT = '48a229ceaefd4985c50990b14116b6d856af0985'
local TOOLCHAIN = { release = '1.98.1', commit = COMMIT, date = '2026-09-01' }

--- A `rust-src` tarball laid out as static.rust-lang.org publishes it,
--- built from `commit`. Returns its path and sha256.
---@param dir string
---@param commit string
---@return string path
---@return string sha256
local function tarball(dir, commit)
  local top = dir .. '/rust-src-1.98.1'
  local core = top .. '/rust-src/lib/rustlib/src/rust/library/core'
  vim.fn.mkdir(core .. '/src', 'p')
  vim.fn.writefile({ '[package]', 'name = "core"' }, core .. '/Cargo.toml')
  vim.fn.writefile({ 'pub mod net;' }, core .. '/src/lib.rs')
  vim.fn.writefile({ commit }, top .. '/git-commit-hash')
  local path = dir .. '/rust-src-1.98.1.tar.gz'
  local r = vim.system({ 'tar', '-czf', path, '-C', dir, 'rust-src-1.98.1' }):wait()
  assert(r.code == 0, r.stderr)
  local fd = assert(io.open(path, 'rb'))
  local body = fd:read('*a')
  fd:close()
  return path, vim.fn.sha256(body)
end

describe('rift.provision.rust_src', function()
  local cache, work, originals

  before_each(function()
    cache, work = H.scratch(), H.scratch()
    originals = {
      cache_dir = run.cache_dir,
      fetch = provision.fetch,
      download = provision.download,
    }
    run.cache_dir = function()
      return cache
    end
  end)

  after_each(function()
    run.cache_dir = originals.cache_dir
    provision.fetch = originals.fetch
    provision.download = originals.download
    vim.fn.delete(cache, 'rf')
    vim.fn.delete(work, 'rf')
  end)

  --- Serve `path` for every download, checked against the published `sum`
  --- the way the real `download` checks it.
  ---@param path string
  ---@param sum string
  ---@return table fetched URLs asked for, in order
  local function serve(path, sum)
    local fetched = {}
    provision.fetch = function(url)
      fetched[#fetched + 1] = url
      return sum .. '  rust-src-1.98.1.tar.gz\n'
    end
    provision.download = function(url, dest, opts)
      fetched[#fetched + 1] = url
      vim.fn.mkdir(vim.fs.dirname(dest), 'p')
      assert(vim.uv.fs_copyfile(path, dest))
      return provision.verify(dest, opts.checksum)
    end
    return fetched
  end

  describe('candidates()', function()
    it('names a stable release by its version', function()
      assert.same(
        { 'https://static.rust-lang.org/dist/rust-src-1.98.1.tar.gz' },
        rust_src.candidates(TOOLCHAIN)
      )
    end)

    it('names a nightly by the day after its commit, then the day itself', function()
      local urls =
        rust_src.candidates({ release = '1.100.0-nightly', commit = COMMIT, date = '2026-08-31' })
      assert.same({
        'https://static.rust-lang.org/dist/2026-09-01/rust-src-nightly.tar.gz',
        'https://static.rust-lang.org/dist/2026-08-31/rust-src-nightly.tar.gz',
      }, urls)
    end)

    it('names a beta by its channel', function()
      local urls =
        rust_src.candidates({ release = '1.99.0-beta.3', commit = COMMIT, date = '2026-09-10' })
      assert.equals('https://static.rust-lang.org/dist/2026-09-11/rust-src-beta.tar.gz', urls[1])
    end)

    it('has nothing for a toolchain it cannot place', function()
      assert.same({}, rust_src.candidates({ release = '1.98.1-dev', commit = COMMIT }))
      assert.same({}, rust_src.candidates({ release = '1.100.0-nightly', commit = COMMIT }))
    end)
  end)

  describe('ensure()', function()
    it('downloads, checks and unpacks the source, once', function()
      local path, sum = tarball(work, COMMIT)
      local fetched = serve(path, sum)

      local dir, err = rust_src.ensure(TOOLCHAIN)

      assert.is_nil(err)
      assert.equals(rust_src.dir(TOOLCHAIN) .. '/rust-src/lib/rustlib/src/rust', dir)
      assert.equals(1, vim.fn.filereadable(dir .. '/library/core/src/lib.rs'))
      assert.equals(2, #fetched)
      -- Nothing left behind in the downloads directory.
      assert.same({}, vim.fn.glob(cache .. '/downloads/*', true, true))

      -- Every later start is a stat.
      local again = rust_src.ensure(TOOLCHAIN)
      assert.equals(dir, again)
      assert.equals(2, #fetched)
    end)

    it("refuses a tarball built from another commit than the image's rustc", function()
      local path, sum = tarball(work, string.rep('0', 40))
      serve(path, sum)

      local dir, err = rust_src.ensure(TOOLCHAIN)

      -- A source that does not match the compiler resolves std to the
      -- wrong code; better none, and rust-analyzer's own fallback.
      assert.is_nil(dir)
      assert.is_truthy(err:find('built from', 1, true))
      assert.is_nil(rust_src.installed(TOOLCHAIN))
    end)

    it('refuses a download that does not match its published checksum', function()
      local path = tarball(work, COMMIT)
      serve(path, string.rep('a', 64))

      local dir, err = rust_src.ensure(TOOLCHAIN)

      assert.is_nil(dir)
      assert.is_truthy(err:find('mismatch', 1, true))
      assert.is_nil(rust_src.installed(TOOLCHAIN))
    end)

    it('says why when no tarball is published for the toolchain', function()
      local dir, err = rust_src.ensure({ release = '1.98.1-dev', commit = COMMIT })
      assert.is_nil(dir)
      assert.is_truthy(err:find('1.98.1-dev', 1, true))
    end)
  end)
end)
