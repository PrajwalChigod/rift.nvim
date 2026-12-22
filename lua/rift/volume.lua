--- Docker volumes for what a VM engine is slow to share (RIFT-15, RIFT-63):
--- std's source for rust-analyzer, one volume per toolchain, and cargo's
--- build folder, one volume per project and platform.
---
--- On Docker Desktop, OrbStack or colima every file rift's cache shares
--- into a container goes through the engine's file sharing; a volume lives
--- on the VM's own disk. Measured on Docker Desktop: std on a volume takes
--- 1.2 s off each rust-analyzer start, cargo's build folder 6.7 s off the
--- background check of every later start. Every engine gets the same path:
--- native Linux loses nothing.
---
--- The servers never wait for a volume. `use` answers from one
--- `docker volume inspect` and a record rift wrote when the volume was
--- ready; a volume that is missing, half filled, recreated or owned by the
--- wrong user is (re)prepared in the background, and the next start uses
--- it. Until then, and whenever preparing fails, the host folder serves.
---
--- Volumes carry `rift.kind` (and `rift.project` for a project's), so
--- they can be listed and removed: "rift's footprint is its cache folder,
--- a gitignored `.rift.json` and Docker volumes labelled `rift.kind`".
local async = require('rift.async')
local docker = require('rift.docker')
local log = require('rift.log')
local run = require('rift.run')

local M = {}

M.RUST_SRC = 'rust-src'
M.RUST_TARGET = 'rust-target'

--- Where a volume is mounted in the container that fills it.
local FILL_AT = '/opt/rift-fill'

--- Whether `setup()` allows volumes (on by default).
---@return boolean
function M.enabled()
  local ok, rift = pcall(require, 'rift')
  return not (ok and rift.options and rift.options.volumes == false)
end

--- What `.rift.json` says against `setup()`, when they differ. `setup()`
--- wins; the file is for reference, and a drift is said, not fixed.
---@param cfg table?
---@return string? message
function M.drift(cfg)
  local recorded = cfg and cfg.volumes
  if recorded == nil or recorded == M.enabled() then
    return nil
  end
  return string.format(
    'rift: .rift.json says `"volumes": %s` but setup() says `volumes = %s`; rift follows '
      .. 'setup(). Change one of them so they agree.',
    tostring(recorded),
    tostring(M.enabled())
  )
end

---@param dir string the host copy, `<cache>/rust-src/<release>-<commit>`
---@return string
function M.rust_src_name(dir)
  return 'rift-rust-src-' .. run.sanitise(vim.fs.basename(dir))
end

---@param root string
---@param platform string? `linux/arm64`
---@return string
function M.target_name(root, platform)
  return string.format(
    'rift-target-%s-%s',
    run.sanitise((platform or 'unknown'):gsub('/', '-')),
    run.project_key(root)
  )
end

---@param name string
---@return string
local function record_path(name)
  return run.cache_dir() .. '/volumes/' .. name .. '.json'
end

---@param name string
---@return table?
local function read_record(name)
  local ok, lines = pcall(vim.fn.readfile, record_path(name))
  if not ok or #lines == 0 then
    return nil
  end
  local dok, rec = pcall(vim.json.decode, table.concat(lines, '\n'))
  return dok and type(rec) == 'table' and rec or nil
end

---@param name string
---@param rec table
local function write_record(name, rec)
  run.mkdir(run.cache_dir() .. '/volumes')
  vim.fn.writefile({ vim.json.encode(rec) }, record_path(name))
end

--- When each of `names` was created, from one `docker volume inspect`. A
--- missing volume is absent from the answer.
---@param cfg table
---@param names string[]
---@return table<string, string>? created nil when docker could not answer
---@return string? err
function M.inspect(cfg, names)
  local args = { 'volume', 'inspect', '--format', '{{.Name}}\t{{.CreatedAt}}' }
  vim.list_extend(args, names)
  local out, code, stderr = docker.run(cfg, args)
  local created = {}
  for line in vim.gsplit(out or '', '\n', { plain = true, trimempty = true }) do
    local name, at = line:match('^(%S+)\t(.*)$')
    if name then
      created[name] = at
    end
  end
  -- Missing volumes make the command fail; anything else is a real error.
  if code ~= 0 and not (stderr or ''):lower():find('no such volume', 1, true) then
    return nil, vim.trim(stderr or '')
  end
  return created, nil
end

--- A ustar archive holding one directory owned by `uid:gid`: what makes a
--- folder in a new volume writable for a non-root app, with no `chown` in
--- the image (R-15: `docker cp -a` keeps the header's owner).
---@param dir string
---@param uid integer
---@param gid integer
---@return string
function M.dir_tar(dir, uid, gid)
  local function octal(n, width)
    return string.format('%0' .. (width - 1) .. 'o', n) .. '\0'
  end
  local function field(s, width)
    return s .. string.rep('\0', width - #s)
  end
  local header = table.concat({
    field(dir .. '/', 100),
    octal(493, 8), -- 0755
    octal(uid, 8),
    octal(gid, 8),
    octal(0, 12),
    octal(os.time(), 12),
    '        ', -- checksum, counted as spaces
    '5', -- directory
    field('', 100),
    'ustar\0',
    '00',
    field('', 32),
    field('', 32),
    field('', 8),
    field('', 8),
    field('', 155),
    field('', 12),
  })
  local sum = 0
  for i = 1, #header do
    sum = sum + header:byte(i)
  end
  header = header:sub(1, 148) .. string.format('%06o', sum) .. '\0 ' .. header:sub(157)
  return header .. string.rep('\0', 1024)
end

--- The first file's content in a tar stream (`docker cp ctr:/file -`).
---@param tar string
---@return string?
function M.tar_first(tar)
  if #tar < 512 then
    return nil
  end
  local size = tonumber((tar:sub(125, 136):gsub('[%z ]', '')), 8)
  return size and tar:sub(513, 512 + size) or nil
end

--- The uid and gid the app runs as: `Config.User` as a number, or a name
--- looked up in the image's `/etc/passwd`; root when it names none.
---@param cfg table
---@param user string
---@param container string a created container of the app's image
---@return integer? uid
---@return integer? gid
---@return string? err
function M.owner(cfg, user, container)
  if user == nil or user == '' then
    return 0, 0, nil
  end
  local name, group = user:match('^([^:]+):?(.*)$')
  local uid, gid = tonumber(name), tonumber(group)
  if uid then
    return uid, gid or 0, nil
  end
  local out, code, stderr =
    docker.exec(docker.argv(cfg, 'cp', container .. ':/etc/passwd', '-'), { binary = true })
  local passwd = code == 0 and M.tar_first(out) or nil
  if not passwd then
    return nil, nil, 'could not read /etc/passwd to find user ' .. name .. ': ' .. vim.trim(stderr)
  end
  for line in vim.gsplit(passwd, '\n', { plain = true }) do
    local n, u, g = line:match('^([^:]*):[^:]*:(%d+):(%d+):')
    if n == name then
      return tonumber(u), gid or tonumber(g), nil
    end
  end
  return nil, nil, 'user ' .. name .. " is not in the image's /etc/passwd"
end

--- Volumes prepared or being prepared this session, so a failure is said
--- once and a fill is not started twice.
local pending = {}

--- Forget this session's attempts (`languages.forget`).
function M.forget()
  pending = {}
end

---@class rift.volume.Spec
---@field name string
---@field kind string `rust-src` or `rust-target`
---@field project string? labels a project's own volume
---@field want table? what the record must also hold (an owner)
---@field what string how the messages name it
---@field note string? said once it is ready, after "the next start uses it"
---@field fill fun(cfg: table, container: string): table?, string? copies into
---  the volume through a created container; returns what to record

--- Create and fill `spec`'s volume, replacing one that is not ready.
---@param cfg table
---@param app table
---@param root string
---@param spec rift.volume.Spec
---@param exists boolean
---@return boolean ok
---@return string? err
local function prepare(cfg, app, root, spec, exists)
  if exists then
    local _, code, stderr = docker.run(cfg, { 'volume', 'rm', spec.name })
    if code ~= 0 then
      return false, 'could not replace it: ' .. vim.trim(stderr)
    end
  end
  local create = { 'volume', 'create', '--label', 'rift.kind=' .. spec.kind }
  if spec.project then
    vim.list_extend(create, { '--label', 'rift.project=' .. spec.project })
  end
  create[#create + 1] = spec.name
  local _, code, stderr = docker.run(cfg, create)
  if code ~= 0 then
    return false, vim.trim(stderr)
  end

  -- Created, never started: needs no shell or `tar` in the image, so a
  -- distroless one works, and the placeholder entrypoint never runs.
  local container = run.name(root, 'fill')
  local _, ccode, cerr = docker.exec(run.create_argv(cfg, {
    image = app.image,
    project = root,
    name = container,
    mounts = { { volume = spec.name, destination = FILL_AT } },
  }))
  if ccode ~= 0 then
    docker.run(cfg, { 'volume', 'rm', spec.name })
    return false, vim.trim(cerr)
  end
  local ok, rec, ferr = pcall(spec.fill, cfg, container)
  docker.run(cfg, { 'rm', '-f', container })
  if not ok or not rec then
    docker.run(cfg, { 'volume', 'rm', spec.name })
    return false, tostring(ok and ferr or rec)
  end

  local created = M.inspect(cfg, { spec.name })
  if not (created and created[spec.name]) then
    return false, 'it was gone again straight after filling'
  end
  rec.created = created[spec.name]
  write_record(spec.name, rec)
  return true, nil
end

--- Whether `spec`'s volume is ready to mount now. When it is not, it is
--- prepared in the background, once a session, and the next start uses it.
---@param cfg table
---@param app table
---@param root string
---@param spec rift.volume.Spec
---@return boolean ready
function M.use(cfg, app, root, spec)
  if not M.enabled() or pending[spec.name] == 'failed' then
    return false
  end
  local created, err = M.inspect(cfg, { spec.name })
  if not created then
    log.debug('rift: could not ask docker about ' .. spec.name .. ': ' .. tostring(err))
    return false
  end
  local rec = read_record(spec.name)
  local at = created[spec.name]
  local ready = at ~= nil and rec ~= nil and rec.created == at
  for k, v in pairs(spec.want or {}) do
    ready = ready and rec[k] == v
  end
  if ready then
    return true
  end
  if pending[spec.name] then
    return false
  end

  pending[spec.name] = 'running'
  log.info(string.format('rift: preparing %s in a Docker volume, in the background', spec.what))
  local result
  async.run(function()
    result = { prepare(cfg, app, root, spec, at ~= nil) }
  end, function(ok, task_err)
    if ok and result[1] then
      pending[spec.name] = 'done'
      log.info(
        string.format(
          'rift: %s is ready in a Docker volume; the next start uses it%s',
          spec.what,
          spec.note and (', ' .. spec.note) or ''
        )
      )
      return
    end
    pending[spec.name] = 'failed'
    log.warn(
      string.format(
        'rift: could not prepare %s in a Docker volume (%s); rift keeps using the folder in '
          .. 'its cache',
        spec.what,
        tostring(ok and result[2] or task_err)
      )
    )
  end)
  return false
end

--- std's source for `toolchain`, copied from the host copy `host` (the
--- folder mounted at `/opt/rift-rust-src`).
---@param cfg table
---@param app table
---@param root string
---@param dir string the toolchain's install, `<cache>/rust-src/<toolchain>`
---@param host string the folder inside it that is mounted
---@param release string
---@return string? volume to mount, when ready
function M.rust_src(cfg, app, root, dir, host, release)
  local name = M.rust_src_name(dir)
  local ready = M.use(cfg, app, root, {
    name = name,
    kind = M.RUST_SRC,
    what = "std's source for Rust " .. release,
    fill = function(c, container)
      local _, code, stderr = docker.exec(
        docker.argv(c, 'cp', host .. '/.', container .. ':' .. FILL_AT),
        { timeout = 300000 }
      )
      if code ~= 0 then
        return nil, vim.trim(stderr)
      end
      return {}
    end,
  })
  return ready and name or nil
end

--- cargo's build folder for this project and platform: an empty volume
--- holding one `target/` folder owned by the app's user.
---@param cfg table
---@param app table
---@param root string
---@return string? volume to mount, when ready
function M.rust_target(cfg, app, root)
  local name = M.target_name(root, app.platform)
  local ready = M.use(cfg, app, root, {
    name = name,
    kind = M.RUST_TARGET,
    project = root,
    -- A user the volume's folder is not owned by gets a new volume: a
    -- second copy does not change the owner (R-15).
    want = { user = app.user or '' },
    what = "cargo's build folder",
    note = 'and builds everything once',
    fill = function(c, container)
      local uid, gid, oerr = M.owner(c, app.user, container)
      if not uid then
        return nil, oerr
      end
      local _, code, stderr = docker.exec(
        docker.argv(c, 'cp', '-a', '-', container .. ':' .. FILL_AT),
        { stdin = M.dir_tar('target', uid, gid), binary = true }
      )
      if code ~= 0 then
        return nil, vim.trim(stderr)
      end
      return { user = app.user or '', uid = uid, gid = gid }
    end,
  })
  return ready and name or nil
end

--- Remove a host folder the app's user filled, which on a native Linux
--- engine is often root's: cargo in a `rust` image builds as root, and the
--- developer cannot delete what it wrote. Plain deletion first; what is
--- left goes through the app's own image, as root, with its `rm` (no
--- shell). An image with no `rm` leaves the folder, which is then said.
---@param cfg table
---@param app table from `container.inspect`
---@param dir string host folder
---@return boolean removed
function M.remove_host_dir(cfg, app, dir)
  if vim.fn.isdirectory(dir) == 0 or vim.fn.delete(dir, 'rf') == 0 then
    return true
  end
  local args = {
    'run',
    '--rm',
    '--user',
    '0:0',
    '-v',
    dir .. ':/rift-old',
    '--entrypoint',
    'rm',
    app.image,
    '-rf',
  }
  local names = 0
  for name in vim.fs.dir(dir) do
    args[#args + 1] = '/rift-old/' .. name
    names = names + 1
  end
  if names > 0 then
    docker.run(cfg, args, { timeout = 120000 })
  end
  if vim.fn.delete(dir, 'rf') == 0 then
    return true
  end
  log.info(
    string.format(
      "rift: cargo's build folder now lives in a Docker volume; %s, the old copy, "
        .. 'is not yours to delete (remove it with sudo rm -rf)',
      dir
    )
  )
  return false
end

--- Remove a volume and its record. Docker refuses while a container uses
--- it, which is the protection a shared volume needs.
---@param cfg table
---@param name string
---@return boolean removed
function M.remove(cfg, name)
  local _, code = docker.run(cfg, { 'volume', 'rm', name })
  vim.fn.delete(record_path(name))
  pending[name] = nil
  return code == 0
end

--- The build volumes rift prepared for `root`, on any platform, from its
--- records: a cleanup of a project that never had one asks docker nothing.
---@param root string
---@return string[] names
function M.targets_of(root)
  local out = {}
  local pattern = record_path('rift-target-*-' .. run.project_key(root))
  for _, file in ipairs(vim.fn.glob(pattern, true, true)) do
    out[#out + 1] = vim.fs.basename(file):gsub('%.json$', '')
  end
  return out
end

--- rift's volumes, by kind, optionally only a project's.
---@param cfg table
---@param kind string
---@param project string?
---@return string[] names
function M.list(cfg, kind, project)
  local args = { 'volume', 'ls', '-q', '--filter', 'label=rift.kind=' .. kind }
  if project then
    vim.list_extend(args, { '--filter', 'label=rift.project=' .. project })
  end
  local out, code = docker.run(cfg, args)
  if code ~= 0 then
    return {}
  end
  return vim.split(vim.trim(out or ''), '\n', { plain = true, trimempty = true })
end

return M
