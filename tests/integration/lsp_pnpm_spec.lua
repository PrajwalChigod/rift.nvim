--- End-to-end for a pnpm workspace whose root and package each keep their
--- `node_modules` on a volume of their own, the usual compose shape.
---
--- Before 0.1.15 only the `node_modules` directly under the project root was
--- mounted a second time at the host path. A package's own dependencies
--- stayed at the app's path, and the server reported "Cannot find module"
--- for every one of them. Now every `node_modules` volume or bind below the
--- root is mounted at its host path, and pnpm's relative links from a
--- package into the root's `.pnpm` store resolve there.
---
--- Requires `tests/integration/setup.sh` to have run. Skipped unless
--- `RIFT_INTEGRATION` is set; `make test-integration` sets it.
local config = require('rift.config')

local CONTAINER = os.getenv('RIFT_IT_PNPM_CONTAINER') or 'rift-it-pnpm-app'
local ROOT_VOLUME = os.getenv('RIFT_IT_PNPM_ROOT_VOLUME') or 'rift-it-pnpm-node-modules'
local A_VOLUME = os.getenv('RIFT_IT_PNPM_A_VOLUME') or 'rift-it-pnpm-a-node-modules'

--- Node and a 2.4 MB tarball on a cold cache, then a TypeScript program load.
local TIMEOUT = 360000

local enabled = os.getenv('RIFT_INTEGRATION')
if not enabled or enabled == '' then
  describe('rift integration (pnpm workspace)', function()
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
    breathe(400)
  until vim.uv.now() > deadline
  error(string.format('timed out after %ds waiting for %s', TIMEOUT / 1000, what), 2)
end

---@return string
local function fixture_dir()
  local this = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p')
  return vim.fs.dirname(this) .. '/pnpmfixture'
end

local FIXTURE = fixture_dir()
local PACKAGE = FIXTURE .. '/packages/a'
local MAIN = PACKAGE .. '/src/main.ts'

---@return table? client
local function ts_ls()
  return vim.lsp.get_clients({ name = 'ts_ls' })[1]
end

local running =
  sh('docker', 'ps', '--filter', 'name=^' .. CONTAINER .. '$', '--format', '{{.Names}}')
if running ~= CONTAINER then
  describe('rift integration (pnpm workspace)', function()
    it('needs the fixture container', function()
      error(
        string.format('`%s` is not running -- run tests/integration/setup.sh first', CONTAINER),
        0
      )
    end)
  end)
  return
end

describe('rift integration (pnpm workspace)', function()
  local main_buf
  local prepared = false

  --- Only the version marker: the workspace root's TypeScript 5 sends it to
  --- `ts_ls`, as the TypeScript 5 spec checks.
  local function prepare()
    if prepared then
      return
    end
    prepared = true

    assert.is_true(config.save(FIXTURE, { version = 1 }), 'could not write the fixture .rift.json')

    vim.cmd('filetype on')
    vim.cmd('runtime plugin/rift.lua')

    vim.cmd('edit ' .. vim.fn.fnameescape(MAIN))
    main_buf = vim.api.nvim_get_current_buf()

    assert.equals('typescript', vim.bo[main_buf].filetype)
    assert.equals(FIXTURE, config.root(), 'the workspace root must be the project root')
  end

  local function ensure_attached()
    prepare()
    if ts_ls() then
      return
    end

    if (config.load(FIXTURE).container or {}).name then
      vim.cmd('RiftConnect')
    else
      vim.cmd('RiftInit ' .. CONTAINER)
    end

    wait_for('the ts_ls client to attach', function()
      return ts_ls() ~= nil
    end)
  end

  before_each(prepare)

  it("attaches to a package's file", function()
    ensure_attached()

    local c = ts_ls()
    assert.is_true(vim.lsp.buf_is_attached(main_buf, c.id), 'ts_ls is not on the buffer')
    assert.equals('docker', c.config.cmd[1], 'ts_ls is not running through docker')
  end)

  it("mounts every node_modules volume at its host path, the package's included", function()
    ensure_attached()

    local cmd = ts_ls().config.cmd
    assert.is_true(
      vim.tbl_contains(cmd, ROOT_VOLUME .. ':' .. FIXTURE .. '/node_modules'),
      "the root's node_modules volume is not mounted at the host path"
    )
    assert.is_true(
      vim.tbl_contains(cmd, A_VOLUME .. ':' .. PACKAGE .. '/node_modules'),
      "the package's node_modules volume is not mounted at the host path"
    )
  end)

  it("resolves the package's own dependency and reports the planted error", function()
    ensure_attached()

    wait_for('diagnostics to arrive', function()
      return #vim.diagnostic.get(main_buf) > 0
    end)
    breathe(2000)

    local messages = vim.tbl_map(function(d)
      return d.message
    end, vim.diagnostic.get(main_buf))

    local planted = vim.tbl_filter(function(m)
      return m:match("Type 'string' is not assignable to type 'number'") ~= nil
    end, messages)
    assert.is_true(#planted > 0, 'expected the planted error, got: ' .. vim.inspect(messages))

    local unresolved = vim.tbl_filter(function(m)
      return m:match('Cannot find module') or m:match('nanoid')
    end, messages)
    assert.equals(0, #unresolved, 'the dependency did not resolve: ' .. vim.inspect(unresolved))
  end)

  it("goes to the definition through pnpm's link, into the root's store", function()
    ensure_attached()

    local position
    for i, l in ipairs(vim.api.nvim_buf_get_lines(main_buf, 0, -1, false)) do
      local col = l:find('return nanoid()', 1, true)
      if col then
        position = { line = i - 1, character = col + 8 }
        break
      end
    end
    assert.is_truthy(position, 'the call to `nanoid` is not in the fixture')

    local location
    wait_for('a definition for nanoid', function()
      local responses = vim.lsp.buf_request_sync(main_buf, 'textDocument/definition', {
        textDocument = { uri = vim.uri_from_bufnr(main_buf) },
        position = position,
      }, 15000)
      for _, r in pairs(responses or {}) do
        if r.result and not vim.tbl_isempty(r.result) then
          location = vim.islist(r.result) and r.result[1] or r.result
          return true
        end
      end
      return false
    end)

    -- `packages/a/node_modules/nanoid` is a relative link to
    -- `../../../node_modules/.pnpm/nanoid@<v>/node_modules/nanoid`, which
    -- lands in the root's volume only because both are at their host paths.
    local file = vim.uri_to_fname(location.uri or location.targetUri)
    assert.is_truthy(
      vim.startswith(file, FIXTURE .. '/node_modules/.pnpm/nanoid@'),
      "expected a file in the root's .pnpm store, got " .. file
    )
  end)

  it('takes its tooling container down when the client stops', function()
    ensure_attached()

    for _, c in ipairs(vim.lsp.get_clients({ name = 'ts_ls' })) do
      c:stop()
    end

    wait_for('the tooling container to go', function()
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
      return stdout == ''
    end)
  end)
end)
