--- A git worktree bound to the app container of another checkout of the same
--- repository: the stack was started from `c-main`, so the app mounts
--- `c-main` at `/src`, and the developer is editing `c-wt`.
---
--- Through `--volumes-from` a tooling container would see `c-main` at `/src`
--- too. A server that resolves the project through that path -- clangd with
--- a compile database generated in the image, naming `/src/...` -- would
--- answer from the other checkout, and the open-file shim would send `gd`
--- there, writable. So every bind whose source lies in another checkout of
--- the repository is moved onto this one: same relative path, same
--- destination, same read-only flag. `run.argv` mounts the moved binds over
--- the ones `--volumes-from` brings, and everything that reads `app.mounts`
--- (the shim's map, clangd's `--path-mappings`) lands in this checkout with
--- no change of its own. The app container itself is never touched: it
--- still runs the other checkout's code.
---
--- Knows git and paths; nothing of docker or LSP.
local async = require('rift.async')
local path = require('rift.path')

local M = {}

---@param p string
---@return string?
local function real(p)
  return vim.uv.fs_realpath(p)
end

--- Every checkout of the repository `root` is in, as real paths: the main
--- one and each linked worktree. Empty outside a repository.
---@param root string
---@return string[]
local function checkouts(root)
  local result = async.system({ 'git', '-C', root, 'worktree', 'list', '--porcelain' })
  if not result or result.code ~= 0 then
    return {}
  end
  local out = {}
  for _, line in ipairs(vim.split(result.stdout, '\n', { plain = true })) do
    local dir = line:match('^worktree (.+)$')
    if dir then
      out[#out + 1] = real(dir) or dir
    end
  end
  return out
end

--- The checkout `p` lies in. The deepest that holds it, because a worktree
--- can sit inside another's directory (`c-main/.worktrees/feat`).
---@param list string[]
---@param p string real path
---@return string?
local function owner(list, p)
  local best
  for _, dir in ipairs(list) do
    if path.under(p, dir) and (best == nil or #dir > #best) then
      best = dir
    end
  end
  return best
end

--- The checkouts of `root`'s repository and the one `root` is in, when there
--- is more than one. nil otherwise, and with no git process outside a
--- repository.
---@param root string
---@return string[]? list
---@return string? own
---@return string? real_root
local function layout(root)
  if not vim.fs.root(root, '.git') then
    return nil
  end
  local real_root = real(root)
  local list = real_root and checkouts(root) or {}
  if #list < 2 then
    return nil
  end
  local own = owner(list, real_root)
  if not own then
    return nil
  end
  return list, own, real_root
end

--- Which other checkout of `root`'s repository a host path lies in, as a
--- function of the path. nil when `root`'s repository has no other
--- checkout, so a caller has nothing to ask.
---@param root string
---@return (fun(p: string): string?)?
function M.other_checkouts(root)
  local list, own = layout(root)
  if not list then
    return nil
  end
  return function(p)
    local source = real(p)
    local from = source and owner(list, source)
    if from ~= own then
      return from
    end
    return nil
  end
end

--- `app` with every bind from another checkout of `root`'s repository moved
--- onto `root`'s checkout. Each moved bind keeps its old source as
--- `moved_from`, and the result names the other checkout as
--- `other_checkout`.
---
--- `app` itself when there is nothing to move: no bind mounts, `root` is not
--- in a repository with more than one checkout, or the binds are this
--- checkout's own. A bind whose counterpart does not exist here (a directory
--- only the other checkout has, untracked) stays as it is: mounting a missing
--- source would have the daemon create it in the developer's checkout.
---@param app table from `container.inspect`
---@param root string host project path
---@return table app
function M.rebase(app, root)
  local binds = vim.tbl_filter(function(m)
    return m.type == 'bind' and type(m.source) == 'string'
  end, app.mounts or {})
  -- Nothing to move: no git process.
  if #binds == 0 then
    return app
  end

  local list, own, real_root = layout(root)
  if not list then
    return app
  end
  -- This checkout as `root` spells it, which is how every other path rift
  -- builds (the project mount, the shim's buffers) spells it too.
  local below = real_root:sub(#own + 1)
  local here = vim.endswith(root, below) and root:sub(1, #root - #below) or own

  local mounts, other = {}, nil
  for _, m in ipairs(app.mounts) do
    local source = m.type == 'bind' and type(m.source) == 'string' and real(m.source)
    local from = source and owner(list, source)
    if from and from ~= own then
      local target = here .. source:sub(#from + 1)
      if vim.uv.fs_stat(target) then
        m = vim.tbl_extend('force', m, { source = target, moved_from = m.source })
        other = other or from
      end
    end
    mounts[#mounts + 1] = m
  end

  if not other then
    return app
  end
  return vim.tbl_extend('force', app, { mounts = mounts, other_checkout = other })
end

return M
