--- Docker volumes for std's source and cargo's build folder (RIFT-15,
--- RIFT-63): names, records, the uid-owned folder, and preparing one in the
--- background without the server waiting.
local docker = require('rift.docker')
local log = require('rift.log')
local rift = require('rift')
local run = require('rift.run')
local volume = require('rift.volume')
local H = require('tests.helpers')

describe('rift.volume', function()
  local cache, original_cache_dir, original_run, original_exec, calls, answers, said
  local original_info, original_warn

  before_each(function()
    volume.forget()
    cache = vim.fn.tempname()
    vim.fn.mkdir(cache, 'p')
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
    calls, answers, said = {}, {}, {}
    -- A small daemon: volumes come and go with create and rm, unless a test
    -- sets an answer of its own.
    local volumes, made = {}, 0
    local function answer(args)
      calls[#calls + 1] = args
      for key, a in pairs(answers) do
        if table.concat(args, ' '):find(key, 1, true) then
          return a[1] or '', a[2] or 0, a[3] or ''
        end
      end
      if args[1] == 'volume' and args[2] == 'create' then
        made = made + 1
        volumes[args[#args]] = 'T' .. made
      elseif args[1] == 'volume' and args[2] == 'rm' then
        volumes[args[3]] = nil
      elseif args[1] == 'volume' and args[2] == 'inspect' then
        local out, missing = {}, false
        for i = 5, #args do
          if volumes[args[i]] then
            out[#out + 1] = args[i] .. '\t' .. volumes[args[i]]
          else
            missing = true
          end
        end
        return table.concat(out, '\n'), missing and 1 or 0, missing and 'No such volume' or ''
      end
      return '', 0, ''
    end
    original_run, original_exec = docker.run, docker.exec
    docker.run = function(_, args)
      return answer(args)
    end
    docker.exec = function(argv)
      return answer(vim.list_slice(argv, 2))
    end
    original_info, original_warn = log.info, log.warn
    log.info = function(m)
      said[#said + 1] = m
    end
    log.warn = function(m)
      said[#said + 1] = m
    end
  end)

  after_each(function()
    run.cache_dir = original_cache_dir
    docker.run, docker.exec = original_run, original_exec
    log.info, log.warn = original_info, original_warn
    rift.options.volumes = true
    vim.fn.delete(cache, 'rf')
  end)

  local function said_like(text)
    return vim.tbl_filter(function(m)
      return m:find(text, 1, true) ~= nil
    end, said)
  end

  it('names a toolchain volume and a project volume per platform', function()
    assert.equals(
      'rift-rust-src-1.98.1-48a229cea',
      volume.rust_src_name('/c/rust-src/1.98.1-48a229cea')
    )
    assert.equals(
      'rift-target-linux-arm64-' .. run.project_key('/p'),
      volume.target_name('/p', 'linux/arm64')
    )
  end)

  it('says when .rift.json and setup() disagree, and not otherwise', function()
    assert.is_nil(volume.drift({}))
    assert.is_nil(volume.drift({ volumes = true }))
    rift.options.volumes = false
    assert.is_truthy(volume.drift({ volumes = true }):find('setup()', 1, true))
    assert.is_nil(volume.drift({ volumes = false }))
  end)

  it('reads creation times, and a missing volume is no error', function()
    answers['volume inspect'] = { 'a\t2026-12-22T10:00:00Z\n', 1, 'Error: No such volume: b\n' }
    assert.same({ a = '2026-12-22T10:00:00Z' }, volume.inspect(H.cfg(), { 'a', 'b' }))
    answers['volume inspect'] = { '', 1, 'Cannot connect to the Docker daemon\n' }
    local got, err = volume.inspect(H.cfg(), { 'a' })
    assert.is_nil(got)
    assert.is_truthy(err:find('daemon', 1, true))
  end)

  it('makes a tar of one folder owned by the given uid and gid', function()
    local file = vim.fn.tempname() .. '.tar'
    local f = assert(io.open(file, 'wb'))
    f:write(volume.dir_tar('target', 65532, 65533))
    f:close()
    local out = vim.system({ 'tar', '-tvf', file, '--numeric-owner' }, { text = true }):wait()
    os.remove(file)
    assert.equals(0, out.code, out.stderr)
    assert.is_truthy(out.stdout:find('65532/65533', 1, true), out.stdout)
    assert.is_truthy(out.stdout:find('target/', 1, true), out.stdout)
    assert.equals('d', out.stdout:sub(1, 1))
  end)

  it("finds the app user's ids: numeric, by name from the image, or root", function()
    assert.same({ 0, 0 }, { volume.owner(H.cfg(), '', 'c') })
    assert.same({ 1000, 0 }, { volume.owner(H.cfg(), '1000', 'c') })
    assert.same({ 1000, 50 }, { volume.owner(H.cfg(), '1000:50', 'c') })
    local passwd = 'root:x:0:0::/root:/bin/sh\nnonroot:x:65532:65532::/home:/sbin/nologin\n'
    local header = string.rep('\0', 124)
      .. string.format('%011o', #passwd)
      .. '\0'
      .. string.rep('\0', 512 - 136)
    answers['cp c:/etc/passwd'] = { header .. passwd .. string.rep('\0', 512) }
    assert.same({ 65532, 65532 }, { volume.owner(H.cfg(), 'nonroot', 'c') })
    local uid, _, err = volume.owner(H.cfg(), 'nobody-here', 'c')
    assert.is_nil(uid)
    assert.is_truthy(err:find('nobody-here', 1, true))
  end)

  describe('use()', function()
    local APP = { image = 'sha256:abc', user = '', platform = 'linux/arm64' }
    local function spec(over)
      return vim.tbl_extend('force', {
        name = 'rift-rust-src-1',
        kind = volume.RUST_SRC,
        what = "std's source",
        fill = function()
          return {}
        end,
      }, over or {})
    end

    it('prepares a missing volume, then answers ready from its record', function()
      assert.is_false(volume.use(H.cfg(), APP, '/p', spec()))
      assert.equals(1, #said_like('preparing'))
      local create = vim.tbl_filter(function(a)
        return a[1] == 'volume' and a[2] == 'create'
      end, calls)[1]
      assert.is_truthy(vim.tbl_contains(create, 'rift.kind=rust-src'))
      local made = vim.tbl_filter(function(a)
        return a[1] == 'create'
      end, calls)[1]
      assert.is_truthy(vim.tbl_contains(made, '/rift-never-runs'))
      assert.is_truthy(vim.tbl_contains(made, 'rift-rust-src-1:/opt/rift-fill'))

      -- The background fill wrote its record; the next connect mounts it.
      volume.forget()
      calls = {}
      assert.is_true(volume.use(H.cfg(), APP, '/p', spec()))
      assert.equals(1, #calls)
    end)

    it('replaces a volume it has no record for, as one half filled', function()
      docker.run(H.cfg(), { 'volume', 'create', 'rift-rust-src-1' })
      calls = {}
      assert.is_false(volume.use(H.cfg(), APP, '/p', spec()))
      local rm = vim.tbl_filter(function(a)
        return a[1] == 'volume' and a[2] == 'rm'
      end, calls)
      assert.equals(1, #rm)
    end)

    it('prepares again when the app now runs as another user', function()
      local s = spec({
        want = { user = '' },
        fill = function()
          return { user = '' }
        end,
      })
      volume.use(H.cfg(), APP, '/p', s)
      volume.forget()
      assert.is_true(volume.use(H.cfg(), APP, '/p', s))
      volume.forget()
      assert.is_false(
        volume.use(H.cfg(), APP, '/p', vim.tbl_extend('force', s, { want = { user = '1000' } }))
      )
    end)

    it('falls back with one warning when filling fails, and does not try again', function()
      local s = spec({
        fill = function()
          return nil, 'cp refused'
        end,
      })
      assert.is_false(volume.use(H.cfg(), APP, '/p', s))
      assert.equals(1, #said_like('cp refused'))
      calls = {}
      assert.is_false(volume.use(H.cfg(), APP, '/p', s))
      assert.equals(0, #calls)
    end)

    it('does nothing when setup() turns volumes off', function()
      rift.options.volumes = false
      assert.is_false(volume.use(H.cfg(), APP, '/p', spec()))
      assert.equals(0, #calls)
    end)
  end)

  it("removes a host folder it cannot delete itself through the app's image, as root", function()
    local dir = cache .. '/target/linux-amd64/k'
    vim.fn.mkdir(dir .. '/debug', 'p')
    vim.fn.writefile({ 'x' }, dir .. '/.rustc_info.json')
    local real = vim.fn.delete
    local first = true
    -- What a runner's user meets on root's files: the first delete fails.
    vim.fn.delete = function(path, flags)
      if first and path == dir then
        first = false
        return -1
      end
      return real(path, flags)
    end
    local ok = volume.remove_host_dir(H.cfg(), { image = 'img' }, dir)
    vim.fn.delete = real

    assert.is_true(ok)
    assert.equals(0, vim.fn.isdirectory(dir))
    local rm = calls[#calls]
    assert.same(
      { 'run', '--rm', '--user', '0:0', '-v', dir .. ':/rift-old' },
      vim.list_slice(rm, 1, 6)
    )
    assert.same({ '--entrypoint', 'rm', 'img', '-rf' }, vim.list_slice(rm, 7, 10))
    local targets = vim.list_slice(rm, 11)
    table.sort(targets)
    assert.same({ '/rift-old/.rustc_info.json', '/rift-old/debug' }, targets)
    assert.same({}, said)
  end)

  it('says where the old copy is when even that cannot remove it', function()
    local dir = cache .. '/target/linux-amd64/k'
    vim.fn.mkdir(dir .. '/debug', 'p')
    local real = vim.fn.delete
    vim.fn.delete = function(path, flags)
      if path == dir then
        return -1
      end
      return real(path, flags)
    end
    local ok = volume.remove_host_dir(H.cfg(), { image = 'img' }, dir)
    vim.fn.delete = real

    assert.is_false(ok)
    assert.equals(1, #said_like(dir))
  end)

  it("lists a project's build volumes from its records", function()
    local app = { image = 'i', user = '', platform = 'linux/arm64' }
    volume.rust_target(H.cfg(), app, '/p')
    assert.same({ volume.target_name('/p', 'linux/arm64') }, volume.targets_of('/p'))
    assert.same({}, volume.targets_of('/other'))
    assert.is_true(volume.remove(H.cfg(), volume.target_name('/p', 'linux/arm64')))
    assert.same({}, volume.targets_of('/p'))
  end)
end)
