--- End-to-end for rust-analyzer: a `.gz` release asset delivered to the host
--- cache, a crate graph resolved through the image's own cargo, `gd` into a
--- registry source that exists nowhere on the host, std resolved from rift's
--- copy of the toolchain's source, and the build directory staying out of the
--- developer's project.
---
--- Requires `tests/integration/setup.sh` to have run. Skipped unless
--- `RIFT_INTEGRATION` is set; `make test-integration` sets it.
local config = require('rift.config')

local CONTAINER = os.getenv('RIFT_IT_RUST_CONTAINER') or 'rift-it-rust-app'

--- rust-analyzer downloads in one shot, but then loads the crate graph with
--- `cargo metadata` and compiles the dependency for flycheck, all of it cold
--- on a fresh build directory.
local TIMEOUT = 600000

local enabled = os.getenv('RIFT_INTEGRATION')
if not enabled or enabled == '' then
  describe('rift integration (rust)', function()
    pending('set RIFT_INTEGRATION=1 and run tests/integration/setup.sh first', function() end)
  end)
  return
end

---@param ms integer
local function breathe(ms)
  vim.wait(ms, function()
    return false
  end)
end

---@param ... string
---@return string stdout
---@return integer code
local function sh(...)
  local result = vim.system({ ... }, { text = true }):wait()
  return vim.trim(result.stdout or ''), result.code
end

---@param what string
---@param fn fun(): boolean
local function wait_for(what, fn)
  local deadline = vim.uv.now() + TIMEOUT
  repeat
    if fn() then
      return
    end
    breathe(500)
  until vim.uv.now() > deadline
  error(string.format('timed out after %ds waiting for %s', TIMEOUT / 1000, what), 2)
end

---@return string
local function fixture_dir()
  local this = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p')
  return vim.fs.dirname(this) .. '/rustfixture'
end

local FIXTURE = fixture_dir()
local MAIN = FIXTURE .. '/src/main.rs'

--- Scoped by session as well as project, so a container left behind by
--- another run cannot decide this suite's assertions.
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
local function server()
  return vim.lsp.get_clients({ name = 'rust_analyzer' })[1]
end

local running =
  sh('docker', 'ps', '--filter', 'name=^' .. CONTAINER .. '$', '--format', '{{.Names}}')
if running ~= CONTAINER then
  describe('rift integration (rust)', function()
    it('needs the fixture container', function()
      error(
        string.format('`%s` is not running -- run tests/integration/setup.sh first', CONTAINER),
        0
      )
    end)
  end)
  return
end

describe('rift integration (rust, rust-analyzer)', function()
  local main_buf
  local prepared = false

  --- The pre-`:RiftInit` state: an otherwise empty `.rift.json`, which
  --- doubles as the root marker since the fixture has no `.git` of its own
  --- and would otherwise resolve to rift's checkout.
  local function prepare()
    if prepared then
      return
    end
    prepared = true

    assert.is_true(config.save(FIXTURE, { version = 1 }), 'could not write the fixture .rift.json')
    -- The host folders first; the last tests move to Docker volumes. A
    -- volume an earlier run left would otherwise decide the tests above.
    require('rift').options.volumes = false

    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')

    vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
    main_buf = vim.api.nvim_get_current_buf()

    assert.equals('rust', vim.bo[main_buf].filetype)
    assert.equals(FIXTURE, config.root(), 'the fixture must be its own project root')
  end

  local function ensure_attached()
    prepare()
    if server() then
      return
    end

    if (config.load(FIXTURE).container or {}).name then
      vim.cmd('RiftConnect')
    else
      vim.cmd('RiftInit ' .. CONTAINER)
    end

    wait_for('the rust_analyzer client to attach', function()
      return server() ~= nil
    end)
  end

  before_each(prepare)

  it('downloads the gzipped release into the host cache and attaches it', function()
    ensure_attached()

    local c = server()
    assert.is_truthy(c, 'rust_analyzer did not attach')
    assert.is_true(vim.lsp.buf_is_attached(main_buf, c.id), 'rust_analyzer is not on the buffer')
    assert.equals('docker', c.config.cmd[1], 'rust_analyzer is not running through docker')
    -- `rust:1-slim` is Debian: the glibc build's own link, which a project
    -- on musl never moves.
    assert.is_true(
      vim.tbl_contains(c.config.cmd, '/opt/rift/rust-analyzer-gnu'),
      'rust_analyzer is not entered from the glibc link on the read-only mount'
    )

    -- The asset is a bare `.gz`, not a tarball: what proves the delivery
    -- kind unpacked it correctly is an executable file at the mount path the
    -- argv actually points at.
    local bin_mount
    for _, a in ipairs(c.config.cmd) do
      bin_mount = a:match('^(.*):/opt/rift:ro$') or bin_mount
    end
    assert.is_truthy(bin_mount, 'no /opt/rift mount in the argv')
    assert.equals(
      1,
      vim.fn.executable(bin_mount .. '/rust-analyzer-gnu'),
      'rust-analyzer is not executable in the host cache at ' .. tostring(bin_mount)
    )
  end)

  it("builds into rift's cache, never into the project", function()
    ensure_attached()

    local suffix = ':' .. require('rift.languages.rust').TARGET_DIR
    local target
    for _, a in ipairs(server().config.cmd) do
      if vim.endswith(a, suffix) then
        target = a:sub(1, #a - #suffix)
      end
    end
    assert.is_truthy(target, 'no build directory mounted into the tooling container')
    assert.is_nil(target:match('^' .. vim.pesc(FIXTURE)), 'the build directory is in the project')

    -- rust-analyzer runs `cargo check` for diagnostics and `cargo metadata`
    -- for the crate graph; both write. Wait until something has landed, then
    -- assert it landed in rift's cache and not beside the source.
    wait_for('cargo to write into the build directory', function()
      return #vim.fn.glob(target .. '/*', false, true) > 0
    end)
    assert.equals(
      0,
      vim.fn.isdirectory(FIXTURE .. '/target'),
      'rust-analyzer built into the project'
    )
  end)

  it('reports the planted error and resolves the image-only dependency', function()
    ensure_attached()

    -- Nudge flycheck: rust-analyzer's own inference reports the mismatch, and
    -- a save makes `cargo check` report it too, so whichever arrives first
    -- satisfies this.
    vim.api.nvim_buf_call(main_buf, function()
      vim.cmd('silent write!')
    end)

    wait_for('diagnostics to arrive', function()
      return #vim.diagnostic.get(main_buf) > 0
    end)
    breathe(3000)

    local messages = vim.tbl_map(function(d)
      return d.message
    end, vim.diagnostic.get(main_buf))

    local planted = vim.tbl_filter(function(m)
      return m:match('u32') ~= nil and m:lower():match('mismatch') ~= nil
    end, messages)
    assert.is_true(#planted > 0, 'expected the planted type error, got: ' .. vim.inspect(messages))

    -- `itoa` is in the image's cargo registry and nowhere on the host: an
    -- unresolved import means the server is not running next to it.
    local unresolved = vim.tbl_filter(function(m)
      return m:match('unresolved') or m:match("can't find crate")
    end, messages)
    assert.equals(0, #unresolved, 'the dependency did not resolve: ' .. vim.inspect(unresolved))
  end)

  it('opens a registry source read-only through the shim', function()
    ensure_attached()

    local position
    for i, line in ipairs(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false)) do
      local col = line:find('Buffer::new()', 1, true)
      if col then
        position = { line = i - 1, character = col + 1 }
        break
      end
    end
    assert.is_truthy(position, '`Buffer::new()` is not in the fixture')

    local location
    wait_for('a definition for itoa::Buffer', function()
      local responses = vim.lsp.buf_request_sync(main_buf, 'textDocument/definition', {
        textDocument = { uri = vim.uri_from_bufnr(main_buf) },
        position = position,
      }, 20000)
      for _, response in pairs(responses or {}) do
        local result = response.result
        if result and not vim.tbl_isempty(result) then
          location = vim.islist(result) and result[1] or result
          return true
        end
      end
      return false
    end)

    local uri = location.uri or location.targetUri
    -- The registry lives in the image's layers, so the URI is a container
    -- path with no host counterpart -- exactly the out-of-mount case.
    assert.is_truthy(uri:match('/registry/src/'), 'expected a registry URI, got ' .. uri)

    vim.lsp.util.show_document(location, 'utf-8', { focus = true })
    local dep = vim.api.nvim_get_current_buf()

    assert.equals(vim.uri_to_fname(uri), vim.api.nvim_buf_get_name(dep))
    assert.is_true(vim.bo[dep].readonly, 'the fetched buffer is writable')
    assert.is_false(vim.bo[dep].modifiable, 'the fetched buffer is modifiable')
    assert.is_true(vim.api.nvim_buf_line_count(dep) > 1, 'the fetched buffer is empty')
    assert.equals('rust', vim.bo[dep].filetype)

    vim.api.nvim_set_current_buf(main_buf)
  end)

  -- Docker reads the env file when the container starts, not when rift
  -- builds the argv. A restart Neovim does on its own runs the argv rift
  -- registered, so anything that wrote the file in between -- a
  -- `:RiftConnect`, another server, a probe -- would decide the server's
  -- environment. The build-directory test checks straight after the first
  -- attach, the one moment that was always right.
  --
  -- Last but one: a server that lost the variable is taken down below, and
  -- the tests that read diagnostics expect the long-running one.
  it("resolves std from rift's copy of the toolchain's source", function()
    ensure_attached()

    local position
    for i, line in ipairs(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false)) do
      local col = line:find('println!', 1, true)
      if col then
        position = { line = i - 1, character = col + 1 }
        break
      end
    end
    assert.is_truthy(position, '`println!` is not in the fixture')

    local location
    wait_for('a definition for println!', function()
      local responses = vim.lsp.buf_request_sync(main_buf, 'textDocument/definition', {
        textDocument = { uri = vim.uri_from_bufnr(main_buf) },
        position = position,
      }, 20000)
      for _, response in pairs(responses or {}) do
        local result = response.result
        if result and not vim.tbl_isempty(result) then
          location = vim.islist(result) and result[1] or result
          return true
        end
      end
      return false
    end)

    -- `rust:1-slim` has no `rust-src`. Without rift's copy rust-analyzer
    -- would run `rustup component add rust-src` in its throwaway container
    -- on every start, and land in the sysroot instead.
    local uri = location.uri or location.targetUri
    assert.is_truthy(
      uri:match('^file:///opt/rift%-rust%-src/library/std/'),
      "expected std's source under /opt/rift-rust-src, got " .. uri
    )

    local names = tooling_containers()
    assert.equals(1, #names)
    local fetched = sh(
      'docker',
      'exec',
      names[1],
      'sh',
      '-c',
      'test -d "$(rustc --print sysroot)/lib/rustlib/src/rust/library" && echo fetched || echo none'
    )
    assert.equals('none', fetched, 'rust-analyzer fetched rust-src into its container itself')

    -- From the host copy, read-only, through the shim's tooling mounts.
    vim.lsp.util.show_document(location, 'utf-8', { focus = true })
    local std = vim.api.nvim_get_current_buf()
    assert.equals(vim.uri_to_fname(uri), vim.api.nvim_buf_get_name(std))
    assert.is_true(vim.bo[std].readonly, 'the std buffer is writable')
    assert.is_true(vim.api.nvim_buf_line_count(std) > 1, 'the std buffer is empty')

    vim.api.nvim_set_current_buf(main_buf)
  end)

  it('keeps CARGO_TARGET_DIR when Neovim restarts the server after :RiftConnect', function()
    ensure_attached()
    local target_dir = require('rift.languages.rust').TARGET_DIR

    -- In the background. A client stopped before it finishes would be
    -- attached afresh by it, rewriting the file and hiding what this is for.
    vim.cmd('RiftConnect')
    wait_for(':RiftConnect to finish', function()
      return not require('rift.session').busy()
    end)

    local name = require('rift.lsp').attached.rust_analyzer.container
    local before = sh('docker', 'inspect', name, '--format', '{{.Id}}')

    local old = assert(server())
    old:stop()
    wait_for('the rust_analyzer client to exit', function()
      return old:is_stopped() and server() == nil
    end)

    -- Neovim's own start path: the registered argv, no `lsp.attach`.
    vim.api.nvim_exec_autocmds('FileType', { buffer = main_buf })
    wait_for('rust_analyzer to start again', function()
      return server() ~= nil
    end)
    local c = assert(server())

    local env
    wait_for('the restarted tooling container', function()
      local out, code = sh('docker', 'inspect', name, '--format', '{{.Id}} {{json .Config.Env}}')
      local id, json = out:match('^(%S+) (.*)$')
      env = json
      return code == 0 and id ~= before
    end)

    -- Let `cargo check` run in the restarted server, so a build pointed at
    -- the wrong directory has had the chance to land there. rustc's own
    -- diagnostics arrive only through cargo; rust-analyzer's carry its name.
    local ns = vim.lsp.diagnostic.get_namespace(c.id, false)
    local saved = 0
    wait_for('cargo check to report through the restarted server', function()
      if vim.uv.now() - saved > 15000 then
        vim.api.nvim_buf_call(main_buf, function()
          vim.cmd('silent write!')
        end)
        saved = vim.uv.now()
      end
      for _, d in ipairs(vim.diagnostic.get(main_buf, { namespace = ns })) do
        if d.source == 'rustc' then
          return true
        end
      end
      return false
    end)

    local kept = env:find('"CARGO_TARGET_DIR=' .. target_dir .. '"', 1, true) ~= nil
    local leaked = vim.fn.isdirectory(FIXTURE .. '/target') == 1
    -- `target/` is not gitignored, and the build-directory test above would
    -- fail on it in the next run, so never leave one behind. A server that
    -- lost the variable would write it again on the next save: take it down
    -- first, and the tests after this one attach a fresh one.
    if not kept or leaked then
      c:stop()
      wait_for('the misconfigured rust_analyzer client to exit', function()
        return c:is_stopped()
      end)
    end
    vim.fn.delete(FIXTURE .. '/target', 'rf')

    assert.is_true(kept, 'rust-analyzer restarted without CARGO_TARGET_DIR: ' .. env)
    assert.is_false(leaked, 'rust-analyzer built into the project after the restart')
  end)

  it("moves std's source and cargo's build folder to Docker volumes on the next connect", function()
    ensure_attached()
    local volume = require('rift.volume')
    local rift = require('rift')
    rift.options.volumes = true
    local said = {}
    local log = require('rift.log')
    local original = log.info
    log.info = function(msg)
      said[#said + 1] = msg
      original(msg)
    end

    -- Both commands run in the background, one after the other.
    local function reconnect()
      vim.cmd('RiftDisconnect')
      wait_for('the disconnect', function()
        return not require('rift.session').busy() and server() == nil
      end)
      vim.cmd('RiftConnect')
      wait_for('the connect', function()
        return not require('rift.session').busy() and server() ~= nil
      end)
    end

    -- This connect prepares them in the background; the servers do not wait.
    reconnect()
    wait_for('both volumes to be ready', function()
      return #vim.tbl_filter(function(m)
        return m:find('is ready in a Docker volume', 1, true) ~= nil
      end, said) >= 2
    end)
    log.info = original

    -- The next one runs on them.
    reconnect()
    local cmd = table.concat(server().config.cmd, ' ')
    local target = volume.targets_of(FIXTURE)[1]
    assert.is_truthy(target, 'no build volume recorded')
    assert.is_truthy(cmd:find(target .. ':/opt/rift-target', 1, true), cmd)
    assert.is_truthy(cmd:find('rift%-rust%-src%-[^:]+:/opt/rift%-rust%-src:ro'), cmd)
    assert.equals(
      0,
      vim.fn.isdirectory(
        require('rift.provision').project_path(
          'target',
          FIXTURE,
          (require('rift.session').current().app.platform:gsub('/', '-'))
        )
      ),
      'the host build folder outlived the switch'
    )

    -- cargo builds in the volume's own folder.
    local name = require('rift.lsp').attached.rust_analyzer.container
    wait_for('cargo to write into the build volume', function()
      local out, code =
        sh('docker', 'exec', name, 'sh', '-c', 'ls /opt/rift-target/target 2>/dev/null')
      return code == 0 and out ~= ''
    end)
    assert.equals(0, vim.fn.isdirectory(FIXTURE .. '/target'), 'cargo built into the project')

    rift.options.volumes = false
  end)

  it(':RiftCleanup removes the build volume', function()
    local target = require('rift.volume').targets_of(FIXTURE)[1]
    assert.is_truthy(target)
    -- What the command runs once it has asked.
    require('rift.session').cleanup(FIXTURE)
    local _, code = sh('docker', 'volume', 'inspect', target)
    assert.are_not.equal(0, code, 'the build volume is still there')
    -- Bind the fixture again for the test below.
    prepared = false
  end)

  it('takes the tooling container down when the client stops', function()
    ensure_attached()

    for _, c in ipairs(vim.lsp.get_clients({ name = 'rust_analyzer' })) do
      c:stop()
    end

    wait_for('the tooling container to exit', function()
      return #tooling_containers() == 0
    end)
  end)
end)
