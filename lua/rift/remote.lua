--- Out-of-mount files: reading dependency source that exists only inside
--- the container.
---
--- `gd` on `requests.get` returns a path with no host counterpart. Rather
--- than rewrite the message, let the path through: Neovim's `bufload` of a
--- file that does not exist fires `BufNewFile`, and this is the one autocmd
--- that answers it. The buffer keeps the container path as its name, so a
--- further `gd` from inside sends a path the server already understands --
--- the second hop is free rather than the hard case.
---
--- That autocmd alone cannot tell a container's file from a host one when
--- the host happens to have the directory, or the file, at the same path
--- (`/etc/os-release`, `/usr/include/stdio.h`). The LSP layer therefore says
--- which paths a rift server reported (`M.expect`); those are the container's,
--- whatever the host has there. This module knows paths, never URIs.
local docker = require('rift.docker')
local log = require('rift.log')
local path = require('rift.path')
local run = require('rift.run')

local M = {}

local AUGROUP = 'rift.remote'

--- One binding per Neovim process in Phase 1; `session` owns its lifecycle.
local state = {}

--- Cache directory for one image's files. Keyed by **image ID**, because
--- dependency files come out of image layers and are immutable for the life
--- of that ID -- so there is no invalidation to do, only eviction when the
--- image changes. Files on a volume are not image layers and never land
--- here (`M.fetch`). The ID's `sha256:` prefix would put a colon in a path
--- name; take it out.
---@param app table from `container.inspect`
---@return string
function M.cache_dir(app)
  return run.cache_dir() .. '/files/' .. (app.image or 'unknown'):gsub(':', '-')
end

--- Host cache path mirroring `p`'s absolute container path.
---@param app table
---@param p string absolute container path
---@return string
function M.cache_path(app, p)
  return M.cache_dir(app) .. p
end

--- `docker cp` `p` out of the app container to `dst`.
---
--- The source is the **app** container, not a tooling one: it is long-lived,
--- its ID is known, `docker cp` works on it even when stopped, and it is the
--- only place a runtime-installed dependency exists at all.
---@param cfg table
---@param app table
---@param p string absolute container path
---@param dst string host path
---@return string[]? lines
local function copy(cfg, app, p, dst)
  -- `-L` follows symlinks: an editable install points at a file elsewhere in
  -- the image, and the link target is what the developer wants to read.
  local _, code, stderr = docker.run(cfg, { 'cp', '-L', app.id .. ':' .. p, dst })
  if code ~= 0 then
    log.debug(string.format('rift: docker cp %s failed: %s', p, vim.trim(stderr)))
    return nil
  end

  local stat = vim.uv.fs_stat(dst)
  if not stat or stat.type ~= 'file' then
    -- A directory: `docker cp` happily copies one, but there is nothing to
    -- show. Do not leave it behind shadowing a later fetch.
    vim.fn.delete(dst, 'rf')
    return nil
  end

  return vim.fn.readfile(dst)
end

--- Whether `p` lies under one of the app's named volumes. A volume's
--- content is not part of the image: a venv or `node_modules` on one
--- changes on `pip install -U` while the image id stays the same.
---@param app table
---@param p string
---@return boolean
local function on_volume(app, p)
  for _, m in ipairs(app.mounts or {}) do
    if m.type == 'volume' and m.destination and path.under(p, m.destination) then
      return true
    end
  end
  return false
end

--- Read `p` fresh, through a temporary file that is gone on return.
---@param cfg table
---@param app table
---@param p string
---@return string[]? lines
local function fetch_uncached(cfg, app, p)
  local downloads = run.cache_dir() .. '/downloads'
  vim.fn.mkdir(downloads, 'p')
  local tmp = string.format('%s/fetch-%d-%d', downloads, vim.uv.os_getpid(), vim.uv.hrtime())
  local lines = copy(cfg, app, p, tmp)
  vim.fn.delete(tmp, 'rf')
  return lines
end

--- Read `p` out of the app container, through the host cache unless it
--- lives on a volume, which the image id the cache is keyed by says
--- nothing about.
---@param cfg table
---@param app table
---@param p string absolute container path
---@return string[]? lines
function M.fetch(cfg, app, p)
  if on_volume(app, p) then
    return fetch_uncached(cfg, app, p)
  end

  local cached = M.cache_path(app, p)
  if vim.fn.filereadable(cached) == 1 then
    return vim.fn.readfile(cached)
  end

  vim.fn.mkdir(vim.fs.dirname(cached), 'p')
  return copy(cfg, app, p, cached)
end

--- Refuse a write to a container-backed buffer, and say why.
---@param args table autocmd args
local function on_write(args)
  local remote = vim.b[args.buf].rift_remote
  if not remote then
    return
  end
  log.error(
    string.format(
      'rift: %s is read-only; it lives in container %s',
      remote.path,
      (state.app and state.app.name) or remote.container:sub(1, 12)
    )
  )
end

--- Claim writes for one container-backed buffer.
---
--- Scoped to the buffer, never `pattern = '*'`: a `BufWriteCmd` *replaces*
--- the write, so a global one would quietly stop every ordinary file in the
--- session from being saved.
---@param buf integer
local function guard_writes(buf)
  vim.api.nvim_create_autocmd('BufWriteCmd', {
    group = vim.api.nvim_create_augroup(AUGROUP, { clear = false }),
    buffer = buf,
    callback = on_write,
  })
end

--- Turn `buf` into a read-only view of a container file.
---
--- `buftype` is `acwrite`, not `nowrite`: with `nowrite` a write fails with
--- E382 and `BufWriteCmd` never runs, so the buffer could not explain
--- itself. With `acwrite`, `:w` stops at `readonly` and `:w!` reaches the
--- handler below.
---@param buf integer
---@param file string container path (already the buffer's name)
---@param lines string[]
---@param app table
local function render(buf, file, lines, app)
  -- Both, for a buffer read again (`drop_stale`): a `readonly` one warns W10.
  vim.bo[buf].readonly = false
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

  vim.bo[buf].buftype = 'acwrite'
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].swapfile = false
  vim.bo[buf].modified = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true

  -- A rift server's `root_dir` (adapters.config) serves a file outside the
  -- project only when it carries this. It looks once this `BufNewFile` is
  -- over, so this must be set here, not later.
  vim.b[buf].rift_remote = { container = app.id, path = file }
  guard_writes(buf)

  -- The name is the container path, so the ordinary filetype rules apply --
  -- and the filetype is what makes the second hop attach a client at all.
  local ft = vim.filetype.match({ filename = file, buf = buf })
  if ft then
    vim.bo[buf].filetype = ft
  end
end

--- Replace the placeholder buffer with the real host file.
---
--- `BufNewFile` fires inside `show_document`, which sets the cursor on the
--- definition's line as soon as this returns: the placeholder holds the host
--- file's lines by then, so that line exists. The swap waits until after,
--- carries each window's cursor across, and happens in whichever windows
--- show the placeholder: `show_document` need not have used the current one.
---@param buf integer
---@param host string
local function redirect(buf, host)
  if vim.fn.filereadable(host) == 1 then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.fn.readfile(host))
  end
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].modifiable = false

  vim.schedule(function()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local target = vim.fn.bufadd(host)
    vim.fn.bufload(target)
    vim.bo[target].buflisted = true
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
      local cursor = vim.api.nvim_win_get_cursor(win)
      vim.api.nvim_win_set_buf(win, target)
      cursor[1] = math.min(cursor[1], vim.api.nvim_buf_line_count(target))
      vim.api.nvim_win_set_cursor(win, cursor)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end)
end

--- The tooling containers' own mounts as a `path` map, asked for now rather
--- than at setup: servers attach, and add mounts, after the shim is up. A
--- host directory (`/opt/rift`, a build or state directory) is a bind; a
--- named volume remounted at the project's path is an alias onto the path
--- the app container has it at, which is where `docker cp` can reach it.
---@return rift.path.Map?
local function tooling_map()
  if not state.tooling then
    return nil
  end
  local entries = {}
  for _, m in ipairs(state.tooling() or {}) do
    -- A volume of rift's own with a host copy beside it (std's source):
    -- read the host copy, as if it were the bind it replaced.
    if m.source or m.host then
      entries[#entries + 1] = { type = 'bind', source = m.source or m.host, destination = m.dst }
    elseif m.image_path then
      -- A directory of the app's image, remounted at the project's path.
      entries[#entries + 1] = { type = 'alias', destination = m.dst, alias = m.image_path }
    elseif m.volume then
      for _, am in ipairs(state.app.mounts or {}) do
        if am.type == 'volume' and am.name == m.volume then
          entries[#entries + 1] = { type = 'alias', destination = m.dst, alias = am.destination }
          break
        end
      end
    end
  end
  return path.new(entries)
end

--- Open `file` from a mount only rift's tooling containers have: clangd's
--- builtin headers and `tsc`'s bundled `lib.*.d.ts` under `/opt/rift`, a
--- `node_modules` volume at the project's path, the cargo build directory.
--- Neither the host nor the app container has the file at this path, so the
--- other cases would leave an empty, writable buffer. Always read-only:
--- a host-directory mount is rift's cache, not the developer's source.
---@param buf integer
---@param file string
---@return boolean handled
local function from_tooling(buf, file)
  local map = tooling_map()
  if not map then
    return false
  end

  local host = map:to_host(file)
  if host then
    if vim.fn.filereadable(host) == 0 then
      return false
    end
    log.debug(string.format('rift: read %s from %s', file, host))
    render(buf, file, vim.fn.readfile(host), state.app)
    return true
  end

  local in_app = map:to_app_alias(file)
  local lines = in_app and M.fetch(state.cfg, state.app, in_app)
  if not lines then
    return false
  end
  log.debug(string.format('rift: fetched %s as %s', file, in_app))
  render(buf, file, lines, state.app)
  return true
end

--- `file` as Neovim will name its buffer: the directory resolved, so a
--- symlinked parent (`/var` on macOS) does not make one path two keys. The
--- file itself is not resolved: it may not exist.
---@param file string
---@return string
local function canonical(file)
  local dir = vim.uv.fs_realpath(vim.fs.dirname(file))
  return dir and vim.fs.joinpath(dir, vim.fs.basename(file)) or file
end

--- Read `file` out of the tooling container of the server that reported it,
--- when the app container does not have it: a module or crate the manifest
--- names but the image lacks, which gopls or cargo downloaded into the
--- server's own container. That container is `--rm`, so the copy is never
--- cached; it is read while the server that just answered still runs.
---@param file string
---@return string[]? lines
local function from_server(file)
  local name = state.expected and state.expected[canonical(file)]
  if type(name) ~= 'string' then
    return nil
  end
  local lines = fetch_uncached(state.cfg, { id = name }, file)
  if lines then
    log.debug(string.format('rift: fetched %s from %s', file, name))
  end
  return lines
end

--- Open a path a server reported, when the host has a file of that name.
--- Neovim reads the host's file itself and `BufNewFile` never fires, so the
--- read is claimed instead. Per buffer, never `pattern = '*'`: a
--- `BufReadCmd` *replaces* the read, so a global one that did not read would
--- leave every other file in the session empty.
---@param buf integer
---@param file string as the server reported it
local function on_expected_read(buf, file)
  if not state.app or vim.bo[buf].buftype ~= '' or vim.b[buf].rift_remote then
    return
  end
  if from_tooling(buf, file) then
    return
  end

  local lines = M.fetch(state.cfg, state.app, file) or from_server(file)
  if lines then
    render(buf, file, lines, state.app)
    return
  end

  -- The container has no such file: what the host has is all there is, and
  -- reading it is ours to do now that the read was claimed. A `*Cmd` event
  -- also skips the filetype detection a normal read triggers.
  log.debug('rift: no container file at ' .. file .. "; reading the host's")
  local ok, host_lines = pcall(vim.fn.readfile, file)
  if ok then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, host_lines)
  end
  vim.bo[buf].modified = false
  local ft = vim.filetype.match({ filename = file, buf = buf })
  if ft then
    vim.bo[buf].filetype = ft
  end
end

--- A rift server reported `file`: a path in its container. If it lies outside
--- the project and the app's bind mounts -- which have a host counterpart and
--- are not fetched -- it is the container's, and opening it shows the
--- container's file even when the host has the directory or a file of the
--- same name. Anything not reported keeps the ordinary rules, so creating a
--- new file in an existing directory is still just that.
---
--- `container` is the server's own container, where a file the app container
--- lacks may still be found. Forgotten at the next `setup`/`teardown`.
---@param file string? absolute path; anything else is ignored
---@param container string? name of the reporting server's container
function M.expect(file, container)
  if not state.app or type(file) ~= 'string' or not vim.startswith(file, '/') then
    return
  end
  if path.under(file, state.root) or (state.map and state.map:to_host(file)) then
    return
  end
  state.expected[canonical(file)] = container or true

  -- No host file: `BufNewFile` fires and `on_new_file` takes it from here.
  if vim.fn.filereadable(file) == 0 then
    return
  end
  local buf = vim.fn.bufadd(file)
  -- Already open: the buffer the user has stays theirs.
  if vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  local group = vim.api.nvim_create_augroup(AUGROUP, { clear = false })
  if #vim.api.nvim_get_autocmds({ group = group, event = 'BufReadCmd', buffer = buf }) > 0 then
    return
  end
  vim.api.nvim_create_autocmd('BufReadCmd', {
    group = group,
    buffer = buf,
    once = true,
    callback = function(args)
      on_expected_read(args.buf, file)
    end,
  })
end

--- The decision, on a buffer Neovim just created for a path that does not
--- exist on the host.
---@param args table autocmd args
local function on_new_file(args)
  local file, buf = args.file, args.buf
  if not state.app or file == '' or not vim.startswith(file, '/') then
    return
  end
  if vim.bo[buf].buftype ~= '' or vim.api.nvim_buf_line_count(buf) > 1 then
    return
  end

  -- 0. Under a mount of rift's own, which says exactly where the file is.
  --    First, because the host may have the directory above it: the empty
  --    mountpoint of a `node_modules` volume, for one.
  if from_tooling(buf, file) then
    return
  end

  -- 1. The parent directory is on the host: an ordinary new file, unless a
  --    rift server reported this very path, which makes it the container's.
  if not state.expected[canonical(file)] and vim.uv.fs_stat(vim.fs.dirname(file)) then
    return
  end

  -- 2. Under one of the app container's bind mounts. This is the residual
  --    hole in path parity: a server that resolved a project file through
  --    the app's own mount destination reports `/app/...`. The host has the
  --    same file; send the developer there instead of fetching a copy.
  local host = state.map and state.map:to_host(file)
  if host then
    log.debug(string.format('rift: redirected %s to %s', file, host))
    redirect(buf, host)
    return
  end

  -- 3. A container-only path: fetch it, from the app container, else from
  --    the container of the server that reported it.
  local lines = M.fetch(state.cfg, state.app, file) or from_server(file)
  if not lines then
    if state.expected[canonical(file)] then
      -- 4. A server named it, and neither container has it now: its own
      --    container is gone with the download in it. Say so, rather than
      --    leave an empty buffer the developer could write to.
      vim.bo[buf].buftype = 'nofile'
      vim.bo[buf].bufhidden = 'wipe'
      vim.bo[buf].modifiable = false
      log.warn(
        string.format(
          'rift: %s is not in `%s`, and the server that found it no longer runs. '
            .. 'Install the dependency in the app container and run :RiftSnapshot, '
            .. 'or rebuild its image.',
          file,
          state.app.name
        )
      )
      return
    end
    -- 5. Not in the container either. The user is creating a file under a
    --    directory that does not exist yet; leave the empty buffer alone.
    log.debug('rift: no container file at ' .. file)
    return
  end

  render(buf, file, lines, state.app)
end

--- Fetched buffers are named by their container path, which another
--- container has too: a jump there after a rebind, or after the container
--- was recreated, would reuse the old buffer and show the old container's
--- file. One in a window is read again from `app`; the rest go, and the next
--- jump fetches them afresh. A file `app` does not have goes as well.
---@param cfg table
---@param app table
local function drop_stale(cfg, app)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local remote = vim.api.nvim_buf_is_valid(buf) and vim.b[buf].rift_remote
    if remote and remote.container ~= app.id then
      local lines = #vim.fn.win_findbuf(buf) > 0 and M.fetch(cfg, app, remote.path)
      if lines then
        render(buf, remote.path, lines, app)
      else
        vim.api.nvim_buf_delete(buf, { force = true })
      end
    end
  end
end

--- Install the shim for one bound app container. Idempotent: re-setup
--- replaces the previous binding's autocmds.
---
--- `tooling`, when given, returns the mounts rift adds to its tooling
--- containers (`lsp.tooling_mounts`). It is a function, asked on each new
--- buffer, so this module needs to know nothing of which servers run.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@param tooling (fun(): table[])?
function M.setup(cfg, app, root, tooling)
  -- Before the augroup is cleared below: `render` guards the buffers it
  -- reads again, and the loop at the end guards every one exactly once.
  drop_stale(cfg, app)

  state = {
    cfg = cfg,
    app = app,
    root = root,
    map = path.new(app.mounts),
    tooling = tooling,
    expected = {},
  }

  local group = vim.api.nvim_create_augroup(AUGROUP, { clear = true })
  vim.api.nvim_create_autocmd('BufNewFile', {
    group = group,
    pattern = '*',
    callback = on_new_file,
  })

  -- Buffers fetched before a re-setup keep their guard, and its message.
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.b[buf].rift_remote then
      guard_writes(buf)
    end
  end
end

--- Remove the shim. `:RiftDisconnect` calls this; buffers already fetched
--- keep their content and stay read-only.
function M.teardown()
  pcall(vim.api.nvim_del_augroup_by_name, AUGROUP)
  state = {}
end

return M
