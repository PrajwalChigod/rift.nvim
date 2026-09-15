local lsp = require('rift.lsp')

local CFG = { docker = { bin = 'docker', args = {} } }
local RIFT_CMD = { 'docker', 'run', '--rm', '-i', 'sha256:aaaa' }

describe('lsp.foreign_clients()', function()
  local root, clients, bufs
  local original_get_clients, original_attached

  --- A listed buffer named `file`, with `ft` set. The file need not exist:
  --- only its name and filetype are read.
  local function buffer(file, ft)
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, file)
    vim.bo[buf].filetype = ft
    bufs[#bufs + 1] = buf
    return buf
  end

  --- A fake client attached to `buffers`, visible to the stubbed
  --- `get_clients`.
  local function client(id, name, cmd, buffers, stopped)
    local attached = {}
    for _, buf in ipairs(buffers) do
      attached[buf] = true
    end
    clients[#clients + 1] = {
      id = id,
      name = name,
      config = { cmd = cmd },
      attached_buffers = attached,
      is_stopped = function()
        return stopped == true
      end,
    }
  end

  before_each(function()
    -- A project path that is never created: buffer names are all that is
    -- compared, and a real directory would only invite a symlinked tmpdir.
    root = vim.fn.getcwd() .. '/rift-foreign-proj'
    clients, bufs = {}, {}

    original_get_clients = vim.lsp.get_clients
    original_attached = lsp.attached

    vim.lsp.get_clients = function(filter)
      filter = filter or {}
      return vim.tbl_filter(function(c)
        return (filter.id == nil or c.id == filter.id)
          and (filter.bufnr == nil or c.attached_buffers[filter.bufnr] ~= nil)
      end, clients)
    end

    lsp.attached = {
      ty = {
        cfg = CFG,
        root = root,
        container = 'rift-proj-ty-1',
        cmd = RIFT_CMD,
        filetypes = { 'python' },
      },
    }
  end)

  after_each(function()
    vim.lsp.get_clients = original_get_clients
    lsp.attached = original_attached
    for _, buf in ipairs(bufs) do
      if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
    end
  end)

  it('reports a host type checker on a buffer rift serves', function()
    local py = buffer(root .. '/app/main.py', 'python')
    client(1, 'ty', RIFT_CMD, { py })
    client(2, 'pyright', { 'pyright-langserver', '--stdio' }, { py })

    local found = lsp.foreign_clients(CFG, root)

    assert.equals(1, #found)
    assert.equals('pyright', found[1].name)
    assert.same({ 'pyright-langserver', '--stdio' }, found[1].cmd)
    assert.same({ 'python' }, found[1].filetypes)
    assert.same({ 'ty' }, found[1].alongside)
    assert.equals('pyright', found[1].adapter.name)
  end)

  it('reports a server rift has no adapter for, without one', function()
    local py = buffer(root .. '/app/main.py', 'python')
    client(1, 'pylsp', { 'pylsp' }, { py })

    local found = lsp.foreign_clients(CFG, root)

    assert.equals(1, #found)
    assert.equals('pylsp', found[1].name)
    assert.is_nil(found[1].adapter)
  end)

  it("leaves out rift's own clients, by name and by cmd", function()
    local py = buffer(root .. '/app/main.py', 'python')
    -- A host `ty` is rift's to replace, and the config checks report it.
    client(1, 'ty', { 'ty', 'server' }, { py })
    -- A rift server that is no longer in `attached`, on its way out.
    client(2, 'ruff', RIFT_CMD, { py })

    assert.same({}, lsp.foreign_clients(CFG, root))
  end)

  it('leaves out buffers outside the project and filetypes rift does not serve', function()
    local elsewhere = buffer(root .. '-other/main.py', 'python')
    local lua = buffer(root .. '/scripts/build.lua', 'lua')
    client(1, 'pyright', { 'pyright-langserver', '--stdio' }, { elsewhere })
    client(2, 'lua_ls', { 'lua-language-server' }, { lua })

    assert.same({}, lsp.foreign_clients(CFG, root))
  end)

  it('leaves out a client that has stopped', function()
    local py = buffer(root .. '/app/main.py', 'python')
    client(1, 'pyright', { 'pyright-langserver', '--stdio' }, { py }, true)

    assert.same({}, lsp.foreign_clients(CFG, root))
  end)

  it('narrows to one client and one buffer', function()
    local py = buffer(root .. '/app/main.py', 'python')
    local other = buffer(root .. '/app/other.py', 'python')
    client(1, 'pyright', { 'pyright-langserver', '--stdio' }, { py })
    client(2, 'pylsp', { 'pylsp' }, { other })

    local by_client = lsp.foreign_clients(CFG, root, { client_id = 2 })
    assert.equals(1, #by_client)
    assert.equals('pylsp', by_client[1].name)

    assert.same({}, lsp.foreign_clients(CFG, root, { client_id = 1, bufnr = other }))
  end)

  it('reports a name once, however many clients carry it', function()
    local py = buffer(root .. '/app/main.py', 'python')
    local other = buffer(root .. '/app/other.py', 'python')
    client(1, 'pyright', { 'pyright-langserver', '--stdio' }, { py })
    client(2, 'pyright', { 'pyright-langserver', '--stdio' }, { other })

    assert.equals(1, #lsp.foreign_clients(CFG, root))
  end)

  it('finds nothing while rift has nothing attached', function()
    local py = buffer(root .. '/app/main.py', 'python')
    client(1, 'pyright', { 'pyright-langserver', '--stdio' }, { py })
    lsp.attached = {}

    assert.same({}, lsp.foreign_clients(CFG, root))
  end)
end)
