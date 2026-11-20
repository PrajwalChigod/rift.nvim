local run = require('rift.run')
local H = require('tests.helpers')

local scratch_dir = H.scratch

local function has(argv, flag)
  return vim.tbl_contains(argv, flag)
end

local index_of = H.index_of

local function read_lines(path)
  return vim.fn.readfile(path)
end

local APP = {
  id = '3f2a9c1b7e44d8b6a1e2f3a4c5d6e7f8091a2b3c4d5e6f7a8b9c0d1e2f3a4b5c',
  name = 'myapp-app-1',
  image = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  image_ref = 'myapp:latest',
  running = true,
  user = '1000:1000',
  env = {
    'PATH=/usr/local/bin:/usr/bin:/bin',
    'PYTHONUNBUFFERED=1',
    'VIRTUAL_ENV=/opt/venv',
  },
  workdir = '/app',
  mounts = {},
}

local PROJECT = '/Users/me/proj'
local BIN = '/Users/me/.cache/nvim/rift/bin/linux-arm64'

--- The env file's directory under the cache, spelled out rather than asked
--- of `run.env_dir`, so a change to the layout fails here.
local ENV_DIR = '/env/proj-' .. vim.fn.sha256(PROJECT):sub(1, 12) .. '/' .. APP.id:sub(1, 12)

local function base_cfg()
  return { docker = { bin = 'docker', args = {} }, run = { extra_args = {} } }
end

local function base_spec(overrides)
  return vim.tbl_extend('force', {
    app = APP,
    project = PROJECT,
    entrypoint = '/opt/rift/ty',
    args = { 'server' },
    name = 'rift-proj-ty-12345',
    server = 'ty',
    kind = 'lsp',
    bin_mount = BIN,
  }, overrides or {})
end

describe('rift.run', function()
  local cache, original_cache_dir

  before_each(function()
    cache = scratch_dir()
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end
  end)

  after_each(function()
    run.cache_dir = original_cache_dir
    vim.fn.delete(cache, 'rf')
  end)

  describe('mkdir()', function()
    it('succeeds when another process creates a component at the same moment', function()
      -- Vim's `mkdir(…, 'p')` checks each component, then creates it, and
      -- raises E739 when another Neovim created it in between -- what two
      -- instances on a cold cache do.
      local dir = cache .. '/bin/linux-arm64/versions/ty'
      local original = vim.fn.mkdir
      local raced = false
      vim.fn.mkdir = function(path, ...)
        if not raced then
          raced = true
          original(cache .. '/bin', 'p')
          error('Vim:E739: Cannot create directory ' .. cache .. '/bin: file already exists')
        end
        return original(path, ...)
      end

      local ok = pcall(run.mkdir, dir)
      vim.fn.mkdir = original

      assert.is_true(ok)
      assert.equals(1, vim.fn.isdirectory(dir))
    end)
  end)

  describe('argv()', function()
    it('produces the golden argv, in order', function()
      local argv = run.argv(base_cfg(), base_spec())

      assert.same({
        'docker',
        'run',
        '--rm',
        '-i',
        '--init',
        '--name',
        'rift-proj-ty-12345',
        '--label',
        'rift.project=' .. PROJECT,
        '--label',
        'rift.session=' .. run.session_label(),
        '--label',
        'rift.host=' .. vim.uv.os_gethostname(),
        '--label',
        'rift.kind=lsp',
        '--entrypoint',
        '/opt/rift/ty',
        '--volumes-from',
        APP.id,
        '--network',
        'container:' .. APP.id,
        '--env-file',
        cache .. ENV_DIR .. '/ty',
        '--user',
        '1000:1000',
        '-v',
        PROJECT .. ':' .. PROJECT,
        '-w',
        PROJECT,
        '-v',
        BIN .. ':/opt/rift:ro',
        APP.image,
        'server',
      }, argv)
    end)

    it('never passes -t, -d or -e; always passes -i and --init', function()
      local argv = run.argv(base_cfg(), base_spec({ env = { SECRET = 'hunter2' } }))

      assert.is_false(has(argv, '-t'))
      assert.is_false(has(argv, '-it'))
      assert.is_false(has(argv, '-d'))
      assert.is_false(has(argv, '-e'))
      assert.is_true(has(argv, '-i'))
      assert.is_true(has(argv, '--init'))
      assert.is_false(vim.tbl_contains(argv, function(a)
        return a:find('hunter2', 1, true) ~= nil
      end, { predicate = true }))
    end)

    it('uses the image ID, never the tag', function()
      local argv = run.argv(base_cfg(), base_spec())

      assert.is_true(has(argv, APP.image))
      assert.is_false(has(argv, APP.image_ref))
    end)

    it('drops --network container: for a stopped app, keeping --volumes-from', function()
      local app = vim.tbl_extend('force', APP, { running = false })
      local argv = run.argv(base_cfg(), base_spec({ app = app }))

      assert.is_false(has(argv, '--network'))
      assert.is_false(has(argv, 'container:' .. APP.id))
      local i = index_of(argv, '--volumes-from')
      assert.equals(APP.id, argv[i + 1])
      assert.equals('--env-file', argv[i + 2])
    end)

    it('omits --user when the app has no user', function()
      local app = vim.tbl_extend('force', APP, { user = '' })
      local argv = run.argv(base_cfg(), base_spec({ app = app }))

      assert.is_false(has(argv, '--user'))
    end)

    it('share_pid adds exactly --pid container:<id> and --cap-add SYS_PTRACE', function()
      local without = run.argv(base_cfg(), base_spec())
      local with = run.argv(base_cfg(), base_spec({ share_pid = true }))

      assert.equals(#without + 4, #with)
      local i = index_of(with, '--pid')
      assert.is_not_nil(i)
      assert.same({ '--pid', 'container:' .. APP.id, '--cap-add', 'SYS_PTRACE' }, {
        with[i],
        with[i + 1],
        with[i + 2],
        with[i + 3],
      })
      -- inserted after --user, before the project mount
      assert.is_true(index_of(with, '--user') < i)
      assert.is_true(i < index_of(with, '-v'))

      -- removing those four gives back the original
      local stripped = vim.list_slice(with, 1, i - 1)
      vim.list_extend(stripped, vim.list_slice(with, i + 4))
      assert.same(without, stripped)
    end)

    it('inserts cfg.run.extra_args verbatim just before the image', function()
      local cfg = base_cfg()
      cfg.run.extra_args = { '--gpus', 'all', '-v', '/data:/data' }
      local argv = run.argv(cfg, base_spec())

      local image_at = index_of(argv, APP.image)
      assert.same(
        { '--gpus', 'all', '-v', '/data:/data' },
        vim.list_slice(argv, image_at - 4, image_at - 1)
      )
      assert.equals('server', argv[image_at + 1])
    end)

    it('honours cfg.docker.bin and cfg.docker.args', function()
      local cfg = base_cfg()
      cfg.docker.bin = 'podman'
      cfg.docker.args = { '--remote' }
      local argv = run.argv(cfg, base_spec())

      assert.same({ 'podman', '--remote', 'run' }, vim.list_slice(argv, 1, 3))
    end)

    it('defaults args to empty', function()
      local spec = base_spec()
      spec.args = nil
      local argv = run.argv(base_cfg(), spec)
      assert.equals(APP.image, argv[#argv])
    end)

    describe('with binds moved from another checkout', function()
      local wt

      before_each(function()
        wt = scratch_dir()
      end)

      after_each(function()
        vim.fn.delete(wt, 'rf')
      end)

      local function moved_app(mounts)
        return vim.tbl_extend('force', APP, { mounts = mounts })
      end

      it('mounts each moved bind at its destination, read-only where the app has it so', function()
        local app = moved_app({
          { type = 'bind', source = wt, destination = '/src', rw = true, moved_from = '/c-main' },
          {
            type = 'bind',
            source = wt .. '/config',
            destination = '/etc/app',
            rw = false,
            moved_from = '/c-main/config',
          },
          { type = 'bind', source = '/data', destination = '/data', rw = true },
        })

        local argv = run.argv(base_cfg(), base_spec({ app = app }))

        assert.is_true(has(argv, wt .. ':/src'))
        assert.is_true(has(argv, wt .. '/config:/etc/app:ro'))
        -- Not moved: `--volumes-from` brings it as it is.
        assert.is_false(has(argv, '/data:/data'))
      end)

      it("makes the mountpoints of the app's nested volumes in the checkout first", function()
        local app = moved_app({
          { type = 'bind', source = wt, destination = '/src', rw = true, moved_from = '/c-main' },
          { type = 'volume', name = 'build', destination = '/src/build' },
          { type = 'volume', name = 'other', destination = '/srcx' },
        })

        run.argv(base_cfg(), base_spec({ app = app }))

        assert.are.equal(1, vim.fn.isdirectory(wt .. '/build'))
        assert.are.equal(0, vim.fn.isdirectory(wt .. 'x'))
      end)

      it('leaves a moved bind at the project path to the project mount', function()
        local app = moved_app({
          { type = 'bind', source = wt, destination = PROJECT, rw = true, moved_from = '/c-main' },
        })

        local argv = run.argv(base_cfg(), base_spec({ app = app }))

        assert.is_false(has(argv, wt .. ':' .. PROJECT))
      end)
    end)

    it('errors on missing required spec fields', function()
      local required = { 'app', 'project', 'entrypoint', 'name', 'bin_mount', 'server', 'kind' }
      for _, key in ipairs(required) do
        local spec = base_spec()
        spec[key] = nil
        assert.has_error(function()
          run.argv(base_cfg(), spec)
        end)
      end
    end)
  end)

  describe('kind', function()
    it('is required, and the error names the kinds there are', function()
      local ok, err = pcall(run.argv, base_cfg(), base_spec({ kind = false }))
      assert.is_false(ok)
      assert.is_truthy(tostring(err):find('lsp, dap, test, probe, build', 1, true))
    end)

    it('rejects a kind rift does not know', function()
      assert.has_error(function()
        run.argv(base_cfg(), base_spec({ kind = 'shell' }))
      end)
    end)

    it('is probe for a probe', function()
      local original = require('rift.docker').exec
      local seen
      require('rift.docker').exec = function(argv)
        seen = argv
        return '', 0, ''
      end
      local ok, err = pcall(
        run.probe,
        base_cfg(),
        APP,
        PROJECT,
        'go',
        { 'version' },
        { bin_mount = BIN }
      )
      require('rift.docker').exec = original
      assert.is_true(ok, err)
      assert.is_true(has(seen, 'rift.kind=probe'))
    end)
  end)

  describe('session_label()', function()
    it('is <pid>-<nonce>, the same for the whole Neovim', function()
      local label = run.session_label()
      assert.is_not_nil(label:match('^' .. vim.fn.getpid() .. '%-%x%x%x%x%x%x$'))
      assert.equals(label, run.session_label())
    end)
  end)

  describe('envfile()', function()
    ---@param app table
    ---@param extra table<string, string>?
    ---@return string path
    local function envfile(app, extra)
      return run.envfile(base_cfg(), app, extra, { project = PROJECT, server = 'ty' })
    end

    it('writes <cache>/env/<project key>/<container>/<server> with mode 600', function()
      local path = envfile(APP)

      assert.equals(cache .. ENV_DIR .. '/ty', path)
      local stat = vim.uv.fs_stat(path)
      assert.is_not_nil(stat)
      assert.equals(tonumber('600', 8), bit.band(stat.mode, tonumber('777', 8)))
    end)

    it('prepends /opt/rift to the app PATH', function()
      local path = envfile(APP)
      local lines = read_lines(path)

      assert.is_true(vim.tbl_contains(lines, 'PATH=/opt/rift:/usr/local/bin:/usr/bin:/bin'))
      local count = 0
      for _, l in ipairs(lines) do
        if vim.startswith(l, 'PATH=') then
          count = count + 1
        end
      end
      assert.equals(1, count)
    end)

    it('falls back to a default PATH when the app has none', function()
      local app = vim.tbl_extend('force', APP, { env = { 'FOO=bar' } })
      local lines = read_lines(envfile(app))

      assert.same({ 'FOO=bar', 'PATH=/opt/rift:/usr/local/bin:/usr/bin:/bin' }, lines)
    end)

    it('does not double-prefix /opt/rift on a second write', function()
      local app = vim.tbl_extend('force', APP, { env = { 'PATH=/opt/rift:/usr/bin' } })
      local lines = read_lines(envfile(app))

      assert.same({ 'PATH=/opt/rift:/usr/bin' }, lines)
    end)

    it('extra overrides app env by key, keeping the first position', function()
      local lines = read_lines(envfile(APP, {
        VIRTUAL_ENV = '/venv2',
        PYTHONUNBUFFERED = '0',
        NEW = 'x',
      }))

      assert.same({
        'PATH=/opt/rift:/usr/local/bin:/usr/bin:/bin',
        'PYTHONUNBUFFERED=0',
        'VIRTUAL_ENV=/venv2',
        'NEW=x',
      }, lines)
    end)

    it('keeps the last value when app env repeats a key', function()
      local app = vim.tbl_extend('force', APP, { env = { 'A=1', 'B=2', 'A=3' } })
      local lines = read_lines(envfile(app))

      assert.same({ 'A=3', 'B=2', 'PATH=/opt/rift:/usr/local/bin:/usr/bin:/bin' }, lines)
    end)

    it('preserves = inside values', function()
      local app =
        vim.tbl_extend('force', APP, { env = { 'DSN=postgres://u:p@h/db?sslmode=require' } })
      local lines = read_lines(envfile(app))

      assert.equals('DSN=postgres://u:p@h/db?sslmode=require', lines[1])
    end)

    it('overwrites an existing file atomically (no temp file left behind)', function()
      envfile(APP)
      envfile(APP, { X = '1' })

      assert.same({ 'ty' }, vim.fn.readdir(cache .. ENV_DIR))
    end)

    it('refuses to write without knowing the project and the server', function()
      for _, opts in ipairs({ nil, { project = PROJECT }, { server = 'ty' } }) do
        assert.has_error(function()
          run.envfile(base_cfg(), APP, nil, opts)
        end)
      end
    end)

    it('keeps a server name to one path segment', function()
      local path = run.envfile(base_cfg(), APP, nil, { project = PROJECT, server = '../x y' })
      assert.equals(cache .. ENV_DIR .. '/..-x-y', path)
    end)
  end)

  -- Docker reads an env file only when the container starts, which for an
  -- LSP server is long after its argv was built and again on every restart.
  -- A file shared between servers started each one with whatever the last
  -- writer left: rust-analyzer lost `CARGO_TARGET_DIR` and built into the
  -- project.
  describe('one env file per server', function()
    ---@param argv string[]
    ---@return string
    local function envfile_of(argv)
      return argv[index_of(argv, '--env-file') + 1]
    end

    it('gives each server a file holding its own extras and no one else', function()
      local a = envfile_of(run.argv(base_cfg(), base_spec({ server = 'a', env = { X = '1' } })))
      local b = envfile_of(run.argv(base_cfg(), base_spec({ server = 'b', env = { Y = '2' } })))

      assert.equals(cache .. ENV_DIR .. '/a', a)
      assert.equals(cache .. ENV_DIR .. '/b', b)
      assert.is_true(vim.tbl_contains(read_lines(a), 'X=1'))
      assert.is_false(vim.tbl_contains(read_lines(a), 'Y=2'))
      assert.is_true(vim.tbl_contains(read_lines(b), 'Y=2'))
      assert.is_false(vim.tbl_contains(read_lines(b), 'X=1'))
      for _, path in ipairs({ a, b }) do
        assert.equals(384, vim.uv.fs_stat(path).mode % 512) -- 0600
      end
    end)

    it('gives a probe a file of its own, leaving the servers alone', function()
      local a = envfile_of(run.argv(base_cfg(), base_spec({ server = 'a', env = { X = '1' } })))
      local b = envfile_of(run.argv(base_cfg(), base_spec({ server = 'b', env = { Y = '2' } })))
      local before = { read_lines(a), read_lines(b) }

      local calls, restore = H.stub_system({ { entrypoint = 'rustc' } })
      local ok, err = pcall(run.probe, base_cfg(), APP, PROJECT, 'rustc', {}, { bin_mount = BIN })
      restore()
      assert.is_true(ok, err)

      assert.same(before, { read_lines(a), read_lines(b) })
      assert.equals(cache .. ENV_DIR .. '/probe', envfile_of(calls[1].argv))
      assert.equals(384, vim.uv.fs_stat(cache .. ENV_DIR .. '/probe').mode % 512)
    end)

    it('gives a probe with env of its own a file named by that env', function()
      -- Probes run side by side: a plain one rewriting a shared file before
      -- docker read it would start this one without its env.
      local calls, restore = H.stub_system({ { entrypoint = 'rustc' } })
      run.probe(base_cfg(), APP, PROJECT, 'rustc', {}, { bin_mount = BIN })
      run.probe(
        base_cfg(),
        APP,
        PROJECT,
        'rustc',
        {},
        { bin_mount = BIN, env = { RUSTUP_AUTO_INSTALL = '0' } }
      )
      restore()

      local plain, own = envfile_of(calls[1].argv), envfile_of(calls[2].argv)
      assert.equals(cache .. ENV_DIR .. '/probe', plain)
      assert.are_not.equal(plain, own)
      assert.is_false(vim.tbl_contains(read_lines(plain), 'RUSTUP_AUTO_INSTALL=0'))
      assert.is_true(vim.tbl_contains(read_lines(own), 'RUSTUP_AUTO_INSTALL=0'))
    end)

    it('will not build an argv without knowing whose file to write', function()
      local spec = base_spec()
      spec.server = nil
      local ok, err = pcall(run.argv, base_cfg(), spec)
      assert.is_false(ok)
      assert.is_truthy(tostring(err):match('spec%.server is required'), err)
    end)
  end)

  describe('project_key()', function()
    it('is the basename, sanitised, and a digest prefix of the path', function()
      assert.equals(
        'my-proj-' .. vim.fn.sha256('/Users/me/my proj'):sub(1, 12),
        run.project_key('/Users/me/my proj')
      )
    end)

    it('is the key provision.project_dir files a project under', function()
      local dir = require('rift.provision').project_dir('target', PROJECT)
      assert.equals(vim.fs.basename(dir), run.project_key(PROJECT))
    end)

    it('is the directory env_dir keeps a project in, with one per container', function()
      assert.equals(cache .. '/env/' .. run.project_key(PROJECT), run.env_dir(PROJECT))
      assert.equals(cache .. ENV_DIR, run.env_dir(PROJECT, APP.id))
    end)
  end)

  describe('name()', function()
    it('is rift-<project basename>-<server>-<pid>-<nonce>', function()
      local name = run.name('/Users/me/proj', 'ty')
      assert.is_not_nil(name:match('^rift%-proj%-ty%-%d+%-%x+$'), name)
      assert.is_truthy(vim.startswith(name, string.format('rift-proj-ty-%d-', vim.fn.getpid())))
    end)

    it('is never the same twice', function()
      local a, b = run.name('/Users/me/proj', 'ty'), run.name('/Users/me/proj', 'ty')
      assert.is_not_nil(a:match('^rift%-proj%-ty%-%d+%-%x+$'))
      assert.is_not_nil(b:match('^rift%-proj%-ty%-%d+%-%x+$'))
      assert.are_not.equal(a, b)
    end)

    it('sanitises characters docker rejects', function()
      local name = run.name('/Users/me/my proj@2', 'typescript-language-server')
      assert.is_not_nil(name:match('^[%w][%w_.%-]*$'))
      assert.is_truthy(
        vim.startswith(
          name,
          string.format('rift-my-proj-2-typescript-language-server-%d-', vim.fn.getpid())
        )
      )
    end)

    it('strips a trailing slash from the project path', function()
      assert.is_not_nil(run.name('/Users/me/proj/', 'ty'):match('^rift%-proj%-ty%-%d+%-%x+$'))
    end)
  end)

  describe('name_of()', function()
    it('reads the name back out of an argv', function()
      assert.equals(
        'rift-proj-ty-1-ab',
        run.name_of({ 'docker', 'run', '--name', 'rift-proj-ty-1-ab', 'img' })
      )
    end)

    it('is nil for an argv without one, or for no argv', function()
      assert.is_nil(run.name_of({ 'ty', 'server' }))
      assert.is_nil(run.name_of({ 'docker', 'run', '--name' }))
      assert.is_nil(run.name_of(function() end))
    end)
  end)
  describe('saved probe answers', function()
    -- What a probe found that a later session can reuse: kept beside the
    -- container's env files, so a recreate prunes them and `:RiftCleanup`
    -- removes them with the rest.

    it('answers what was saved for the same container and image', function()
      run.remember(PROJECT, APP, 'requires:go', 'present')
      assert.equals('present', run.recall(PROJECT, APP, 'requires:go'))
    end)

    it('answers nothing that was never saved', function()
      assert.is_nil(run.recall(PROJECT, APP, 'requires:go'))
    end)

    it('keeps several answers side by side', function()
      run.remember(PROJECT, APP, 'requires:go', 'present')
      run.remember(PROJECT, APP, 'libc', 'gnu')
      assert.equals('present', run.recall(PROJECT, APP, 'requires:go'))
      assert.equals('gnu', run.recall(PROJECT, APP, 'libc'))
    end)

    it('answers nothing for another image of the same container', function()
      -- A snapshot keeps the container id and changes the image.
      run.remember(PROJECT, APP, 'requires:go', 'present')
      local other = vim.tbl_extend('force', APP, { image = 'sha256:' .. string.rep('b', 64) })
      assert.is_nil(run.recall(PROJECT, other, 'requires:go'))
    end)

    it('answers nothing for another container', function()
      run.remember(PROJECT, APP, 'requires:go', 'present')
      local other = vim.tbl_extend('force', APP, { id = string.rep('c', 64) })
      assert.is_nil(run.recall(PROJECT, other, 'requires:go'))
    end)

    it("keeps them in the container's env directory, private", function()
      run.remember(PROJECT, APP, 'libc', 'gnu')
      local file = cache .. ENV_DIR .. '/probes.json'
      assert.equals(1, vim.fn.filereadable(file))
      assert.equals('rw-------', vim.fn.getfperm(file))
    end)

    it('treats a file it cannot read as nothing saved', function()
      run.remember(PROJECT, APP, 'libc', 'gnu')
      vim.fn.writefile({ 'not json' }, cache .. ENV_DIR .. '/probes.json')
      assert.is_nil(run.recall(PROJECT, APP, 'libc'))
      -- and writing replaces it
      run.remember(PROJECT, APP, 'libc', 'musl')
      assert.equals('musl', run.recall(PROJECT, APP, 'libc'))
    end)

    it("forget_answers() drops every container's answers for the project", function()
      local other = vim.tbl_extend('force', APP, { id = string.rep('c', 64) })
      run.remember(PROJECT, APP, 'libc', 'gnu')
      run.remember(PROJECT, other, 'libc', 'gnu')

      run.forget_answers(PROJECT)

      assert.is_nil(run.recall(PROJECT, APP, 'libc'))
      assert.is_nil(run.recall(PROJECT, other, 'libc'))
    end)
  end)
end)
