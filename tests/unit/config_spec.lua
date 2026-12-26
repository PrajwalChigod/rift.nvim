local config = require('rift.config')
local H = require('tests.helpers')

local scratch_dir = H.scratch

describe('rift.config', function()
  local dir

  before_each(function()
    dir = scratch_dir()
  end)

  after_each(function()
    vim.fn.delete(dir, 'rf')
  end)

  it('path() joins root and filename', function()
    assert.equals(dir .. '/.rift.json', config.path(dir))
  end)

  it('load() on an absent file returns defaults', function()
    local tbl = config.load(dir)
    assert.is_not_nil(tbl)
    assert.equals(1, tbl.version)
    assert.equals('docker', tbl.docker.bin)
    assert.same({}, tbl.docker.args)
    assert.same({}, tbl.run.extra_args)
  end)

  it('save() then load() round-trips and preserves unknown keys', function()
    local written = {
      version = 1,
      container = { compose_service = 'app', id = 'abc123' },
      docker = { bin = 'docker' },
      an_unknown_future_key = { nested = true, list = { 1, 2, 3 } },
    }
    assert.is_true(config.save(dir, written))

    local loaded = config.load(dir)
    assert.is_not_nil(loaded)
    assert.equals('app', loaded.container.compose_service)
    assert.equals('abc123', loaded.container.id)
    assert.same({ nested = true, list = { 1, 2, 3 } }, loaded.an_unknown_future_key)
    -- defaults still filled in for keys the written table omitted
    assert.same({}, loaded.run.extra_args)
  end)

  it('update() preserves keys the mutator does not touch', function()
    assert.is_true(config.save(dir, {
      version = 1,
      container = { compose_service = 'app' },
      docker = { bin = 'docker' },
    }))

    local result = config.update(dir, function(tbl)
      tbl.languages = { enabled = { 'python' } }
    end)

    assert.is_not_nil(result)
    assert.equals('app', result.container.compose_service)
    assert.same({ 'python' }, result.languages.enabled)

    local reloaded = config.load(dir)
    assert.equals('app', reloaded.container.compose_service)
    assert.same({ 'python' }, reloaded.languages.enabled)
  end)

  it('load() on malformed JSON returns nil and logs an error', function()
    local file = config.path(dir)
    local fd = io.open(file, 'w')
    fd:write('{ not valid json')
    fd:close()

    local log = require('rift.log')
    local original_error = log.error
    local logged = {}
    log.error = function(msg)
      logged[#logged + 1] = msg
    end

    local ok, result = pcall(config.load, dir)

    log.error = original_error

    assert.is_true(ok)
    assert.is_nil(result)
    assert.equals(1, #logged)
    assert.is_true(logged[1]:find(file, 1, true) ~= nil)
  end)

  it('save() stamps the current schema version', function()
    assert.is_true(config.save(dir, { container = { name = 'x' } }))
    local raw = vim.json.decode(table.concat(vim.fn.readfile(config.path(dir)), '\n'))
    assert.equals(config.SCHEMA_VERSION, raw.version)
  end)

  it('load() refuses a file written by a newer rift', function()
    vim.fn.writefile({ '{"version": 99, "container": {"name": "x"}}' }, config.path(dir))
    local notified = {}
    local original = vim.notify
    vim.notify = function(msg, level)
      notified[#notified + 1] = { msg = msg, level = level }
    end
    local loaded = config.load(dir)
    vim.notify = original

    assert.is_nil(loaded)
    assert.equals(1, #notified)
    assert.equals(vim.log.levels.ERROR, notified[1].level)
    assert.is_truthy(notified[1].msg:find('schema version 99', 1, true))
  end)

  it('load() treats a file with no version as the current one', function()
    vim.fn.writefile({ '{"container": {"name": "x"}}' }, config.path(dir))
    local loaded = config.load(dir)
    assert.equals(config.SCHEMA_VERSION, loaded.version)
    assert.equals('x', loaded.container.name)
  end)

  describe('migration of adapters.lsp', function()
    local original_notify
    before_each(function()
      original_notify = vim.notify
      vim.notify = function() end
    end)
    after_each(function()
      vim.notify = original_notify
    end)

    it('moves language keys under servers and keeps overrides where they are', function()
      assert.is_true(config.save(dir, {
        adapters = {
          lsp = {
            python = { 'ty', 'ruff' },
            go = 'gopls',
            overrides = { ty = { version = '0.0.79' } },
          },
        },
      }))

      local loaded = config.load(dir)
      assert.same({ 'ty', 'ruff' }, loaded.adapters.lsp.servers.python)
      assert.equals('gopls', loaded.adapters.lsp.servers.go)
      assert.same({ ty = { version = '0.0.79' } }, loaded.adapters.lsp.overrides)
      assert.is_nil(loaded.adapters.lsp.python)
      assert.is_nil(loaded.adapters.lsp.go)
    end)

    it('is written back in the new shape by the next update()', function()
      assert.is_true(config.save(dir, { adapters = { lsp = { python = 'ty' } } }))
      config.update(dir, function() end)
      local raw = vim.json.decode(table.concat(vim.fn.readfile(config.path(dir)), '\n'))
      assert.same({ servers = { python = 'ty' } }, raw.adapters.lsp)
    end)

    it('leaves a file already in the new shape untouched', function()
      assert.is_true(config.save(dir, {
        adapters = { lsp = { servers = { python = 'ty' }, overrides = { ty = {} } } },
      }))
      local loaded = config.load(dir)
      assert.same({ python = 'ty' }, loaded.adapters.lsp.servers)
      assert.same({ ty = {} }, loaded.adapters.lsp.overrides)
    end)

    it('keeps servers when both shapes are present, and does not move the rest', function()
      assert.is_true(config.save(dir, {
        adapters = { lsp = { servers = { python = 'ty' }, python = 'pyright' } },
      }))
      local loaded = config.load(dir)
      assert.same({ python = 'ty' }, loaded.adapters.lsp.servers)
      assert.equals('pyright', loaded.adapters.lsp.python)
    end)
  end)

  describe('defaults stay out of the file', function()
    local function raw()
      return vim.json.decode(table.concat(vim.fn.readfile(config.path(dir)), '\n'))
    end

    it('update() writes no docker or run block the file did not have', function()
      assert.is_true(config.save(dir, { version = 1, container = { name = 'x' } }))

      config.update(dir, function(tbl)
        tbl.container.id = 'abc123'
      end)

      local written = raw()
      assert.equals('abc123', written.container.id)
      assert.is_nil(written.docker)
      assert.is_nil(written.run)
      -- `load` still fills them in for everything that uses the config.
      assert.equals('docker', config.load(dir).docker.bin)
      assert.same({}, config.load(dir).run.extra_args)
    end)

    it('keeps a docker.bin the user chose', function()
      assert.is_true(config.save(dir, { version = 1, docker = { bin = 'podman' } }))

      config.update(dir, function(tbl)
        tbl.container = { name = 'x' }
      end)

      assert.same({ bin = 'podman' }, raw().docker)
      assert.equals('podman', config.load(dir).docker.bin)
      assert.same({}, config.load(dir).docker.args)
    end)

    it('read() returns the file as written', function()
      assert.is_true(config.save(dir, { version = 1, container = { name = 'x' } }))
      assert.same({ version = 1, container = { name = 'x' } }, config.read(dir))
    end)
  end)

  describe('validation', function()
    local original_error, original_warn, errors, warnings

    before_each(function()
      errors, warnings = {}, {}
      local log = require('rift.log')
      original_error, original_warn = log.error, log.warn
      log.error = function(msg)
        errors[#errors + 1] = msg
      end
      log.warn = function(msg)
        warnings[#warnings + 1] = msg
      end
    end)

    after_each(function()
      local log = require('rift.log')
      log.error, log.warn = original_error, original_warn
    end)

    local function write(tbl)
      vim.fn.writefile({ vim.json.encode(tbl) }, config.path(dir))
    end

    --- `load` refuses the file, returns the message and logs it once.
    local function refused(tbl, message)
      write(tbl)
      local loaded, err = config.load(dir)
      assert.is_nil(loaded)
      assert.is_truthy(err and err:find(message, 1, true), err)
      assert.equals(1, #errors)
      assert.is_truthy(errors[1]:find(message, 1, true), errors[1])
    end

    local cases = {
      { { docker = 'docker' }, 'docker: expected an object' },
      { { docker = { bin = '' } }, 'docker.bin: expected a non-empty string' },
      { { docker = { bin = 3 } }, 'docker.bin: expected a non-empty string' },
      { { docker = { args = '-H x' } }, 'docker.args: expected a list of strings' },
      { { docker = { args = { '-H', 1 } } }, 'docker.args: expected a list of strings' },
      { { run = { extra_args = '--gpus all' } }, 'run.extra_args: expected a list of strings' },
      { { run = 'x' }, 'run: expected an object' },
      { { languages = { enabled = 'python' } }, 'languages.enabled: expected a list of strings' },
      {
        { languages = { enabled = { 'typescript' } } },
        "languages.enabled: unknown language 'typescript'",
      },
      { { languages = { c = { build_dir = 1 } } }, 'languages.c.build_dir: expected a string' },
      {
        { languages = { cpp = { build_dir = {} } } },
        'languages.cpp.build_dir: expected a string',
      },
      {
        { languages = { python = { interpreter = false } } },
        'languages.python.interpreter: expected a string',
      },
      { { languages = { python = 'ty' } }, 'languages.python: expected an object' },
      {
        { adapters = { lsp = { servers = { python = 'pylsp' } } } },
        "adapters.lsp.servers.python: unknown server 'pylsp'",
      },
      {
        { adapters = { lsp = { servers = { python = { 'ty', 'pylsp' } } } } },
        "adapters.lsp.servers.python: unknown server 'pylsp'",
      },
      {
        { adapters = { lsp = { servers = { python = { 'ty', 3 } } } } },
        'adapters.lsp.servers.python: expected a server name or a list of them',
      },
      {
        { adapters = { lsp = { servers = { typescript = 'vtsls' } } } },
        "adapters.lsp.servers.typescript: unknown language 'typescript'",
      },
      {
        { adapters = { lsp = { servers = { javascript = 'vtsls' } } } },
        'adapters.lsp.servers.javascript: `vtsls` was replaced by `ts_ls` in rift 0.1.6',
      },
      {
        { adapters = { lsp = { servers = { javascript = { 'tsc', 'vtsls' } } } } },
        'adapters.lsp.servers.javascript: `vtsls` was replaced by `ts_ls` in rift 0.1.6',
      },
      {
        { adapters = { lsp = { overrides = { vtsls = { settings = {} } } } } },
        'adapters.lsp.overrides.vtsls: `vtsls` was replaced by `ts_ls` in rift 0.1.6',
      },
      {
        { adapters = { lsp = { overrides = { ty = 'x' } } } },
        'adapters.lsp.overrides.ty: expected an object',
      },
      {
        { adapters = { lsp = { overrides = { ty = { version = 79 } } } } },
        'adapters.lsp.overrides.ty.version: expected a string',
      },
      {
        { adapters = { lsp = { overrides = { ty = { settings = 'x' } } } } },
        'adapters.lsp.overrides.ty.settings: expected an object',
      },
      {
        { adapters = { lsp = { overrides = { clangd = { source = 'distro' } } } } },
        'adapters.lsp.overrides.clangd.source: expected "download" or "image"',
      },
      {
        { adapters = { lsp = { overrides = { pyright = { source = 'image' } } } } },
        'adapters.lsp.overrides.pyright.source: "image" is supported only for clangd',
      },
      { { adapters = { dap = 'x' } }, 'adapters.dap: expected an object' },
      { { adapters = { dap = { aliases = 'x' } } }, 'adapters.dap.aliases: expected an object' },
      {
        { adapters = { dap = { aliases = { python = true } } } },
        'adapters.dap.aliases.python: expected the name of a debug adapter, or false',
      },
      {
        { adapters = { dap = { aliases = { python = 'pdb' } } } },
        "adapters.dap.aliases.python: unknown debug adapter 'pdb'",
      },
      {
        { adapters = { dap = { overrides = { pdb = {} } } } },
        "adapters.dap.overrides.pdb: unknown debug adapter 'pdb'",
      },
      {
        { adapters = { dap = { overrides = { debugpy = { version = 1 } } } } },
        'adapters.dap.overrides.debugpy.version: expected a string',
      },
      { { container = 'app' }, 'container: expected an object' },
      { { container = { name = 3 } }, 'container.name: expected a string' },
      {
        { container = { compose_service = 'app', compose_project = 1 } },
        'container.compose_project: expected a string',
      },
      { { container = { id = 'x', image = 2 } }, 'container.image: expected a string' },
      {
        { container = { image = 'sha256:x' } },
        'container: expected at least one of compose_service, name, id',
      },
    }
    for _, case in ipairs(cases) do
      it('refuses ' .. vim.json.encode(case[1]), function()
        refused(case[1], case[2])
      end)
    end

    it('passes a file that uses every key', function()
      write({
        version = 1,
        container = {
          compose_service = 'app',
          compose_project = 'myapp',
          name = 'myapp-app-1',
          id = 'abc',
          image = 'sha256:x',
        },
        docker = { bin = 'docker', args = { '--context', 'x' } },
        run = { extra_args = { '--gpus', 'all' } },
        languages = {
          enabled = { 'python', 'cpp' },
          python = { interpreter = 'auto' },
          c = { build_dir = 'build' },
          cpp = { build_dir = 'build' },
        },
        adapters = {
          lsp = {
            servers = { python = { 'ty', 'ruff' }, go = 'gopls' },
            overrides = {
              ty = { version = '0.0.79', settings = { a = 1 } },
              clangd = { source = 'image' },
            },
          },
        },
      })

      assert.is_not_nil(config.load(dir))
      assert.same({}, errors)
      assert.same({}, warnings)
    end)

    it('warns about an unknown key once across loads, and still loads', function()
      write({ container = { name = 'x' }, adapter = { lsp = {} } })

      assert.is_not_nil(config.load(dir))
      assert.is_not_nil(config.load(dir))

      assert.same({}, errors)
      assert.equals(1, #warnings)
      assert.is_truthy(warnings[1]:find('unknown key `adapter`', 1, true))
    end)

    it('says the settings do not carry over when it refuses vtsls', function()
      write({
        container = { name = 'x' },
        adapters = { lsp = { servers = { javascript = 'vtsls' } } },
      })

      local _, err = config.load(dir)

      assert.is_truthy(err:find('settings', 1, true), err)
    end)

    it('warns that a version for a server rift pins is not used, and still loads', function()
      write({
        container = { name = 'x' },
        adapters = { lsp = { overrides = { ts_ls = { version = '5.0.0', settings = {} } } } },
      })

      assert.is_not_nil(config.load(dir))

      assert.same({}, errors)
      assert.equals(1, #warnings)
      assert.is_truthy(
        warnings[1]:find('adapters.lsp.overrides.ts_ls.version', 1, true),
        warnings[1]
      )
      assert.is_truthy(warnings[1]:find('rift pins ts_ls to', 1, true), warnings[1])
    end)

    it('names the path of a nested unknown key', function()
      write({
        container = { name = 'x', service = 'app' },
        languages = { go = { build_dir = 'b' } },
      })

      assert.is_not_nil(config.load(dir))

      local all = table.concat(warnings, '\n')
      assert.is_truthy(all:find('unknown key `container.service`', 1, true), all)
      assert.is_truthy(all:find('unknown key `languages.go.build_dir`', 1, true), all)
    end)

    it('update() on an invalid file writes nothing', function()
      write({ run = { extra_args = '--gpus all' } })
      local before = vim.fn.readfile(config.path(dir))

      assert.is_nil(config.update(dir, function(tbl)
        tbl.container = { name = 'x' }
      end))

      assert.same(before, vim.fn.readfile(config.path(dir)))
    end)
  end)

  describe('git exclude', function()
    local function git(cwd, ...)
      local result = vim.system({ 'git', '-C', cwd, ... }, { text = true }):wait()
      assert.equals(0, result.code, result.stderr)
      return result.stdout
    end

    local function ignored(cwd)
      return vim.system({ 'git', '-C', cwd, 'check-ignore', '-q', '.rift.json' }):wait().code == 0
    end

    --- A repo with one commit, and a worktree of it beside.
    local function repo_and_worktree()
      local repo = dir .. '/repo'
      local wt = dir .. '/wt'
      vim.fn.mkdir(repo, 'p')
      git(repo, 'init', '-q')
      git(
        repo,
        '-c',
        'user.name=t',
        '-c',
        'user.email=t@t',
        'commit',
        '-q',
        '--allow-empty',
        '-m',
        'x'
      )
      git(repo, 'worktree', 'add', '-q', wt)
      return repo, wt
    end

    it('excludes in a plain checkout', function()
      vim.fn.mkdir(dir, 'p')
      git(dir, 'init', '-q')
      config.ensure_excluded(dir)
      assert.is_true(ignored(dir))
      assert.is_true(config.unexclude(dir))
      assert.is_false(ignored(dir))
    end)

    it('excludes in a worktree, where .git is a file', function()
      local repo, wt = repo_and_worktree()
      assert.equals(1, vim.fn.filereadable(wt .. '/.git'))

      config.ensure_excluded(wt)
      assert.is_true(ignored(wt))
      -- the exclude file is the common directory's, shared with the main checkout
      assert.is_true(vim.tbl_contains(vim.fn.readfile(repo .. '/.git/info/exclude'), '.rift.json'))

      assert.is_true(config.unexclude(wt))
      assert.is_false(ignored(wt))
    end)

    it('keeps the line while another worktree still has a .rift.json', function()
      local repo, wt = repo_and_worktree()
      config.ensure_excluded(repo)
      vim.fn.writefile({ '{}' }, wt .. '/.rift.json')

      local removed, kept_for = config.unexclude(repo)

      assert.is_false(removed)
      assert.equals(vim.uv.fs_realpath(wt .. '/.rift.json'), vim.uv.fs_realpath(kept_for))
      assert.is_true(ignored(wt))
      assert.is_true(ignored(repo))
    end)

    it('keeps the line while another project in the same checkout has a .rift.json', function()
      local repo = repo_and_worktree()
      config.ensure_excluded(repo)
      vim.fn.mkdir(repo .. '/services/api', 'p')
      vim.fn.writefile({ '{}' }, repo .. '/services/api/.rift.json')

      local removed, kept_for = config.unexclude(repo)

      assert.is_false(removed)
      assert.truthy(kept_for:match('services/api/%.rift%.json$'))
      assert.is_true(ignored(repo .. '/services/api'))
    end)
  end)

  describe('root()', function()
    --- `config.root()` from a buffer on `rel` under `dir`.
    local function root_from(rel)
      local file = dir .. '/' .. rel
      vim.fn.mkdir(vim.fs.dirname(file), 'p')
      vim.fn.writefile({}, file)
      vim.cmd.edit(vim.fn.fnameescape(file))
      local root = config.root()
      vim.cmd('bwipeout!')
      return vim.uv.fs_realpath(root)
    end

    local function touch(rel)
      vim.fn.mkdir(vim.fs.dirname(dir .. '/' .. rel), 'p')
      vim.fn.writefile({}, dir .. '/' .. rel)
    end

    it('takes a compose file nearer than .git, as in a monorepo', function()
      vim.fn.mkdir(dir .. '/.git', 'p')
      touch('backend/compose.yaml')
      assert.equals(vim.uv.fs_realpath(dir .. '/backend'), root_from('backend/app.py'))
    end)

    it('takes .git nearer than a compose file', function()
      touch('compose.yaml')
      vim.fn.mkdir(dir .. '/backend/.git', 'p')
      assert.equals(vim.uv.fs_realpath(dir .. '/backend'), root_from('backend/app.py'))
    end)

    it('takes .rift.json over any nearer marker', function()
      touch('.rift.json')
      touch('backend/compose.yaml')
      assert.equals(vim.uv.fs_realpath(dir), root_from('backend/app.py'))
    end)

    for _, name in ipairs(config.COMPOSE_FILES or {}) do
      it('recognises ' .. name, function()
        touch('backend/' .. name)
        assert.equals(vim.uv.fs_realpath(dir .. '/backend'), root_from('backend/app.py'))
      end)
    end

    it('knows all four compose file names', function()
      assert.same(
        { 'docker-compose.yml', 'docker-compose.yaml', 'compose.yml', 'compose.yaml' },
        config.COMPOSE_FILES
      )
    end)
  end)

  it('pretty-printer output is stable across re-saves (sorted keys)', function()
    local tbl = {
      version = 1,
      docker = { bin = 'docker', args = {} },
      container = { name = 'myapp-dev', compose_service = 'app' },
    }

    assert.is_true(config.save(dir, tbl))
    local first = table.concat(vim.fn.readfile(config.path(dir)), '\n')

    assert.is_true(config.save(dir, tbl))
    local second = table.concat(vim.fn.readfile(config.path(dir)), '\n')

    assert.equals(first, second)

    -- top-level keys appear alphabetically: container, docker, version
    local container_pos = first:find('"container"', 1, true)
    local docker_pos = first:find('"docker"', 1, true)
    local version_pos = first:find('"version"', 1, true)
    assert.is_true(container_pos < docker_pos)
    assert.is_true(docker_pos < version_pos)
  end)
end)
