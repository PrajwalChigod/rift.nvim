--- Which project uses which shared artifact, so `:RiftCleanup` can remove a
--- server version, rift's runtime or std's source once no other project
--- needs it (RIFT-62).
---
--- Every project on the machine shares `<cache>/bin/` and `<cache>/rust-src/`.
--- Deleting a version under another project's running server breaks it
--- partway through (ts_ls and pyright load modules as they go), and makes
--- the next connect pay the download again. So each attach records the cache
--- paths its server runs from, in one small file per project:
---
---   use/<project-key>.json  { root = <host path>, servers = { <name> = { <path>, … } } }
---
--- paths relative to the cache. A version is removable when no *live* record
--- names it. A record is live while its project folder exists, or while a
--- running rift container still carries its root (`rift.project`). A pin
--- counts exactly like `latest`.
local docker = require('rift.docker')
local run = require('rift.run')

local M = {}

--- A version nobody recorded is still left alone this long after it was
--- written: another Neovim may have just committed it, between its install
--- and its attach recording the use.
M.MIN_AGE_S = 3600

--- Directory segments under `versions/<name>/` that are not a version but a
--- variant of one: the C library, or LLVM's own clangd.
local VARIANTS = { gnu = true, musl = true, llvm = true }

---@return string
function M.dir()
  return run.cache_dir() .. '/use'
end

---@param root string
---@return string
function M.path(root)
  return M.dir() .. '/' .. run.project_key(root) .. '.json'
end

--- The cache root as the filesystem resolves it, so a path recorded through
--- a symlinked cache still compares equal.
---@return string
local function cache_real()
  return vim.uv.fs_realpath(run.cache_dir()) or vim.fs.normalize(run.cache_dir())
end

--- `path` relative to the cache, symlinks resolved; nil outside the cache.
---@param path string host path
---@param real_cache string? from `cache_real`
---@return string?
function M.relative(path, real_cache)
  real_cache = real_cache or cache_real()
  local real = vim.uv.fs_realpath(path)
  if not real or not vim.startswith(real, real_cache .. '/') then
    return nil
  end
  return real:sub(#real_cache + 2)
end

--- The host paths one attached server runs from: its entrypoint and a js
--- bundle's entry when they are under `/opt/rift`, every cache folder
--- mounted for it, and what its delivery names in `extra.uses`.
---@param bin_mount string host dir mounted at `/opt/rift`
---@param server_bin string in-container entrypoint
---@param extra table? from `provision.ensure`
---@param mounts table[]? `{ source = <host path> }`
---@return string[] host_paths
function M.server_paths(bin_mount, server_bin, extra, mounts)
  extra = extra or {}
  local paths = {}
  for _, p in ipairs({ server_bin, extra.entry }) do
    if type(p) == 'string' and vim.startswith(p, run.RIFT_BIN .. '/') then
      paths[#paths + 1] = bin_mount .. p:sub(#run.RIFT_BIN + 1)
    end
  end
  for _, m in ipairs(mounts or {}) do
    paths[#paths + 1] = m.source or m.host
  end
  vim.list_extend(paths, extra.uses or {})
  return paths
end

---@param file string
---@return table?
local function read(file)
  local ok, lines = pcall(vim.fn.readfile, file)
  if not ok or #lines == 0 then
    return nil
  end
  local dok, rec = pcall(vim.json.decode, table.concat(lines, '\n'))
  if not dok or type(rec) ~= 'table' or type(rec.root) ~= 'string' then
    return nil
  end
  rec.servers = type(rec.servers) == 'table' and rec.servers or {}
  return rec
end

--- Record that `server` of the project at `root` runs from `paths`,
--- replacing what it recorded before: the version a `:RiftUpdate` replaced
--- stops counting at the next attach.
---@param root string
---@param server string
---@param paths string[] host paths
function M.record(root, server, paths)
  local real_cache = cache_real()
  local rel, seen = {}, {}
  for _, p in ipairs(paths) do
    local r = M.relative(p, real_cache)
    if r and not seen[r] then
      seen[r] = true
      rel[#rel + 1] = r
    end
  end
  table.sort(rel)

  local file = M.path(root)
  local rec = read(file) or { root = root, servers = {} }
  if vim.deep_equal(rec.servers[server], rel) then
    return
  end
  rec.root, rec.servers[server] = root, rel
  run.mkdir(M.dir())
  local tmp = string.format('%s.%d', file, vim.fn.getpid())
  if vim.fn.writefile({ vim.json.encode(rec) }, tmp) == 0 then
    vim.uv.fs_rename(tmp, file)
  end
end

--- Take the project at `root` off the records.
---@param root string
function M.forget(root)
  vim.fn.delete(M.path(root))
end

--- Every record, by project root.
---@return table<string, string[]> root -> relative paths
function M.records()
  local out = {}
  for _, file in ipairs(vim.fn.glob(M.dir() .. '/*.json', true, true)) do
    local rec = read(file)
    if rec then
      local paths = out[rec.root] or {}
      for _, list in pairs(rec.servers) do
        vim.list_extend(paths, type(list) == 'table' and list or {})
      end
      out[rec.root] = paths
    end
  end
  return out
end

--- Every installed version a cleanup may consider, relative to the cache:
--- `bin/<platform>/versions/<name>[/<variant>]/<tag>`, `bin/<platform>/rt/<digest>`
--- and `rust-src/<toolchain>`. Hidden directories are installs in progress.
---@return string[]
function M.versions()
  local cache = run.cache_dir()
  local out = {}
  local function children(dir)
    local list = {}
    for name, kind in vim.fs.dir(dir) do
      if kind == 'directory' and name:sub(1, 1) ~= '.' then
        list[#list + 1] = name
      end
    end
    table.sort(list)
    return list
  end
  local function exists(dir)
    return vim.fn.isdirectory(dir) == 1
  end

  if exists(cache .. '/bin') then
    for _, plat in ipairs(children(cache .. '/bin')) do
      local base = 'bin/' .. plat
      if exists(cache .. '/' .. base .. '/versions') then
        for _, name in ipairs(children(cache .. '/' .. base .. '/versions')) do
          local nbase = base .. '/versions/' .. name
          for _, seg in ipairs(children(cache .. '/' .. nbase)) do
            if VARIANTS[seg] then
              for _, tag in ipairs(children(cache .. '/' .. nbase .. '/' .. seg)) do
                out[#out + 1] = nbase .. '/' .. seg .. '/' .. tag
              end
            else
              out[#out + 1] = nbase .. '/' .. seg
            end
          end
        end
      end
      if exists(cache .. '/' .. base .. '/rt') then
        for _, d in ipairs(children(cache .. '/' .. base .. '/rt')) do
          out[#out + 1] = base .. '/rt/' .. d
        end
      end
    end
  end
  if exists(cache .. '/rust-src') then
    for _, d in ipairs(children(cache .. '/rust-src')) do
      out[#out + 1] = 'rust-src/' .. d
    end
  end
  return out
end

--- The shared links `latest` runs from: at the top of each platform's
--- directory and under its `lib/js/` (one level deeper for a scoped
--- package).
---@return string[] host paths of the links
local function links()
  local out = {}
  -- `vim.fs.dir` rather than a glob: a glob drops a link that points
  -- nowhere, and those are the ones a cleanup has to find.
  local function scan(dir, deeper)
    if vim.fn.isdirectory(dir) == 0 then
      return
    end
    for name, kind in vim.fs.dir(dir) do
      if kind == 'link' then
        out[#out + 1] = dir .. '/' .. name
      elseif deeper and kind == 'directory' and deeper(name) then
        scan(dir .. '/' .. name)
      end
    end
  end
  local bin = run.cache_dir() .. '/bin'
  if vim.fn.isdirectory(bin) == 0 then
    return out
  end
  for plat, kind in vim.fs.dir(bin) do
    if kind == 'directory' then
      scan(bin .. '/' .. plat)
      scan(bin .. '/' .. plat .. '/lib/js', function(name)
        return name:sub(1, 1) == '@'
      end)
    end
  end
  return out
end

--- A human name for a version path, for the message.
---@param rel string
---@return string
function M.label(rel)
  local name = rel:match('^bin/[^/]+/versions/([^/]+)/')
  if name then
    return name
  end
  if rel:match('^bin/[^/]+/rt/') then
    return "rift's runtime"
  end
  local toolchain = rel:match('^rust%-src/(.+)$')
  if toolchain then
    return "std's source for Rust " .. (toolchain:match('^(.+)%-[^-]+$') or toolchain)
  end
  return rel
end

---@param a string
---@param b string version path
local function under(a, b)
  return a == b or vim.startswith(a, b .. '/')
end

--- Project roots with a running rift container, from one `docker ps`.
---@param cfg table
---@return table<string, true>? roots, nil when docker could not be asked
local function running(cfg)
  local out, code = docker.run(cfg, {
    'ps',
    '--filter',
    'label=rift.project',
    '--format',
    '{{.Label "rift.project"}}',
  })
  if code ~= 0 then
    return nil
  end
  local roots = {}
  for line in vim.gsplit(out or '', '\n', { plain = true, trimempty = true }) do
    roots[vim.trim(line)] = true
  end
  return roots
end

---@class rift.usage.Release
---@field removed string[] labels of what went
---@field kept table<string, string> label -> one other project root using it
---@field skipped string? why nothing shared was considered

--- Take `root` off the records, then remove every version no live record
--- names and no running container may be using.
---
--- Considered: what `root` recorded, and what nobody recorded, nothing
--- links to as `latest` and is older than `MIN_AGE_S`. The second is
--- skipped while a running rift container belongs to a project with no
--- record, which an older rift may be running.
---@param cfg table engine to ask about running containers
---@param root string
---@return rift.usage.Release
function M.release(cfg, root)
  local records = M.records()
  local mine = records[root] or {}
  records[root] = nil
  M.forget(root)

  local result = { removed = {}, kept = {} }
  local cache = run.cache_dir()
  local versions = M.versions()
  if #versions == 0 then
    return result
  end

  local real_cache = cache_real()
  local linked = {}
  for _, link in ipairs(links()) do
    local r = M.relative(link, real_cache)
    if r then
      linked[#linked + 1] = r
    end
  end

  local function used_by(version, paths)
    for _, p in ipairs(paths) do
      if under(p, version) then
        return true
      end
    end
    return false
  end

  -- Candidates before asking docker, so a cleanup with nothing to consider
  -- makes no call.
  local now = os.time()
  local candidates = {}
  local recorded_by_any = vim.deepcopy(mine)
  for _, paths in pairs(records) do
    vim.list_extend(recorded_by_any, paths)
  end
  for _, v in ipairs(versions) do
    if used_by(v, mine) then
      candidates[#candidates + 1] = { path = v, orphan = false }
    elseif not used_by(v, recorded_by_any) and not used_by(v, linked) then
      local st = vim.uv.fs_stat(cache .. '/' .. v)
      if st and now - st.mtime.sec >= M.MIN_AGE_S then
        candidates[#candidates + 1] = { path = v, orphan = true }
      end
    end
  end
  if #candidates == 0 then
    return result
  end

  local live_roots = running(cfg)
  if not live_roots then
    result.skipped = 'docker could not say which containers are running'
    return result
  end
  local unrecorded_running = false
  for r in pairs(live_roots) do
    if not records[r] and r ~= root then
      unrecorded_running = true
    end
  end
  -- The same project open in another Neovim keeps what it runs.
  if live_roots[root] then
    records[root] = mine
  end

  local live = {}
  for r, paths in pairs(records) do
    if live_roots[r] or vim.uv.fs_stat(r) then
      live[r] = paths
    end
  end

  local removed_paths = {}
  for _, c in ipairs(candidates) do
    local holder
    for r, paths in pairs(live) do
      if used_by(c.path, paths) then
        holder = r
        break
      end
    end
    local label = M.label(c.path)
    if holder then
      result.kept[label] = result.kept[label] or holder
    elseif not (c.orphan and unrecorded_running) then
      if vim.fn.delete(cache .. '/' .. c.path, 'rf') == 0 then
        removed_paths[#removed_paths + 1] = c.path
        -- A toolchain's std volume goes with its host copy (RIFT-15).
        if vim.startswith(c.path, 'rust-src/') then
          local volume = require('rift.volume')
          volume.remove(cfg, volume.rust_src_name(c.path))
        end
        if not vim.tbl_contains(result.removed, label) then
          result.removed[#result.removed + 1] = label
        end
      end
    end
  end

  -- A shared link into a removed version points nowhere now: the next
  -- connect installs `latest` again.
  if #removed_paths > 0 then
    for _, link in ipairs(links()) do
      if not vim.uv.fs_stat(link) then
        vim.fn.delete(link)
      end
    end
  end
  for label in pairs(result.kept) do
    if vim.tbl_contains(result.removed, label) then
      result.kept[label] = nil
    end
  end
  table.sort(result.removed)
  return result
end

return M
