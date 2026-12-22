--- End-to-end for clangd: the `release_dir` kind delivering a server that
--- cannot be separated from its bundled headers, the background index kept
--- out of the project, and the refusal on an image whose libc cannot run it.
---
--- Both fixture containers are **linux/amd64**, the image rift's advice puts
--- an Apple Silicon developer on. What serves them depends on the engine
--- (RIFT-11): on x86_64, clangd/clangd's zip, which refuses the musl image;
--- on arm64, LLVM's arm64 clangd through rift's runtime (option D), which
--- serves both. An arm64 engine also gets an arm64 copy of the glibc fixture
--- (option A), when setup.sh started one.
---
--- Requires `tests/integration/setup.sh` to have run. Skipped unless
--- `RIFT_INTEGRATION` is set; `make test-integration` sets it.
local config = require('rift.config')

local CONTAINER = os.getenv('RIFT_IT_C_CONTAINER') or 'rift-it-c-app'
local MUSL_CONTAINER = os.getenv('RIFT_IT_C_MUSL_CONTAINER') or 'rift-it-c-musl'

--- A 109 MB release on a cold cache, then clangd parsing the preamble --
--- under emulation on an arm64 host, both are slow.
local TIMEOUT = 600000

local enabled = os.getenv('RIFT_INTEGRATION')
if not enabled or enabled == '' then
  describe('rift integration (c)', function()
    pending('set RIFT_INTEGRATION=1 and run tests/integration/setup.sh first', function() end)
  end)
  return
end

--- The engine's own CPU, which decides the delivery (RIFT-11).
local NATIVE_ARM64 = vim.trim(
  vim.system({ 'docker', 'version', '--format', '{{.Server.Arch}}' }, { text = true }):wait().stdout
    or ''
) == 'arm64'

--- Where clangd's package is in the tooling container, and the host side of
--- that mount: `/opt/rift/clangd` from the zip, `/opt/rift-llvm` on arm64.
local PACKAGE = NATIVE_ARM64 and '/opt/rift-llvm' or '/opt/rift/clangd'

--- The read-only mount the package is under: its own on arm64, rift's
--- binaries folder from the zip. clangd reports its headers by their real
--- path, so on x86_64 that is `/opt/rift/versions/…`, not the link.
local MOUNT = NATIVE_ARM64 and '/opt/rift-llvm' or '/opt/rift'

---@param cmd string[]
---@return string? host the host side of `MOUNT`
local function mount_source(cmd)
  local source
  for _, a in ipairs(cmd) do
    source = a:match('^(.*):' .. vim.pesc(MOUNT) .. ':ro$') or source
  end
  return source
end

---@param cmd string[]
---@return string? host the package's folder on the host
local function package_dir(cmd)
  local source = mount_source(cmd)
  return source and (source .. PACKAGE:sub(#MOUNT + 1)) or nil
end

local ARM64_CONTAINER = os.getenv('RIFT_IT_C_ARM64_CONTAINER') or 'rift-it-c-arm64'

---@param cmd string[]
---@param dst string
---@return string? host the source of the read-only bind at `dst`
local function bind_source(cmd, dst)
  local found
  for _, a in ipairs(cmd) do
    found = a:match('^(.*):' .. vim.pesc(dst) .. ':ro$') or found
  end
  return found
end

---@param ms integer
local function breathe(ms)
  vim.wait(ms, function()
    return false
  end)
end

---@param ... string
local function sh(...)
  local result = vim.system({ ... }, { text = true }):wait()
  return vim.trim(result.stdout or ''), result.code
end

---@param what string
---@param fn fun(): boolean
---@param timeout integer? milliseconds, default `TIMEOUT`
local function wait_for(what, fn, timeout)
  timeout = timeout or TIMEOUT
  local deadline = vim.uv.now() + timeout
  repeat
    if fn() then
      return
    end
    breathe(500)
  until vim.uv.now() > deadline
  error(string.format('timed out after %ds waiting for %s', timeout / 1000, what), 2)
end

--- What the server itself said, from Neovim's LSP log.
---
--- clangd's default `info` level names the things worth knowing here: whether
--- it loaded the compilation database, how many commands it enqueued for
--- indexing, and what it indexed or failed to compile. Without this a timeout
--- says only that nothing appeared, which is the least useful half of it.
---
--- Matched on `"stderr"` alone, **not** on the server's name. Neovim logs the
--- entry as `"rpc" <cmd[1]> "stderr"`, and for anything rift starts `cmd[1]`
--- is `docker` -- so filtering by `"clangd"` matches nothing and looks exactly
--- like a silent server. Only clangd runs in this suite, so every stderr line
--- in the log is its own.
---@param limit integer how many of the most recent lines to keep
---@return string
local function clangd_said(limit)
  local path = vim.lsp.log.get_filename()
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or type(lines) ~= 'table' then
    return '  (no readable LSP log at ' .. tostring(path) .. ')'
  end

  local kept = {}
  for _, line in ipairs(lines) do
    if line:find('"stderr"', 1, true) then
      kept[#kept + 1] = '    ' .. line:sub(1, 1500)
    end
  end
  if #kept == 0 then
    return string.format('  (no stderr in %s, which holds %d lines)', path, #lines)
  end
  return table.concat(vim.list_slice(kept, math.max(1, #kept - limit + 1)), '\n')
end

---@return string
local function fixture_dir()
  local this = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p')
  return vim.fs.dirname(this) .. '/cfixture'
end

local FIXTURE = fixture_dir()
local MAIN = FIXTURE .. '/main.c'
local BUILD = FIXTURE .. '/build'

---@return string[] names
local function tooling_containers()
  local stdout = sh(
    'docker',
    'ps',
    '--filter',
    'label=rift.project=' .. FIXTURE,
    '--filter',
    'label=rift.session=' .. require('rift.run').session_label(),
    '--format',
    '{{.Names}}'
  )
  return vim.split(stdout, '\n', { plain = true, trimempty = true })
end

---@return table? client
local function clangd()
  return vim.lsp.get_clients({ name = 'clangd' })[1]
end

--- Capture what rift reports instead of letting it render: a multi-line
--- error at ERROR level puts headless Neovim on the hit-enter prompt.
---@param fn fun()
---@return string[] errors
local function capturing_errors(fn)
  local log = require('rift.log')
  local original = log.error
  local errors = {}
  log.error = function(msg)
    errors[#errors + 1] = msg
  end
  local ok, err = pcall(fn)
  -- Commands run in the background: the errors arrive once rift is done.
  vim.wait(600000, function()
    return not require('rift.session').busy()
  end, 50)
  log.error = original
  if not ok then
    error(err, 0)
  end
  return errors
end

for _, name in ipairs({ CONTAINER, MUSL_CONTAINER }) do
  local running = sh('docker', 'ps', '--filter', 'name=^' .. name .. '$', '--format', '{{.Names}}')
  if running ~= name then
    describe('rift integration (c)', function()
      it('needs the fixture containers', function()
        error(string.format('`%s` is not running -- run tests/integration/setup.sh first', name), 0)
      end)
    end)
    return
  end
end

describe('rift integration (c, clangd)', function()
  local main_buf
  local prepared = false

  -- The app container mounts the project at `/src` (see setup.sh). A
  -- compilation database generated inside the image -- the realistic case for
  -- a project whose toolchain lives only in the container -- therefore names
  -- `/src/...`, not the host path clangd is rooted at. That mismatch is what
  -- task 22 is about: without `--path-mappings`, clangd reports everything it
  -- reads from the database under `/src`.
  local APP_DEST = '/src'

  -- Per-file `-D`: main.c's entry defines RIFT_MAIN, util.c's RIFT_UTIL, and
  -- main.c #errors unless it sees its own. A clangd that read no database at
  -- all reports that #error, so the flags assertion below catches it.
  local DEFINE = { ['main.c'] = 'RIFT_MAIN', ['util.c'] = 'RIFT_UTIL' }

  --- Write the compilation database naming the container's paths, into
  --- `build/` as CMake does. clangd keeps its index beside the database, so
  --- this is also what proves the index mount follows it there.
  ---
  --- It cannot be committed: the host paths the mapping resolves to are
  --- absolute and differ between a laptop and a CI runner. Real projects
  --- regenerate it for the same reason.
  local function write_compile_commands()
    local entries = {}
    for _, file in ipairs({ 'main.c', 'util.c' }) do
      entries[#entries + 1] = {
        directory = APP_DEST,
        command = 'cc -std=c11 -D' .. DEFINE[file] .. ' -c ' .. file,
        file = APP_DEST .. '/' .. file,
      }
    end
    -- One left at the root by an older checkout would be found first.
    vim.fn.delete(FIXTURE .. '/compile_commands.json')
    vim.fn.mkdir(BUILD, 'p')
    vim.fn.writefile({ vim.json.encode(entries) }, BUILD .. '/compile_commands.json')
  end

  local function prepare()
    if prepared then
      return
    end
    prepared = true

    write_compile_commands()
    assert.is_true(config.save(FIXTURE, { version = 1 }), 'could not write the fixture .rift.json')

    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')

    vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
    main_buf = vim.api.nvim_get_current_buf()

    assert.equals('c', vim.bo[main_buf].filetype)
    assert.equals(FIXTURE, config.root(), 'the fixture must be its own project root')
  end

  local function ensure_attached()
    prepare()
    if clangd() then
      return
    end

    if (config.load(FIXTURE).container or {}).name then
      vim.cmd('RiftConnect')
    else
      vim.cmd('RiftInit ' .. CONTAINER)
    end

    wait_for('the clangd client to attach', function()
      return clangd() ~= nil
    end)
  end

  before_each(prepare)

  it('delivers the package directory, headers and all, and attaches', function()
    ensure_attached()

    local c = clangd()
    assert.is_truthy(c, 'clangd did not attach')
    assert.is_true(vim.lsp.buf_is_attached(main_buf, c.id), 'clangd is not on the buffer')
    assert.equals('docker', c.config.cmd[1], 'clangd is not running through docker')
    assert.is_true(
      vim.tbl_contains(c.config.cmd, PACKAGE .. '/bin/clangd'),
      'clangd is not entered from its package directory: ' .. vim.inspect(c.config.cmd)
    )

    local package = assert(package_dir(c.config.cmd), 'no ' .. MOUNT .. ' mount')
    assert.equals(1, vim.fn.executable(package .. '/bin/clangd'))

    -- The reason this is a directory kind at all: clangd resolves its
    -- builtin headers relative to itself and fails on the first #include
    -- without them.
    local builtins = vim.fn.glob(package .. '/lib/clang/*/include/stddef.h', false, true)
    assert.is_true(#builtins > 0, 'the bundled headers did not come with the binary')

    -- On an arm64 engine it runs through rift's runtime loader (option D),
    -- with the headers named explicitly: the running program is the loader.
    if NATIVE_ARM64 then
      local entry = c.config.cmd[vim.fn.index(c.config.cmd, '--entrypoint') + 2]
      assert.equals('/opt/rift-rt/ld-linux-aarch64.so.1', entry)
      local rt = assert(bind_source(c.config.cmd, '/opt/rift-rt'), 'no /opt/rift-rt mount')
      assert.equals(1, vim.fn.filereadable(rt .. '/ld-linux-aarch64.so.1'))
      assert.is_true(vim.tbl_contains(c.config.cmd, '--query-driver=/**'))
    end
  end)

  it('takes its flags from the compilation database, and reports the planted error', function()
    ensure_attached()

    wait_for('diagnostics to arrive', function()
      return #vim.diagnostic.get(main_buf) > 0
    end)
    breathe(2000)

    local messages = vim.tbl_map(function(d)
      return d.message
    end, vim.diagnostic.get(main_buf))

    -- The database was actually loaded. The planted error alone does not show
    -- this: measured 2026-09-12, clangd reports it from inferred flags with no
    -- database at all. What it cannot invent is the `-D`, so with no database
    -- main.c sees neither RIFT_MAIN nor RIFT_UTIL and its `#error` guard fires
    -- and lands here.
    local guard = vim.tbl_filter(function(m)
      return m:match('rift: clangd') ~= nil
    end, messages)
    assert.equals(0, #guard, 'clangd did not load the compilation database: ' .. vim.inspect(guard))

    local planted = vim.tbl_filter(function(m)
      return m:match('[Ii]ncompatible pointer to integer conversion') ~= nil
    end, messages)
    assert.is_true(#planted > 0, 'expected the planted error, got: ' .. vim.inspect(messages))

    -- A missing `stdio.h` would mean the bundled headers or the image's
    -- system headers are not reachable -- the whole point of running next to
    -- the container.
    local unresolved = vim.tbl_filter(function(m)
      return m:match("'stdio.h' file not found") or m:match("'util.h' file not found")
    end, messages)
    assert.equals(0, #unresolved, 'headers did not resolve: ' .. vim.inspect(unresolved))
  end)

  it('navigates to the host file for a container-rooted database', function()
    ensure_attached()

    -- `add` is defined in util.c, which the database names under `/src`. That
    -- path exists only inside the tooling container (the app's mount, cloned
    -- through --volumes-from), so without `--path-mappings` clangd answers
    -- `gd` with `/src/util.c` and the shim opens a read-only fetched copy
    -- instead of the file the developer edits. The fix maps `/src` back to the
    -- host path, so the definition is the real project file.
    local position
    for i, line in ipairs(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false)) do
      local col = line:find('add(', 1, true)
      if col then
        position = { line = i - 1, character = col } -- inside `add`
        break
      end
    end
    assert.is_truthy(position, '`add` is not called in the fixture')

    local location
    wait_for('a definition for add', function()
      local responses = vim.lsp.buf_request_sync(main_buf, 'textDocument/definition', {
        textDocument = { uri = vim.uri_from_bufnr(main_buf) },
        position = position,
      }, 20000)
      for _, r in pairs(responses or {}) do
        local result = r.result
        if result and not vim.tbl_isempty(result) then
          location = vim.islist(result) and result[1] or result
          return true
        end
      end
      return false
    end)

    -- The definition is the host `util.c`, not `/src/util.c`.
    local uri = location.uri or location.targetUri
    assert.equals(
      FIXTURE .. '/util.c',
      vim.uri_to_fname(uri),
      'clangd reported a container path for a project file: ' .. uri
    )

    vim.lsp.util.show_document(location, 'utf-8', { focus = true })
    local target = vim.api.nvim_get_current_buf()
    assert.equals(FIXTURE .. '/util.c', vim.api.nvim_buf_get_name(target))

    -- The developer's own file, opened to edit -- not a read-only fetch. This
    -- is what fails when `gd` lands on `/src/util.c` and the shim renders it.
    assert.is_false(vim.bo[target].readonly, 'the definition opened read-only')
    assert.is_true(vim.bo[target].modifiable, 'the definition is not modifiable')

    vim.api.nvim_set_current_buf(main_buf)
  end)

  it('opens an image-only header read-only through the shim', function()
    ensure_attached()

    local position
    for i, line in ipairs(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false)) do
      local col = line:find('riftdep_answer()', 1, true)
      if col then
        position = { line = i - 1, character = col + 1 }
        break
      end
    end
    assert.is_truthy(position, '`riftdep_answer` is not in the fixture')

    local location
    wait_for('a definition for riftdep_answer', function()
      local responses = vim.lsp.buf_request_sync(main_buf, 'textDocument/definition', {
        textDocument = { uri = vim.uri_from_bufnr(main_buf) },
        position = position,
      }, 20000)
      for _, r in pairs(responses or {}) do
        local result = r.result
        if result and not vim.tbl_isempty(result) then
          location = vim.islist(result) and result[1] or result
          return true
        end
      end
      return false
    end)

    local uri = location.uri or location.targetUri
    -- Baked into the image and absent from the host on every platform, which
    -- is what makes this the out-of-mount case. A system header would not be:
    -- `/usr/include/stdio.h` exists on a Linux host, so `BufNewFile` never
    -- fires and Neovim opens the host's own copy instead of fetching.
    assert.is_truthy(uri:match('riftdep%.h$'), 'expected the image-only header, got ' .. uri)
    assert.equals(
      0,
      vim.fn.filereadable(vim.uri_to_fname(uri)),
      'this path exists on the host, so the shim never ran: ' .. uri
    )

    vim.lsp.util.show_document(location, 'utf-8', { focus = true })
    local header = vim.api.nvim_get_current_buf()

    assert.equals(vim.uri_to_fname(uri), vim.api.nvim_buf_get_name(header))
    assert.is_true(vim.bo[header].readonly, 'the fetched buffer is writable')
    assert.is_false(vim.bo[header].modifiable, 'the fetched buffer is modifiable')
    assert.is_true(vim.api.nvim_buf_line_count(header) > 1, 'the fetched buffer is empty')

    vim.api.nvim_set_current_buf(main_buf)
  end)

  -- `/etc/os-release` is in the image, and `/etc` is on every host: this is
  -- the case where the shim used to see an existing directory and treat the
  -- path as a new local file. On macOS the host has no such file and Neovim
  -- opened an empty, writable buffer; on Linux it has one, so Neovim read the
  -- host's copy and `BufNewFile` never fired. Either way the path came from
  -- rift's server and is the container's. A rift fixture cannot hold a file
  -- that depends on the image's `/etc`, so the include is written here.
  local probe = FIXTURE .. '/os_release_probe.c'
  after_each(function()
    -- A failed assertion skips the end of the test, and the file is not
    -- the project's to leave behind.
    vim.cmd('silent! bwipeout! ' .. vim.fn.fnameescape(probe))
    vim.fn.delete(probe)
  end)

  it("opens a path under a directory the host has from the container, not the host's", function()
    ensure_attached()

    vim.fn.writefile({ '#include "/etc/os-release"' }, probe)

    vim.cmd('edit ' .. vim.fn.fnameescape(probe))
    local probe_buf = vim.api.nvim_get_current_buf()
    wait_for('clangd to attach to the probe', function()
      local c = clangd()
      return c ~= nil and vim.lsp.buf_is_attached(probe_buf, c.id)
    end)

    local location
    wait_for('a definition for the include', function()
      local responses = vim.lsp.buf_request_sync(probe_buf, 'textDocument/definition', {
        textDocument = { uri = vim.uri_from_bufnr(probe_buf) },
        position = { line = 0, character = 14 },
      }, 20000)
      for _, r in pairs(responses or {}) do
        local result = r.result
        if result and not vim.tbl_isempty(result) then
          location = vim.islist(result) and result[1] or result
          return true
        end
      end
      return false
    end)

    local uri = location.uri or location.targetUri
    assert.equals('/etc/os-release', vim.uri_to_fname(uri))

    vim.lsp.util.show_document(location, 'utf-8', { focus = true })
    local shown = vim.api.nvim_get_current_buf()

    assert.is_truthy(vim.b[shown].rift_remote, 'the path was not fetched from the container')
    assert.is_false(vim.bo[shown].modifiable, 'the fetched buffer is modifiable')
    assert.is_true(vim.bo[shown].readonly, 'the fetched buffer is writable')
    assert.is_true(vim.api.nvim_buf_line_count(shown) > 1, 'the fetched buffer is empty')

    vim.api.nvim_set_current_buf(main_buf)
    vim.cmd('silent! bwipeout! ' .. shown)
  end)

  it("opens a builtin header from rift's own mount read-only", function()
    ensure_attached()

    local position
    for i, line in ipairs(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false)) do
      local col = line:find('size_t width', 1, true)
      if col then
        position = { line = i - 1, character = col + 1 }
        break
      end
    end
    assert.is_truthy(position, '`size_t` is not in the fixture')

    local location
    wait_for('a definition for size_t', function()
      local responses = vim.lsp.buf_request_sync(main_buf, 'textDocument/definition', {
        textDocument = { uri = vim.uri_from_bufnr(main_buf) },
        position = position,
      }, 20000)
      for _, r in pairs(responses or {}) do
        local result = r.result
        if result and not vim.tbl_isempty(result) then
          location = vim.islist(result) and result[1] or result
          return true
        end
      end
      return false
    end)

    -- Not in the app container either: it is part of the clangd package
    -- rift mounts, so `docker cp` from the app has nothing to give.
    local file = vim.uri_to_fname(location.uri or location.targetUri)
    assert.is_truthy(vim.startswith(file, MOUNT .. '/'), 'expected a builtin header, got ' .. file)

    local host_copy = assert(mount_source(clangd().config.cmd)) .. file:sub(#MOUNT + 1)

    vim.lsp.util.show_document(location, 'utf-8', { focus = true })
    local header = vim.api.nvim_get_current_buf()

    assert.equals(file, vim.api.nvim_buf_get_name(header))
    assert.is_true(vim.bo[header].readonly, 'the header buffer is writable')
    assert.is_false(vim.bo[header].modifiable, 'the header buffer is modifiable')
    assert.same(vim.fn.readfile(host_copy), vim.api.nvim_buf_get_lines(header, 0, -1, false))

    vim.api.nvim_set_current_buf(main_buf)
  end)

  it("indexes into rift's cache, leaving the project empty", function()
    ensure_attached()

    -- Beside the database in `build/`, where clangd writes it -- not the
    -- project root's `.cache/clangd`.
    local index = require('rift.languages.c').index_dir(FIXTURE)
    local mount = index .. ':' .. BUILD .. '/.cache/clangd'

    -- 1. rift redirects the index out of the project...
    assert.is_nil(index:match('^' .. vim.pesc(FIXTURE)), 'the index directory is in the project')
    assert.is_true(
      vim.tbl_contains(clangd().config.cmd, mount),
      'the index mount is not in the argv: ' .. vim.inspect(clangd().config.cmd)
    )

    -- 2. ...and clangd really writes through it. Its own storage directory
    -- appearing on the host side of the mount is the proof: clangd creates
    -- `<build>/.cache/clangd/index` only once it has a project to persist,
    -- and that path is the mount, so the bytes land in rift's cache.
    local ok, err = pcall(wait_for, 'clangd to open its index storage', function()
      assert(clangd(), 'the clangd client exited while waiting')
      return vim.fn.isdirectory(index .. '/index') == 1
    end, 120000)
    assert.is_true(
      ok,
      string.format(
        '%s\n  in %s: %s\n  clangd said:\n%s',
        tostring(err),
        index,
        vim.inspect(vim.fn.glob(index .. '/**/*', false, true)),
        clangd_said(25)
      )
    )

    -- 3. ...and nothing lands in the project. Docker created
    -- `build/.cache/clangd` as the mountpoint; it must stay empty, and so must
    -- the root's, where an index used to be looked for.
    assert.same({}, vim.fn.glob(BUILD .. '/.cache/clangd/*', false, true))
    assert.same({}, vim.fn.glob(FIXTURE .. '/.cache/clangd/*', false, true))

    -- 4. ...and the shards are the developer's to read and delete. rift
    -- creates clangd's storage directory itself; when clangd created it, as
    -- root with mode 0750, a native Linux engine (this runner) left shards
    -- the developer could not even list, which looked like clangd saving
    -- nothing (RIFT-3, 2026-12-22). The fixture writes ~30 within a second.
    local storage = index .. '/index'
    assert.equals(
      vim.uv.getuid(),
      assert(vim.uv.fs_stat(storage)).uid,
      "clangd's storage directory is not the developer's"
    )
    local shards_ok, shards_err = pcall(
      wait_for,
      'clangd to save a shard the developer can read',
      function()
        assert(clangd(), 'the clangd client exited while waiting')
        return #vim.fn.glob(storage .. '/*.idx', false, true) > 0
      end,
      60000
    )
    assert.is_true(
      shards_ok,
      string.format('%s\n  clangd said:\n%s', tostring(shards_err), clangd_said(25))
    )
  end)

  it('takes the tooling container down on :RiftDisconnect', function()
    ensure_attached()

    local log = require('rift.log')
    local original = log.warn
    local warnings = {}
    log.warn = function(msg)
      warnings[#warnings + 1] = msg
    end

    local ok, err = pcall(vim.cmd, 'RiftDisconnect')
    -- The command runs in the background; its warnings arrive once it is done.
    wait_for('the disconnect to finish', function()
      return not require('rift.session').busy()
    end)
    log.warn = original
    assert.is_true(ok, tostring(err))

    local outlived = vim.tbl_filter(function(m)
      return m:match('outlived its client') ~= nil
    end, warnings)
    assert.same({}, outlived)
    assert.same({}, tooling_containers())
  end)
end)

describe('rift integration (c, musl image)', function()
  before_each(function()
    require('rift.lsp').detach('clangd')
    require('rift.lsp').forget()
    require('rift.adapters.lsp').forget()
    assert.is_true(config.save(FIXTURE, { version = 1 }))

    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')

    -- The fixture buffer has to stay current: `config.root()` walks up from
    -- it, and with no buffer open it finds rift's own checkout instead --
    -- which has no C sources, so clangd would never be considered and the
    -- refusal this asserts would never be reached.
    vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
    assert.equals(FIXTURE, config.root(), 'the fixture must be its own project root')
  end)

  -- On an arm64 engine option D serves a musl image: clangd's C library is
  -- rift's runtime, and the image only lends its compiler and headers.
  if NATIVE_ARM64 then
    it('serves it through rift runtime on an arm64 engine', function()
      local errors = capturing_errors(function()
        vim.cmd('RiftInit ' .. MUSL_CONTAINER)
      end)
      assert.same({}, errors)
      wait_for('the clangd client to attach', function()
        return clangd() ~= nil
      end)
      local entry = clangd().config.cmd[vim.fn.index(clangd().config.cmd, '--entrypoint') + 2]
      assert.equals('/opt/rift-rt/ld-linux-aarch64.so.1', entry)
    end)
    return
  end

  it('refuses, naming the libc and what to do instead', function()
    local errors = capturing_errors(function()
      vim.cmd('RiftInit ' .. MUSL_CONTAINER)
    end)

    assert.is_true(#errors > 0, 'rift installed clangd for a musl image')

    local refusal
    for _, msg in ipairs(errors) do
      if msg:match('glibc') then
        refusal = msg
      end
    end
    assert.is_truthy(refusal, 'no refusal reported, got: ' .. vim.inspect(errors))
    assert.is_truthy(refusal:match('Alpine'), refusal)

    -- The image has `cc`, so this is the libc refusal and not the `requires`
    -- preflight firing first for a different reason.
    assert.is_nil(refusal:match('runtime%-only build stage'), refusal)
  end)

  it('starts no container for a server it refused', function()
    capturing_errors(function()
      vim.cmd('RiftInit ' .. MUSL_CONTAINER)
    end)
    assert.same({}, tooling_containers())
  end)
end)

-- Option A: an arm64 copy of the glibc fixture, natively. Only on an arm64
-- engine, and only when setup.sh started it.
local arm64_running = sh(
  'docker',
  'ps',
  '--filter',
  'name=^' .. ARM64_CONTAINER .. '$',
  '--format',
  '{{.Names}}'
) == ARM64_CONTAINER
if NATIVE_ARM64 and arm64_running then
  describe('rift integration (c, arm64 image, option A)', function()
    it('serves an arm64 image natively, with the planted error from the database', function()
      require('rift.lsp').detach('clangd')
      require('rift.lsp').forget()
      require('rift.adapters.lsp').forget()
      assert.is_true(config.save(FIXTURE, { version = 1 }))
      vim.cmd('filetype on')
      vim.cmd('runtime plugin/rift.lua')
      vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
      local buf = vim.api.nvim_get_current_buf()

      local errors = capturing_errors(function()
        vim.cmd('RiftInit ' .. ARM64_CONTAINER)
      end)
      assert.same({}, errors)
      wait_for('the clangd client to attach', function()
        return clangd() ~= nil
      end)
      local cmd = clangd().config.cmd
      assert.equals(
        '/opt/rift-rt/ld-linux-aarch64.so.1',
        cmd[vim.fn.index(cmd, '--entrypoint') + 2]
      )

      wait_for('diagnostics to arrive', function()
        return #vim.diagnostic.get(buf) > 0
      end)
      local messages = vim.tbl_map(function(d)
        return d.message
      end, vim.diagnostic.get(buf))
      local planted = vim.tbl_filter(function(m)
        return m:match('[Ii]ncompatible pointer to integer conversion') ~= nil
      end, messages)
      assert.is_true(#planted > 0, 'expected the planted error, got: ' .. vim.inspect(messages))
      local unresolved = vim.tbl_filter(function(m)
        return m:match('file not found') ~= nil
      end, messages)
      assert.same({}, unresolved)
    end)
  end)
end
