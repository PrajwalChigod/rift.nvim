--- The `python_package` delivery kind. Only `curl` is stubbed: the wheel is
--- a real zip, so the layout asserted is the one a container would see.
local provision = require('rift.provision')
local python_package = require('rift.provision.python_package')
local run = require('rift.run')
local H = require('tests.helpers')

local APP = { id = '3f2a9c1b7e44', image = 'sha256:aa', platform = 'linux/arm64' }
local ADAPTER = {
  name = 'debugpy',
  provision = { kind = 'python_package', package = 'debugpy', bin = 'debugpy' },
}

describe('rift.provision python_package', function()
  local cache, cache_dir, system, curls, release, wheel

  local function ensure(opts)
    return provision.ensure(H.cfg(), APP, ADAPTER, opts)
  end

  before_each(function()
    cache, curls = H.scratch(), {}
    cache_dir, system = run.cache_dir, vim.system
    run.cache_dir = function()
      return cache
    end

    -- A wheel is a zip; Python is the one tool every CI runner makes one with.
    local src = H.scratch()
    vim.fn.mkdir(src .. '/debugpy')
    vim.fn.writefile({ '' }, src .. '/debugpy/__init__.py')
    wheel = src .. '/w.whl'
    local made = system({ 'python3', '-m', 'zipfile', '-c', wheel, 'debugpy/' }, { cwd = src })
    assert.equals(0, made:wait().code)

    release = {
      info = { version = '1.8.23', requires_python = '>=3.8' },
      urls = {
        {
          packagetype = 'bdist_wheel',
          filename = 'debugpy-1.8.23-cp314-cp314-manylinux_2_34_x86_64.whl',
          url = 'https://files/platform.whl',
          digests = { sha256 = 'no' },
        },
        {
          packagetype = 'bdist_wheel',
          filename = 'debugpy-1.8.23-py2.py3-none-any.whl',
          url = 'https://files/pure.whl',
          digests = { sha256 = vim.fn.sha256(vim.fn.readblob(wheel)) },
        },
      },
    }

    vim.system = function(argv, opts, on_exit)
      if argv[1] ~= 'curl' then
        return system(argv, opts, on_exit)
      end
      local url = argv[#argv]
      for _, arg in ipairs(argv) do
        url = arg:match('^https://.*') or url
      end
      curls[#curls + 1] = url
      local out = H.index_of(argv, '-o')
      if url:find('pypi.org', 1, true) then
        local body = cache .. '/body.json'
        vim.fn.writefile({ vim.json.encode(release) }, body)
        return system(out and { 'cp', body, argv[out + 1] } or { 'cat', body }, opts, on_exit)
      end
      return system({ 'cp', wheel, argv[out + 1] }, opts, on_exit)
    end
  end)

  after_each(function()
    run.cache_dir, vim.system = cache_dir, system
    vim.fn.delete(cache, 'rf')
  end)

  it('installs the pure wheel once and links it for every project', function()
    local bin, err = ensure()
    assert.is_nil(err)
    assert.is_truthy(vim.endswith(bin, '/debugpy'))
    assert.is_truthy(vim.startswith(bin, '/opt/rift/'))
    assert.same({ 'https://pypi.org/pypi/debugpy/json', 'https://files/pure.whl' }, curls)

    local dir = cache .. '/bin/linux-arm64'
    assert.equals('../../versions/debugpy/1.8.23', vim.uv.fs_readlink(dir .. '/lib/python/debugpy'))
    assert.equals(1, vim.fn.filereadable(dir .. '/lib/python/debugpy/debugpy/__init__.py'))

    assert.equals(bin, (ensure()))
    assert.equals(2, #curls)
  end)

  it('runs a pinned version from its own directory', function()
    local bin = ensure({ version = '1.8.23' })
    assert.equals('/opt/rift/versions/debugpy/1.8.23/debugpy', bin)
    assert.equals('https://pypi.org/pypi/debugpy/1.8.23/json', curls[1])
    assert.is_nil(vim.uv.fs_lstat(cache .. '/bin/linux-arm64/lib/python/debugpy'))
  end)

  it('refuses a download that does not match, and keeps nothing', function()
    release.urls[2].digests.sha256 = string.rep('0', 64)
    local bin, err = ensure()
    assert.is_nil(bin)
    assert.is_truthy(err:find('sha256', 1, true))
    assert.equals(0, vim.fn.isdirectory(cache .. '/bin/linux-arm64/versions/debugpy/1.8.23'))
  end)

  it('refuses an image whose Python is too old, before downloading', function()
    local bin, err = ensure({ language_version = '3.7.17' })
    assert.is_nil(bin)
    assert.is_truthy(err:find('>=3.8', 1, true) and err:find('3.7.17', 1, true))
    assert.equals(1, #curls)
  end)

  it('refuses a package without a pure wheel', function()
    table.remove(release.urls, 2)
    local _, err = ensure()
    assert.is_truthy(err:find('no pure-Python wheel', 1, true))
  end)

  it('compares versions by number, not by text', function()
    assert.is_true(python_package.runs_on('>=3.8', '3.14.0'))
    assert.is_true(python_package.runs_on('>=3.8,<4', '3.8.1'))
    assert.is_false(python_package.runs_on('>=3.10', '3.9.2'))
    assert.is_true(python_package.runs_on(nil, '3.9'))
    assert.is_true(python_package.runs_on('>=3.8', nil))
  end)
end)
