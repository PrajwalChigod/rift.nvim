local locations = require('rift.lsp.locations')

local DEF = 'textDocument/definition'
local METHODS_BY_NAME = { [DEF] = true }

--- A stand-in for a `vim.lsp.Client`: `request` is a class method, found
--- through the metatable as on the real thing, and answers at once with
--- `result` through whichever handler it would have used.
---@param result any
---@param handlers table?
local function fake_client(result, handlers)
  local class = {}
  function class.request(self, method, params, handler, bufnr)
    class.last = { method = method, params = params, bufnr = bufnr }
    local use = handler or self.handlers[method] or vim.lsp.handlers[method]
    if not use then
      error(('not found: %q request handler'):format(method))
    end
    use(nil, result, { method = method, client_id = 1 })
    return true, 1
  end
  return setmetatable({ id = 1, handlers = handlers or {} }, { __index = class }), class
end

describe('rift.lsp.locations', function()
  local reported

  local function on_file(file)
    reported[#reported + 1] = file
  end

  before_each(function()
    reported = {}
  end)

  describe('paths()', function()
    it('reads a single Location', function()
      local result = { uri = 'file:///usr/include/stdio.h', range = {} }
      assert.same({ '/usr/include/stdio.h' }, locations.paths(result))
    end)

    it('reads a list of Locations, each file once', function()
      local result = {
        { uri = 'file:///a/x.h', range = {} },
        { uri = 'file:///a/y.h', range = {} },
        { uri = 'file:///a/x.h', range = {} },
      }
      assert.same({ '/a/x.h', '/a/y.h' }, locations.paths(result))
    end)

    it('reads LocationLinks by their targetUri', function()
      local result = { { targetUri = 'file:///a/x.h', targetRange = {} } }
      assert.same({ '/a/x.h' }, locations.paths(result))
    end)

    it('decodes the path in the URI', function()
      assert.same({ '/a b/x.h' }, locations.paths({ uri = 'file:///a%20b/x.h' }))
    end)

    it('is empty for no answer, and for what is not a file', function()
      assert.same({}, locations.paths(nil))
      assert.same({}, locations.paths(vim.NIL))
      assert.same({}, locations.paths({}))
      assert.same({}, locations.paths({ { uri = 'jar:file:///a.jar!/B.class' } }))
      assert.same({}, locations.paths({ { uri = 42 }, 'x', { range = {} } }))
    end)
  end)

  describe('watch()', function()
    it('reports what a request passing its own handler was answered', function()
      -- `vim.lsp.buf.definition` passes the callback in the call, so a
      -- handler in the client's config would never run for it.
      local client = fake_client({ { uri = 'file:///etc/os-release', range = {} } })
      locations.watch(client, on_file)

      local got
      client:request(DEF, {}, function(_, result)
        got = result
      end, 3)

      assert.same({ '/etc/os-release' }, reported)
      assert.same({ { uri = 'file:///etc/os-release', range = {} } }, got)
    end)

    it('reports the client that named the file', function()
      local client = fake_client({ { uri = 'file:///etc/os-release', range = {} } })
      local by
      locations.watch(client, function(_, c)
        by = c
      end)

      client:request(DEF, {}, function() end, 3)

      assert.equals(client, by)
    end)

    it('reports before the handler runs, so the file is expected when it opens', function()
      local client = fake_client({ uri = 'file:///etc/os-release', range = {} })
      locations.watch(client, on_file)

      local seen_by_handler
      client:request(DEF, {}, function()
        seen_by_handler = vim.deepcopy(reported)
      end)

      assert.same({ '/etc/os-release' }, seen_by_handler)
    end)

    it("covers the client's own handler and the default one", function()
      local own = {}
      local client = fake_client({ uri = 'file:///a/x.h' }, {
        [DEF] = function(_, result)
          own[#own + 1] = result
        end,
      })
      locations.watch(client, on_file)
      client:request(DEF, {})
      assert.equals(1, #own)
      assert.same({ '/a/x.h' }, reported)

      local default = vim.lsp.handlers[DEF]
      local defaulted
      vim.lsp.handlers[DEF] = function(_, result)
        defaulted = result
      end
      local plain = fake_client({ uri = 'file:///b/y.h' })
      locations.watch(plain, on_file)
      plain:request(DEF, {})
      vim.lsp.handlers[DEF] = default

      assert.is_not_nil(defaulted)
      assert.same({ '/a/x.h', '/b/y.h' }, reported)
    end)

    it('watches the five location methods and no others', function()
      for _, method in ipairs({
        'textDocument/definition',
        'textDocument/declaration',
        'textDocument/typeDefinition',
        'textDocument/implementation',
        'textDocument/references',
      }) do
        local client = fake_client({ uri = 'file:///a/' .. method:match('[^/]+$') .. '.h' })
        locations.watch(client, on_file)
        client:request(method, {}, function() end)
      end
      assert.equals(5, #reported)

      reported = {}
      local client = fake_client({ uri = 'file:///a/x.h' })
      locations.watch(client, on_file)
      client:request('textDocument/hover', {}, function() end)
      client:request('textDocument/documentSymbol', {}, function() end)
      assert.same({}, reported)
    end)

    it('passes the arguments and the return value through', function()
      local client, class = fake_client({ uri = 'file:///a/x.h' })
      locations.watch(client, on_file)

      local ok, id = client:request(DEF, { position = 1 }, function() end, 7)

      assert.same({ method = DEF, params = { position = 1 }, bufnr = 7 }, class.last)
      assert.is_true(ok)
      assert.equals(1, id)
    end)

    it('does not stack when a client is watched twice', function()
      local client = fake_client({ uri = 'file:///a/x.h' })
      locations.watch(client, on_file)
      locations.watch(client, on_file)

      client:request(DEF, {}, function() end)

      assert.same({ '/a/x.h' }, reported)
    end)

    it('lets Neovim complain about a missing handler as it always did', function()
      local client = fake_client({ uri = 'file:///a/x.h' })
      locations.watch(client, on_file)
      local saved = vim.lsp.handlers[DEF]
      vim.lsp.handlers[DEF] = nil

      local ok, err = pcall(client.request, client, DEF, {})
      vim.lsp.handlers[DEF] = saved

      assert.is_false(ok)
      assert.matches('not found', err)
      assert.same({}, reported)
    end)

    it('reports nothing for an error answer', function()
      local client = fake_client(nil)
      locations.watch(client, on_file)
      client:request(DEF, {}, function() end)
      assert.same({}, reported)
    end)
  end)

  -- The real thing, against an in-process server: the claim this module
  -- rests on is that a handler in the config would not see `gd`, and this
  -- does.
  describe('against a real client', function()
    local client, buf

    --- A server that answers every location request with `result`.
    ---@param result table
    local function start(result)
      local function server()
        return function()
          return {
            request = function(method, _, callback)
              if method == 'initialize' then
                callback(nil, { capabilities = { definitionProvider = true } })
              elseif METHODS_BY_NAME[method] then
                callback(nil, result)
              else
                callback(nil, nil)
              end
              return true, 1
            end,
            notify = function()
              return true
            end,
            is_closing = function()
              return false
            end,
            terminate = function() end,
          }
        end
      end
      buf = vim.api.nvim_get_current_buf()
      local id = vim.lsp.start({
        name = 'rift-locations-test',
        cmd = server(),
        root_dir = vim.uv.cwd(),
        -- A client-level handler is what the task first proposed. It is here
        -- to show that it is not consulted for `vim.lsp.buf.definition`.
        handlers = {
          [DEF] = function()
            reported[#reported + 1] = 'config handler ran'
          end,
        },
      }, { bufnr = buf })
      client = vim.lsp.get_client_by_id(id)
    end

    after_each(function()
      if client then
        client:stop(true)
        vim.wait(500, function()
          return client:is_stopped()
        end, 10)
      end
      client = nil
    end)

    it(
      'is told about what `vim.lsp.buf.definition` is answered, and the config handler is not',
      function()
        start({
          {
            uri = 'file:///etc/os-release',
            range = {
              start = { line = 0, character = 0 },
              ['end'] = { line = 0, character = 1 },
            },
          },
        })
        locations.watch(client, on_file)

        local listed
        vim.lsp.buf.definition({
          on_list = function(list)
            listed = list
          end,
        })
        vim.wait(1000, function()
          return listed ~= nil
        end, 10)

        assert.is_not_nil(listed)
        assert.same({ '/etc/os-release' }, reported)
      end
    )
  end)

  describe('setup()', function()
    local original_get_client_by_id, original_get_clients, clients

    before_each(function()
      clients = {}
      original_get_client_by_id = vim.lsp.get_client_by_id
      original_get_clients = vim.lsp.get_clients
      vim.lsp.get_client_by_id = function(id)
        return clients[id]
      end
      vim.lsp.get_clients = function()
        return vim.tbl_values(clients)
      end
    end)

    after_each(function()
      locations.teardown()
      vim.lsp.get_client_by_id = original_get_client_by_id
      vim.lsp.get_clients = original_get_clients
    end)

    local function attach(id)
      vim.api.nvim_exec_autocmds('LspAttach', { data = { client_id = id } })
    end

    it('watches a rift client when it attaches, and no other', function()
      local mine = fake_client({ uri = 'file:///a/x.h' })
      mine.id, mine.rift = 1, true
      local theirs = fake_client({ uri = 'file:///b/y.h' })
      theirs.id = 2
      clients = { [1] = mine, [2] = theirs }

      locations.setup(function(client)
        return client.rift == true
      end, on_file)
      attach(1)
      attach(2)
      mine:request(DEF, {}, function() end)
      theirs:request(DEF, {}, function() end)

      assert.same({ '/a/x.h' }, reported)
    end)

    it('watches a rift client already running', function()
      local mine = fake_client({ uri = 'file:///a/x.h' })
      mine.rift = true
      clients = { [1] = mine }

      locations.setup(function(client)
        return client.rift == true
      end, on_file)
      mine:request(DEF, {}, function() end)

      assert.same({ '/a/x.h' }, reported)
    end)

    it('ignores an attach of a client that is already gone', function()
      locations.setup(function()
        return true
      end, on_file)
      assert.has_no.errors(function()
        attach(99)
      end)
      assert.has_no.errors(function()
        vim.api.nvim_exec_autocmds('LspAttach', {})
      end)
    end)

    it('stops watching new clients after teardown', function()
      locations.setup(function()
        return true
      end, on_file)
      locations.teardown()

      local late = fake_client({ uri = 'file:///a/x.h' })
      clients = { [1] = late }
      attach(1)
      late:request(DEF, {}, function() end)

      assert.same({}, reported)
    end)
  end)
end)
