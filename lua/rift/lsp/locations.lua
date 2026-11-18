--- Tell `remote` which files a rift server reported, so a path the server
--- answered is opened from the container even when the host has a directory,
--- or a file, at the same path.
---
--- `remote.lua` cannot tell a container's `/etc/os-release` from the host's
--- by the path alone, and must not guess: a user creating a file in an
--- existing directory is still just that. What separates the two is who said
--- the path: a rift server answering `gd`, `grr` and the like.
---
--- The answer is read off `client:request`, not off `client.handlers`.
--- Neovim's own `gd`, `grr` and `gri` pass their callback in the call, and
--- `handlers` is consulted only when a request has none, so a handler
--- registered in the config would never see them. Wrapping the method on
--- rift's own client objects is the one place every route (`buf_request_all`,
--- `request_sync`, a picker plugin) goes through. It reaches into a client
--- Neovim owns, so it is scoped to clients that carry rift's `cmd`, adds
--- nothing but a report before the original handler runs, and does nothing
--- on a path it does not understand.
local M = {}

local GROUP = 'rift.locations'

--- The requests whose answers are locations in files, by method name.
local METHODS = {
  ['textDocument/definition'] = true,
  ['textDocument/declaration'] = true,
  ['textDocument/typeDefinition'] = true,
  ['textDocument/implementation'] = true,
  ['textDocument/references'] = true,
}

--- Clients already wrapped, so watching one twice does not stack wrappers.
---@type table<table, true>
local wrapped = setmetatable({}, { __mode = 'k' })

--- The file paths in a location response: a `Location`, a list of them, or
--- a list of `LocationLink`s. Anything else (no result, an error) is none.
---@param result any
---@return string[] paths, each once
function M.paths(result)
  if type(result) ~= 'table' then
    return {}
  end

  local found, seen = {}, {}
  for _, item in ipairs(vim.islist(result) and result or { result }) do
    local uri = type(item) == 'table' and (item.uri or item.targetUri)
    if type(uri) == 'string' and vim.startswith(uri, 'file://') then
      local ok, file = pcall(vim.uri_to_fname, uri)
      if ok and not seen[file] then
        seen[file] = true
        found[#found + 1] = file
      end
    end
  end
  return found
end

--- Report the files a location request's answer names, with the client
--- that named them, then hand the answer to the handler it was always going
--- to reach.
---@param client table a `vim.lsp.Client`
---@param on_file fun(path: string, client: table)
function M.watch(client, on_file)
  if wrapped[client] then
    return
  end
  wrapped[client] = true

  local request = client.request
  client.request = function(self, method, params, handler, bufnr)
    if METHODS[method] then
      -- The handler Neovim would have used: the call's own, else the
      -- client's, else the default. With none, pass `nil` on and let Neovim
      -- raise what it always did.
      local inner = handler or self.handlers[method] or vim.lsp.handlers[method]
      if inner then
        handler = function(err, result, ...)
          for _, file in ipairs(M.paths(result)) do
            on_file(file, self)
          end
          return inner(err, result, ...)
        end
      end
    end
    return request(self, method, params, handler, bufnr)
  end
end

--- Watch every rift client, those running now and those that attach later.
--- `owns` says whether a client is rift's.
---@param owns fun(client: table): boolean
---@param on_file fun(path: string, client: table)
function M.setup(owns, on_file)
  vim.api.nvim_create_autocmd('LspAttach', {
    group = vim.api.nvim_create_augroup(GROUP, { clear = true }),
    callback = function(args)
      local client = args.data and vim.lsp.get_client_by_id(args.data.client_id)
      if client and owns(client) then
        M.watch(client, on_file)
      end
    end,
  })

  for _, client in ipairs(vim.lsp.get_clients()) do
    if owns(client) then
      M.watch(client, on_file)
    end
  end
end

--- Stop watching clients that attach from now on. A client already wrapped
--- keeps reporting to `on_file`, which `remote` ignores once torn down.
function M.teardown()
  pcall(vim.api.nvim_del_augroup_by_name, GROUP)
end

return M
