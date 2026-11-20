local remote = require('rift.remote')
local run = require('rift.run')
local H = require('tests.helpers')

local IMAGE = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
local SITE = '/usr/local/lib/python3.11/site-packages/requests/api.py'

local scratch = H.scratch

describe('rift.remote', function()
  local cache, host_project, original_cache_dir, original_system, calls
  local notifications, original_notify
  local app, cfg

  --- Stub `vim.system` for `docker cp`: when `content` is given the copy
  --- succeeds and writes it to the destination, otherwise it exits 1 as
  --- docker does for a path the container does not have.
  ---@param content string[]?
  local function stub_docker(content)
    vim.system = function(argv, ...)
      -- Neovim probes for its Python provider on the first `filetype=python`;
      -- only docker calls are this module's business.
      if argv[1] ~= 'docker' then
        return original_system(argv, ...)
      end
      calls[#calls + 1] = argv
      local code, stderr = 1, 'Error: No such container:path\n'
      if content and argv[2] == 'cp' then
        vim.fn.writefile(content, argv[#argv])
        code, stderr = 0, ''
      end
      return {
        wait = function()
          return { code = code, stdout = '', stderr = stderr }
        end,
      }
    end
  end

  --- Open `file` the way `gd` does, and return the buffer Neovim made.
  ---@param file string
  ---@return integer
  local function open(file)
    vim.cmd.edit(vim.fn.fnameescape(file))
    return vim.api.nvim_get_current_buf()
  end

  before_each(function()
    cache = scratch()
    host_project = scratch()
    original_cache_dir = run.cache_dir
    run.cache_dir = function()
      return cache
    end

    calls = {}
    original_system = vim.system

    notifications = {}
    original_notify = vim.notify
    vim.notify = function(msg, level)
      notifications[#notifications + 1] = { msg = msg, level = level }
    end

    cfg = { docker = { bin = 'docker', args = {} } }
    app = {
      id = '3f2a9c1b7e44',
      name = 'myapp-app-1',
      image = IMAGE,
      mounts = {
        { type = 'bind', source = host_project, destination = '/app', rw = true },
      },
    }

    remote.setup(cfg, app, host_project)
  end)

  after_each(function()
    remote.teardown()
    vim.system = original_system
    vim.notify = original_notify
    run.cache_dir = original_cache_dir
    vim.cmd('silent! %bwipeout!')
    vim.fn.delete(cache, 'rf')
    vim.fn.delete(host_project, 'rf')
  end)

  describe('the three-way decision', function()
    it('leaves a genuinely new local file alone', function()
      stub_docker()

      local buf = open(host_project .. '/newfile.py')

      assert.same({}, calls)
      assert.equals('', vim.bo[buf].buftype)
      assert.is_true(vim.bo[buf].modifiable)
      assert.is_nil(vim.b[buf].rift_remote)
    end)

    it('redirects a path under an app mount to the host file', function()
      stub_docker()
      vim.fn.writefile({ 'on the host' }, host_project .. '/main.py')

      local placeholder = open('/app/main.py')
      vim.wait(1000, function()
        return vim.api.nvim_buf_get_name(0) ~= '/app/main.py'
      end, 10)

      -- macOS resolves /var to /private/var when Neovim expands the name
      assert.equals(vim.uv.fs_realpath(host_project) .. '/main.py', vim.api.nvim_buf_get_name(0))
      assert.same({ 'on the host' }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
      assert.same({}, calls)
      assert.is_false(vim.api.nvim_buf_is_valid(placeholder))
    end)

    describe('reached the way `gd` reaches it', function()
      local host_file

      --- Jump to line 20, column 3 of `/app/main.py`, as `gd` would.
      ---@param focus boolean
      local function show(focus)
        local location = {
          uri = 'file:///app/main.py',
          range = {
            start = { line = 19, character = 2 },
            ['end'] = { line = 19, character = 2 },
          },
        }
        return pcall(vim.lsp.util.show_document, location, 'utf-8', { focus = focus })
      end

      --- Every buffer still named after the app's mount path.
      local function placeholders()
        return vim.tbl_filter(function(b)
          return vim.api.nvim_buf_get_name(b) == '/app/main.py'
        end, vim.api.nvim_list_bufs())
      end

      before_each(function()
        stub_docker()
        local lines = {}
        for i = 1, 30 do
          lines[i] = 'line ' .. i
        end
        vim.fn.writefile(lines, host_project .. '/main.py')
        host_file = vim.uv.fs_realpath(host_project) .. '/main.py'
        -- The tag stack records the word under the cursor before jumping.
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'caller' })
      end)

      it('lands on the definition, not line 1', function()
        -- The cursor is set before the redirect happens: in an empty
        -- placeholder that was `Invalid cursor line: out of range`.
        local ok, err = show(true)
        assert.is_true(ok, err)
        vim.wait(1000, function()
          return vim.api.nvim_buf_get_name(0) == host_file
        end, 10)

        assert.equals(host_file, vim.api.nvim_buf_get_name(0))
        assert.same({ 20, 2 }, vim.api.nvim_win_get_cursor(0))
        assert.same({}, placeholders())
        assert.same({}, calls)
      end)

      it('redirects the window it was shown in, not the current one', function()
        local here = vim.api.nvim_get_current_win()
        local mine = vim.api.nvim_get_current_buf()

        -- Without focus, `show_document` opens a window of its own and
        -- leaves the current one where it was.
        local ok, err = show(false)
        assert.is_true(ok, err)
        local shown
        vim.wait(1000, function()
          for _, win in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)) == host_file then
              shown = win
            end
          end
          return shown ~= nil
        end, 10)

        assert.is_not_nil(shown)
        assert.are_not.equal(here, shown)
        assert.same({ 20, 2 }, vim.api.nvim_win_get_cursor(shown))
        assert.equals(here, vim.api.nvim_get_current_win())
        assert.equals(mine, vim.api.nvim_win_get_buf(here))
        assert.same({}, placeholders())
      end)
    end)

    it('fetches a container-only path and makes it read-only', function()
      stub_docker({ 'def get(url):', '    pass' })

      local buf = open(SITE)

      assert.same({
        'docker',
        'cp',
        '-L',
        app.id .. ':' .. SITE,
        cache .. '/files/sha256-' .. IMAGE:sub(8) .. SITE,
      }, calls[1])
      assert.same({ 'def get(url):', '    pass' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.equals('python', vim.bo[buf].filetype)
      assert.equals('acwrite', vim.bo[buf].buftype)
      assert.is_false(vim.bo[buf].modifiable)
      assert.is_true(vim.bo[buf].readonly)
      assert.is_false(vim.bo[buf].modified)
      assert.same({ container = app.id, path = SITE }, vim.b[buf].rift_remote)
    end)

    it('keeps the container path as the buffer name, for the second hop', function()
      stub_docker({ 'x = 1' })

      local buf = open(SITE)

      assert.equals(SITE, vim.api.nvim_buf_get_name(buf))
    end)

    it('leaves the buffer empty when the container has no such file', function()
      stub_docker()

      local buf = open('/nowhere/at/all.py')

      assert.equals(1, #calls)
      assert.same({ '' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.equals('', vim.bo[buf].buftype)
      assert.is_true(vim.bo[buf].modifiable)
      assert.same({}, notifications)
    end)

    it('does nothing once torn down', function()
      remote.teardown()
      stub_docker({ 'x = 1' })

      local buf = open(SITE)

      assert.same({}, calls)
      assert.equals('', vim.bo[buf].buftype)
    end)
  end)

  -- A path a rift server reported that is outside the project and the app's
  -- mounts is the container's, whatever the host has at that path: the host's
  -- directory (`/etc`, `/usr/include`) or even the file itself is a
  -- coincidence of two machines both having a Linux-looking tree.
  describe('a path a server reported', function()
    local elsewhere

    before_each(function()
      -- A host directory that is neither the project nor an app mount.
      elsewhere = scratch()
    end)

    it('is fetched though the host has its directory', function()
      stub_docker({ 'ID=debian' })
      local file = elsewhere .. '/os-release'

      remote.expect(file)
      local buf = open(file)

      assert.equals(1, #calls)
      assert.same({ 'ID=debian' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.equals('acwrite', vim.bo[buf].buftype)
      assert.is_false(vim.bo[buf].modifiable)
      assert.same({ container = app.id, path = file }, vim.b[buf].rift_remote)
    end)

    it('is the container copy though the host has the file too', function()
      stub_docker({ 'from the container' })
      local file = elsewhere .. '/stdio.h'
      vim.fn.writefile({ 'from the host' }, file)

      remote.expect(file)
      local buf = open(file)

      assert.same({ 'from the container' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.is_false(vim.bo[buf].modifiable)
      assert.is_false(vim.bo[buf].modified)
      assert.same({ container = app.id, path = file }, vim.b[buf].rift_remote)
    end)

    -- gopls or cargo downloaded a module the image lacks into the server's
    -- own container: the app container has no such path.
    describe("only in the server's own container", function()
      local MOD = '/go/pkg/mod/github.com/pkg/errors@v0.9.1/errors.go'
      local SERVER = 'rift-proj-gopls-1-ab'

      --- `docker cp` succeeds from `SERVER` only, or from nowhere.
      local function stub_server_only(content)
        vim.system = function(argv, ...)
          if argv[1] ~= 'docker' then
            return original_system(argv, ...)
          end
          calls[#calls + 1] = argv
          local code = 1
          if content and argv[2] == 'cp' and vim.startswith(argv[4], SERVER .. ':') then
            vim.fn.writefile(content, argv[#argv])
            code = 0
          end
          return {
            wait = function()
              return { code = code, stdout = '', stderr = '' }
            end,
          }
        end
      end

      it('is fetched from that container, read-only and uncached', function()
        stub_server_only({ 'package errors' })

        remote.expect(MOD, SERVER)
        local buf = open(MOD)

        assert.equals(app.id .. ':' .. MOD, calls[1][4])
        assert.equals(SERVER .. ':' .. MOD, calls[2][4])
        assert.same({ 'package errors' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
        assert.is_false(vim.bo[buf].modifiable)
        assert.equals(0, vim.fn.filereadable(remote.cache_path(app, MOD)))
      end)

      it('opens where `show_document` puts the cursor', function()
        stub_server_only({ 'package errors', '', 'func Wrap() {}' })
        remote.expect(MOD, SERVER)
        local location = {
          uri = vim.uri_from_fname(MOD),
          range = { start = { line = 2, character = 5 }, ['end'] = { line = 2, character = 5 } },
        }

        assert.is_true(pcall(vim.lsp.util.show_document, location, 'utf-8', { focus = true }))
        assert.same({ 3, 5 }, vim.api.nvim_win_get_cursor(0))
      end)

      it('says why, and leaves nothing to write, once that container is gone', function()
        stub_server_only()

        remote.expect(MOD, SERVER)
        local buf = open(MOD)

        assert.equals('nofile', vim.bo[buf].buftype)
        assert.is_false(vim.bo[buf].modifiable)
        assert.equals(1, #notifications)
        assert.equals(vim.log.levels.WARN, notifications[1].level)
        assert.is_truthy(notifications[1].msg:find(':RiftSnapshot', 1, true))
      end)
    end)

    it('is the container copy when `show_document` opens it', function()
      stub_docker({ 'from the container', 'second' })
      local file = elsewhere .. '/stdio.h'
      vim.fn.writefile({ 'from the host', 'second' }, file)
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'caller' })

      remote.expect(file)
      local location = {
        uri = vim.uri_from_fname(file),
        range = { start = { line = 1, character = 0 }, ['end'] = { line = 1, character = 0 } },
      }
      assert.is_true(pcall(vim.lsp.util.show_document, location, 'utf-8', { focus = true }))

      assert.same({ 'from the container', 'second' }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
      assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(0))
    end)

    it('reads the host file when the container does not have it', function()
      stub_docker()
      local file = elsewhere .. '/only_here.py'
      vim.fn.writefile({ 'the host has it' }, file)

      remote.expect(file)
      local buf = open(file)

      assert.same({ 'the host has it' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.equals('', vim.bo[buf].buftype)
      assert.is_true(vim.bo[buf].modifiable)
      assert.is_false(vim.bo[buf].modified)
      assert.equals('python', vim.bo[buf].filetype)
      assert.is_nil(vim.b[buf].rift_remote)
    end)

    it('leaves a sibling nobody reported an ordinary new file', function()
      stub_docker({ 'ID=debian' })
      remote.expect(elsewhere .. '/os-release')

      local buf = open(elsewhere .. '/notes.txt')

      assert.same({}, calls)
      assert.equals('', vim.bo[buf].buftype)
      assert.is_true(vim.bo[buf].modifiable)
    end)

    it('is left alone when it is in the project or under an app mount', function()
      stub_docker({ 'from the container' })
      vim.fn.writefile({ 'on the host' }, host_project .. '/main.py')

      remote.expect(host_project .. '/main.py')
      remote.expect('/app/main.py')

      -- The project's own file is read from the host as ever.
      local buf = open(host_project .. '/main.py')
      assert.same({ 'on the host' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.same({}, calls)
      -- And one under the mount is still sent to the host, not fetched.
      open('/app/main.py')
      vim.wait(1000, function()
        return vim.api.nvim_buf_get_name(0) ~= '/app/main.py'
      end, 10)
      assert.equals(vim.uv.fs_realpath(host_project) .. '/main.py', vim.api.nvim_buf_get_name(0))
      assert.same({}, calls)
    end)

    it('ignores what is not an absolute path', function()
      stub_docker({ 'x' })

      remote.expect('relative/os-release')
      remote.expect('')
      remote.expect(nil)

      assert.same({}, calls)
    end)

    it('is forgotten when the shim is torn down and set up again', function()
      stub_docker({ 'ID=debian' })
      local file = elsewhere .. '/os-release'
      remote.expect(file)

      remote.setup(cfg, app, host_project)
      local buf = open(file)

      assert.same({}, calls)
      assert.equals('', vim.bo[buf].buftype)
    end)

    it('does nothing before the shim is set up', function()
      remote.teardown()
      stub_docker({ 'ID=debian' })
      local file = elsewhere .. '/stdio.h'
      vim.fn.writefile({ 'from the host' }, file)

      remote.expect(file)
      local buf = open(file)

      assert.same({}, calls)
      assert.same({ 'from the host' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    end)
  end)

  -- Paths a server reports under a mount rift gave its tooling container:
  -- neither the host nor the app container has the file there.
  describe('mounts only the tooling container has', function()
    local bin, root, tooling

    before_each(function()
      bin = scratch()
      root = vim.uv.fs_realpath(host_project)
      tooling = { { source = bin, dst = '/opt/rift', readonly = true } }
      remote.setup(cfg, app, host_project, function()
        return tooling
      end)
    end)

    after_each(function()
      vim.fn.delete(bin, 'rf')
    end)

    --- Write `lines` at `rel` under the host side of the binary mount.
    local function in_bin(rel, lines)
      vim.fn.mkdir(vim.fs.dirname(bin .. '/' .. rel), 'p')
      vim.fn.writefile(lines, bin .. '/' .. rel)
    end

    --- Put a named volume on the app at `/src/node_modules`, and rift's
    --- second mount of it at the project's path, whose empty mountpoint
    --- Docker leaves on the host.
    local function node_modules_volume()
      app.mounts[#app.mounts + 1] =
        { type = 'volume', name = 'proj_nm', destination = '/src/node_modules', rw = true }
      tooling[#tooling + 1] = { volume = 'proj_nm', dst = root .. '/node_modules' }
      vim.fn.mkdir(root .. '/node_modules', 'p')
    end

    it("reads clangd's builtin header from the host cache, read-only", function()
      stub_docker()
      in_bin('clangd/lib/clang/22/include/stddef.h', { '#define NULL 0' })
      local file = '/opt/rift/clangd/lib/clang/22/include/stddef.h'

      local buf = open(file)

      assert.same({}, calls)
      assert.equals(file, vim.api.nvim_buf_get_name(buf))
      assert.same({ '#define NULL 0' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.equals('acwrite', vim.bo[buf].buftype)
      assert.is_true(vim.bo[buf].readonly)
      assert.is_false(vim.bo[buf].modifiable)
      assert.is_truthy(vim.b[buf].rift_remote)
    end)

    it("reads tsc's bundled lib the same way", function()
      -- Measured 2026-09-19 against tsc 7.0.2: `gd` on `toUpperCase` returns
      -- this `file://` URI, not a `bundled://` one.
      stub_docker()
      in_bin('versions/tsc/7.0.2/lib/lib.es5.d.ts', { 'interface String {}' })

      local buf = open('/opt/rift/versions/tsc/7.0.2/lib/lib.es5.d.ts')

      assert.same({}, calls)
      assert.same({ 'interface String {}' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.is_false(vim.bo[buf].modifiable)
    end)

    it('fetches from a volume where the app container has it', function()
      stub_docker({ 'export declare function nanoid(): string' })
      node_modules_volume()
      local file = root .. '/node_modules/nanoid/index.d.ts'

      local buf = open(file)

      assert.same(
        { 'docker', 'cp', '-L', app.id .. ':/src/node_modules/nanoid/index.d.ts' },
        vim.list_slice(calls[1], 1, 4)
      )
      -- A volume changes under a fixed image id: not cached.
      assert.equals(0, vim.fn.isdirectory(remote.cache_dir(app)))
      assert.equals(file, vim.api.nvim_buf_get_name(buf))
      assert.same(
        { 'export declare function nanoid(): string' },
        vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      )
      assert.is_true(vim.bo[buf].readonly)
      assert.is_false(vim.bo[buf].modifiable)
    end)

    it('fetches a file right under the mountpoint, though the host has that directory', function()
      -- Case 1 alone would call this an ordinary new file, and a `:w` would
      -- write it into the empty mountpoint.
      stub_docker({ '{}' })
      node_modules_volume()

      local buf = open(root .. '/node_modules/.package-lock.json')

      assert.equals(app.id .. ':/src/node_modules/.package-lock.json', calls[1][4])
      assert.is_false(vim.bo[buf].modifiable)
    end)

    it('sees a mount added after setup: servers attach later', function()
      stub_docker()
      local late = scratch()
      vim.fn.mkdir(late .. '/debug/build', 'p')
      vim.fn.writefile({ 'pub const X: u8 = 1;' }, late .. '/debug/build/out.rs')
      tooling[#tooling + 1] = { source = late, dst = '/opt/rift-target' }

      local buf = open('/opt/rift-target/debug/build/out.rs')
      vim.fn.delete(late, 'rf')

      assert.same({ 'pub const X: u8 = 1;' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    end)

    it('falls through to the other cases when the mount does not have it', function()
      stub_docker()

      local buf = open('/opt/rift/not/there.h')

      -- Case 3 still asks the app container, as it did before.
      assert.equals(app.id .. ':/opt/rift/not/there.h', calls[1][4])
      assert.equals('', vim.bo[buf].buftype)
      assert.is_true(vim.bo[buf].modifiable)
    end)
  end)

  describe('fetch()', function()
    it('caches under the image ID and does not call docker twice', function()
      stub_docker({ 'first' })

      local lines = remote.fetch(cfg, app, SITE)
      assert.same({ 'first' }, lines)
      assert.equals(1, #calls)

      -- the second read is local, even if the container is long gone
      stub_docker()
      calls = {}
      assert.same({ 'first' }, remote.fetch(cfg, app, SITE))
      assert.same({}, calls)
    end)

    it('a second visit to a fetched buffer makes no docker call', function()
      stub_docker({ 'x = 1' })
      open(SITE)
      vim.cmd('silent! %bwipeout!')

      calls = {}
      local buf = open(SITE)

      assert.same({}, calls)
      assert.same({ 'x = 1' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    end)

    it('returns nil when docker cp fails, without notifying', function()
      stub_docker()

      assert.is_nil(remote.fetch(cfg, app, SITE))
      assert.same({}, notifications)
    end)

    it('does not cache a directory copy', function()
      vim.system = function(argv, ...)
        if argv[1] ~= 'docker' then
          return original_system(argv, ...)
        end
        calls[#calls + 1] = argv
        vim.fn.mkdir(argv[#argv], 'p')
        return {
          wait = function()
            return { code = 0, stdout = '', stderr = '' }
          end,
        }
      end

      assert.is_nil(remote.fetch(cfg, app, '/usr/local/lib'))
      assert.equals(0, vim.fn.isdirectory(remote.cache_path(app, '/usr/local/lib')))
    end)

    -- `pip install -U` into a venv on a named volume changes the file
    -- without changing the image id the cache is keyed by.
    describe('under a volume', function()
      local VENV_FILE = '/venv/lib/python3.11/site-packages/x.py'

      before_each(function()
        app.mounts[#app.mounts + 1] =
          { type = 'volume', name = 'proj_venv', destination = '/venv', rw = true }
      end)

      --- Everything left under `downloads/`, where the temp copy goes.
      local function leftovers()
        return vim.fn.globpath(cache .. '/downloads', '*', true, true)
      end

      it('asks docker on every read and caches nothing', function()
        stub_docker({ 'old' })
        assert.same({ 'old' }, remote.fetch(cfg, app, VENV_FILE))

        stub_docker({ 'new' })
        assert.same({ 'new' }, remote.fetch(cfg, app, VENV_FILE))

        assert.equals(2, #calls)
        assert.equals(app.id .. ':' .. VENV_FILE, calls[2][4])
        assert.is_truthy(vim.startswith(calls[2][5], cache .. '/downloads/'))
        assert.equals(0, vim.fn.isdirectory(remote.cache_dir(app)))
        assert.same({}, leftovers())
      end)

      it('removes the temp copy when docker cp fails', function()
        stub_docker()

        assert.is_nil(remote.fetch(cfg, app, VENV_FILE))
        assert.same({}, leftovers())
      end)

      it('removes a directory copy', function()
        vim.system = function(argv, ...)
          if argv[1] ~= 'docker' then
            return original_system(argv, ...)
          end
          calls[#calls + 1] = argv
          vim.fn.mkdir(argv[#argv] .. '/sub', 'p')
          return {
            wait = function()
              return { code = 0, stdout = '', stderr = '' }
            end,
          }
        end

        assert.is_nil(remote.fetch(cfg, app, '/venv/lib'))
        assert.same({}, leftovers())
      end)

      it('still caches a path outside every volume', function()
        stub_docker({ 'first' })
        remote.fetch(cfg, app, SITE)
        remote.fetch(cfg, app, SITE)

        assert.equals(1, #calls)
      end)

      it('does not take a sibling with a common prefix for the volume', function()
        stub_docker({ 'x' })
        remote.fetch(cfg, app, '/venv2/x.py')

        assert.equals(1, vim.fn.filereadable(remote.cache_path(app, '/venv2/x.py')))
      end)
    end)
  end)

  -- Another worktree's container, or this one recreated: the same container
  -- paths, other files behind them.
  describe('a fetched buffer when the bound container changes', function()
    local other

    before_each(function()
      other = vim.tbl_extend('force', app, {
        id = '9b8c7d6e5f40',
        image = 'sha256:' .. string.rep('b', 64),
      })
    end)

    it('is read again from the new container while a window shows it', function()
      stub_docker({ '__version__ = "2.32.3"' })
      local buf = open(SITE)

      stub_docker({ '__version__ = "2.31.0"' })
      remote.setup(cfg, other, host_project)

      assert.is_true(vim.api.nvim_buf_is_valid(buf))
      assert.same({ '__version__ = "2.31.0"' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.same({ container = other.id, path = SITE }, vim.b[buf].rift_remote)
      assert.is_false(vim.bo[buf].modifiable)
    end)

    it('is still guarded against writes once read again', function()
      stub_docker({ 'x = 1' })
      open(SITE)
      remote.setup(cfg, other, host_project)

      pcall(vim.cmd, 'write!')

      assert.equals(1, #notifications)
      assert.is_truthy(notifications[1].msg:find('read-only', 1, true))
    end)

    it('goes when no window shows it, so the next jump fetches it afresh', function()
      stub_docker({ 'x = 1' })
      local buf = open(SITE)
      vim.cmd.enew()

      calls = {}
      remote.setup(cfg, other, host_project)

      assert.is_false(vim.api.nvim_buf_is_valid(buf))
      assert.same({}, calls)
    end)

    it('goes when the new container does not have the file', function()
      stub_docker({ 'x = 1' })
      local buf = open(SITE)

      stub_docker()
      remote.setup(cfg, other, host_project)

      assert.is_false(vim.api.nvim_buf_is_valid(buf))
    end)

    it('stays as it is when the same container is bound again', function()
      stub_docker({ 'x = 1' })
      local buf = open(SITE)

      calls = {}
      remote.setup(cfg, app, host_project)

      assert.is_true(vim.api.nvim_buf_is_valid(buf))
      assert.same({}, calls)
    end)
  end)

  describe('writing', function()
    it('refuses a write and names the container', function()
      stub_docker({ 'x = 1' })
      open(SITE)

      local ok = pcall(vim.cmd, 'write!')

      assert.is_true(ok)
      assert.equals(vim.log.levels.ERROR, notifications[1].level)
      assert.is_truthy(notifications[1].msg:find('read-only', 1, true))
      assert.is_truthy(notifications[1].msg:find('myapp-app-1', 1, true))
    end)

    it('stops a plain :w at readonly before anything is written', function()
      stub_docker({ 'x = 1' })
      open(SITE)

      local ok, err = pcall(vim.cmd, 'write')

      assert.is_false(ok)
      assert.is_truthy(tostring(err):find('E45', 1, true))
    end)

    it('leaves every other buffer writable: BufWriteCmd is per-buffer', function()
      stub_docker()
      local file = host_project .. '/ok.py'
      open(file)
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'x = 1' })

      assert.is_true(pcall(vim.cmd, 'write'))
      assert.same({ 'x = 1' }, vim.fn.readfile(file))
      assert.same({}, notifications)
    end)
  end)
end)
