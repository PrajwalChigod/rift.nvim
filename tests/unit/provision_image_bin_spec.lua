--- The image's own clangd (RIFT-11 P5, option B): opt-in through
--- `overrides.clangd.source = "image"`, probed once per image, nothing
--- downloaded.
local adapters = require('rift.adapters.lsp')
local provision = require('rift.provision')
local run = require('rift.run')
local H = require('tests.helpers')

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'build-1',
  image = 'sha256:' .. string.rep('a', 64),
  image_ref = 'gcc:14',
  running = true,
  user = '',
  env = { 'PATH=/usr/bin:/bin' },
  workdir = '/src',
  mounts = {},
  platform = 'linux/amd64',
}

local function image_cfg()
  return H.cfg({ adapters = { lsp = { overrides = { clangd = { source = 'image' } } } } })
end

describe('rift.provision.image_bin', function()
  local cache, root, original_cache_dir, original_probe, probes

  before_each(function()
    cache = vim.fn.tempname()
    root = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    vim.fn.mkdir(root, 'p')
    original_cache_dir, original_probe = run.cache_dir, run.probe
    run.cache_dir = function()
      return cache
    end
    probes = {}
  end)

  after_each(function()
    run.cache_dir, run.probe = original_cache_dir, original_probe
    vim.fn.delete(cache, 'rf')
    vim.fn.delete(root, 'rf')
  end)

  ---@param answer { stdout: string?, err: string?, code: integer }
  local function stub_probe(answer)
    run.probe = function(_, _, _, entrypoint, args)
      probes[#probes + 1] = { entrypoint = entrypoint, args = args }
      return answer.stdout, answer.err, answer.code
    end
  end

  it('runs the path the image answers, downloading nothing', function()
    stub_probe({ stdout = '/usr/bin/clangd-18\n', code = 0 })
    local clangd = assert(adapters.get('clangd'))

    local bin, err, extra = provision.ensure(image_cfg(), APP, clangd, { root = root })

    assert.is_nil(err)
    assert.equals('/usr/bin/clangd-18', bin)
    assert.is_true(extra.from_image)
    assert.equals(1, #probes)
    assert.equals('sh', probes[1].entrypoint)
    assert.equals('clangd', probes[1].args[#probes[1].args])
    -- Nothing in rift's binary cache: no download happened.
    assert.same({}, vim.fn.glob(cache .. '/bin/*/clangd*', false, true))
  end)

  it('asks the image once, then remembers the answer for that image', function()
    stub_probe({ stdout = '/usr/bin/clangd\n', code = 0 })
    local clangd = assert(adapters.get('clangd'))

    provision.ensure(image_cfg(), APP, clangd, { root = root })
    local bin = provision.ensure(image_cfg(), APP, clangd, { root = root })

    assert.equals('/usr/bin/clangd', bin)
    assert.equals(1, #probes)
  end)

  it('refuses with a sentence when the image has none', function()
    stub_probe({ err = 'probe exited 3', code = 3 })
    local clangd = assert(adapters.get('clangd'))

    local bin, err = provision.ensure(image_cfg(), APP, clangd, { root = root })

    assert.is_nil(bin)
    assert.is_truthy(err:find('no `clangd` or `clangd-<n>`', 1, true), err)
    assert.is_truthy(err:find('remove `source`', 1, true), err)
  end)

  it('starts nothing on a dry run', function()
    stub_probe({ stdout = '/usr/bin/clangd\n', code = 0 })
    local clangd = assert(adapters.get('clangd'))

    local bin, err = provision.ensure(image_cfg(), APP, clangd, { root = root, dry_run = true })

    assert.is_nil(bin)
    assert.is_truthy(err:match('looked for'), err)
    assert.equals(0, #probes)
  end)

  it('has nothing to update', function()
    local clangd = assert(adapters.get('clangd'))
    local result = provision.update(image_cfg(), APP, clangd, { root = root })
    assert.is_true(result.from_image)
    assert.is_false(result.changed)
  end)

  describe('the probe script', function()
    -- Run for real in a shell against a fake PATH: `clangd` wins, then the
    -- highest `clangd-<n>`, numerically (18 over 9).
    local function probe_in(files)
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      for _, f in ipairs(files) do
        vim.fn.writefile({ '#!/bin/sh' }, dir .. '/' .. f)
        vim.uv.fs_chmod(dir .. '/' .. f, 493)
      end
      local script
      run.probe = function(_, _, _, _, args)
        script = args[2]
        return '/x', nil, 0
      end
      provision.ensure(image_cfg(), APP, assert(adapters.get('clangd')), { root = root })
      local out = vim
        .system({ '/bin/sh', '-c', script, 'rift', 'clangd' }, {
          env = { PATH = dir },
          clear_env = true,
        })
        :wait()
      vim.fn.delete(dir, 'rf')
      run.cache_dir = function()
        return vim.fn.tempname()
      end
      return out.code, vim.trim(out.stdout or ''), dir
    end

    it('prefers an unversioned clangd', function()
      local code, out, dir = probe_in({ 'clangd', 'clangd-18' })
      assert.equals(0, code)
      assert.equals(dir .. '/clangd', out)
    end)

    it('otherwise takes the highest version, numerically', function()
      local code, out, dir = probe_in({ 'clangd-9', 'clangd-18', 'clangd-14', 'clangd-tidy' })
      assert.equals(0, code)
      assert.equals(dir .. '/clangd-18', out)
    end)

    it('exits 3 when there is none', function()
      local code = probe_in({ 'clang-format' })
      assert.equals(3, code)
    end)
  end)
end)
