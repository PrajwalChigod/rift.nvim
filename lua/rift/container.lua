--- Resolve "which app container is this project bound to" and capture
--- everything `run.lua` needs to clone it. Pure data gathering; no LSP.
--- The only module that parses `docker inspect` / `docker compose ps` output.
local config = require('rift.config')
local docker = require('rift.docker')
local log = require('rift.log')
local path = require('rift.path')
local worktree = require('rift.worktree')

local M = {}

local SHARED_PREFIXES = { '/Users', '/Volumes', '/private', '/tmp' }

---@param p string
---@return boolean
local function exists(p)
  return vim.uv.fs_stat(p) ~= nil
end

--- A bind's source as this host knows it.
---
--- Docker Desktop's daemon runs in a VM that sees the host's shared
--- directories under `/host_mnt`, and stores every bind as
--- `/host_mnt/<host path>`. Its proxy normally rewrites `docker inspect`
--- back to the host path, but not always: with a bind and a second `-v` it
--- sometimes stores them swapped and misses the bind, and a container
--- created past the proxy (its raw socket, or an explicit `/host_mnt/...`
--- source) has nothing to rewrite from. That source matches no project
--- root and maps to no host file.
---
--- Decided by the filesystem, not the platform: the prefix goes only when
--- the source as given does not exist here and the path without it does.
--- So a native engine's real `/host_mnt/...` directory is kept, and Docker
--- Desktop for Linux is handled whether or not it does the same.
---
--- Then spelled as the filesystem spells it. compose takes the source from
--- the shell's `$PWD`, so a stack started from `~/Projects/app` stores that
--- even when the directory is `~/projects/app`: macOS opens both, but
--- Neovim's `getcwd()` and buffer names are the on-disk spelling, and every
--- comparison with the root is a string comparison. `fs_realpath` gives the
--- spelling `getcwd()` gives, symlinks resolved; a source this host does not
--- have, such as a path inside the engine's VM, is kept as given.
---@param source string?
---@return string?
local function host_source(source)
  if type(source) ~= 'string' then
    return source
  end
  local rest = source:match('^/host_mnt(/.+)$')
  if rest and not exists(source) and exists(rest) then
    source = rest
  end
  return vim.uv.fs_realpath(source) or source
end

--- `source` as `root` spells it, when the two are the same directory, or
--- one holds the other, once symlinks are resolved.
---
--- `host_source` resolves them, but the root is the buffer's spelling: open
--- `~/code/app/main.go` with `~/code` a symlink and the root keeps `~/code`
--- while the source names where it points. Then no bind matches the root,
--- and the shim maps container paths to the other spelling, a second buffer
--- for every file. The project is mounted at the root as Neovim spells it,
--- so that spelling wins. A source outside the project keeps the
--- filesystem's.
---@param source string
---@param root string
---@return string
local function in_root_spelling(source, root)
  local real = vim.uv.fs_realpath(root)
  if not real or real == root then
    return source
  end
  if path.under(source, real) then
    return root .. source:sub(#real + 1)
  end
  if path.under(real, source) then
    -- `source` holds the project: the part of the root below it is spelled
    -- the same both ways unless the symlink is in that part.
    local below = real:sub(#source + 1)
    if root:sub(-#below) == below then
      return root:sub(1, #root - #below)
    end
  end
  return source
end

---@param mounts table[]?
---@return table[]
local function parse_mounts(mounts)
  local out = {}
  for _, m in ipairs(mounts or {}) do
    local mount = {
      type = m.Type,
      source = m.Type == 'bind' and host_source(m.Source) or m.Source,
      destination = m.Destination,
      rw = m.RW,
    }
    if m.Type == 'volume' then
      mount.name = m.Name
    end
    out[#out + 1] = mount
  end
  return out
end

---@param labels table<string, string>?
---@return { project: string, service: string }?
local function parse_compose(labels)
  labels = labels or {}
  local project = labels['com.docker.compose.project']
  local service = labels['com.docker.compose.service']
  if project and service then
    return { project = project, service = service }
  end
  return nil
end

---@param cfg table
---@param image string
---@return string? platform
---@return string? err
local function image_platform(cfg, image)
  local stdout, code, stderr =
    docker.run(cfg, { 'image', 'inspect', '--format', '{{.Os}}/{{.Architecture}}', image })
  if code ~= 0 then
    return nil, (stderr ~= '' and stderr or ('docker exited ' .. code))
  end

  local trimmed = vim.trim(stdout)
  if trimmed == '' or trimmed == '/' then
    return nil, 'empty platform output'
  end

  return trimmed, nil
end

--- One `docker inspect` entry as the `app` table, minus `platform`, which
--- costs a second daemon call and is added by `with_platform`.
---@param raw table
---@return table? app
local function build_app(raw)
  if type(raw) ~= 'table' or raw.Id == nil then
    return nil
  end

  return {
    id = raw.Id,
    name = (raw.Name or ''):gsub('^/', ''),
    image = raw.Image,
    image_ref = vim.tbl_get(raw, 'Config', 'Image'),
    running = vim.tbl_get(raw, 'State', 'Running') == true,
    user = vim.tbl_get(raw, 'Config', 'User') or '',
    env = vim.tbl_get(raw, 'Config', 'Env') or {},
    workdir = vim.tbl_get(raw, 'Config', 'WorkingDir') or '',
    mounts = parse_mounts(raw.Mounts),
    compose = parse_compose(vim.tbl_get(raw, 'Config', 'Labels')),
    -- Set on the containers rift starts itself (`run.lua`'s labels). They
    -- mount the project at its host path, so discovery would take them for
    -- the app.
    rift_kind = vim.tbl_get(raw, 'Config', 'Labels', 'rift.kind'),
  }
end

--- Fill in `app.platform` from the image. A failure is a warning and a nil
--- platform, which `provision` refuses later with a message of its own.
---@param cfg table
---@param app table
local function with_platform(cfg, app)
  local platform, perr = image_platform(cfg, app.image)
  if platform then
    app.platform = platform
  else
    log.warn(
      'rift: failed to determine platform for image '
        .. tostring(app.image)
        .. ': '
        .. tostring(perr)
    )
  end
end

--- `docker inspect <ref>` for one container, as the `app` table every other
--- module clones from.
---@param cfg table
---@param ref string container id or name
---@return table? app
---@return string? err
function M.inspect(cfg, ref)
  local decoded, err = docker.json(cfg, { 'inspect', ref })
  if not decoded then
    return nil, err or ('failed to inspect ' .. ref)
  end

  local raw = decoded
  if vim.islist(raw) then
    raw = raw[1]
  end
  local app = build_app(raw)
  if not app then
    return nil, 'unexpected `docker inspect` output for ' .. ref
  end

  with_platform(cfg, app)
  return app, nil
end

--- `docker inspect` for many containers in one daemon call, **without**
--- `platform`: discovery inspects every running container to find the ones
--- that mount the project, and the platform is only worth asking for those.
---
--- Docker exits non-zero if any id has gone away since it was listed, even
--- though it prints the rest; that case falls back to one inspect per id,
--- so a container vanishing mid-discovery costs a few calls rather than the
--- whole answer.
---@param cfg table
---@param ids string[]
---@return table[] apps in `ids` order, minus any that could not be read
function M.inspect_many(cfg, ids)
  if #ids == 0 then
    return {}
  end

  local args = { 'inspect' }
  vim.list_extend(args, ids)
  local decoded = docker.json(cfg, args)

  local apps = {}
  if decoded then
    if not vim.islist(decoded) then
      decoded = { decoded }
    end
    for _, raw in ipairs(decoded) do
      apps[#apps + 1] = build_app(raw)
    end
    return apps
  end

  for _, id in ipairs(ids) do
    local decoded_one = docker.json(cfg, { 'inspect', id })
    local raw = decoded_one
    if vim.islist(raw) then
      raw = raw[1]
    end
    local app = build_app(raw)
    if app then
      apps[#apps + 1] = app
    else
      log.debug('rift: failed to inspect ' .. id)
    end
  end
  return apps
end

--- Inspect `ref` and translate a failure into a discovery-shaped error.
---@param cfg table
---@param ref string
---@return table? app
---@return table? err
local function inspect_and_report(cfg, ref)
  local app, err = M.inspect(cfg, ref)
  if not app then
    local unreachable = docker.unreachable_message(cfg, err)
    if unreachable then
      return nil, { kind = 'docker', message = unreachable }
    end
    return nil,
      { kind = 'none', message = string.format('rift: container `%s` not found: %s', ref, err) }
  end

  if not app.running then
    log.warn(
      string.format(
        'rift: container `%s` is stopped; LSP can still start from its image, env and mounts, '
          .. 'but DAP attach needs it running',
        app.name
      )
    )
  end

  return app, nil
end

---@param root string
---@return boolean
local function has_compose_file(root)
  for _, name in ipairs(config.COMPOSE_FILES) do
    if vim.fn.filereadable(root .. '/' .. name) == 1 then
      return true
    end
  end
  return false
end

---@param state string?
---@return boolean
local function is_running_state(state)
  return state ~= nil and state:lower() == 'running'
end

---@param cfg table
---@param root string
---@return table[]? services
---@return string? err
local function compose_ps(cfg, root)
  -- `--all`: without it compose hides stopped containers, and a project
  -- whose services are all stopped (or never started) prints nothing at all.
  local stdout, code, stderr = docker.run(
    cfg,
    { 'compose', 'ps', '--all', '--format', 'json' },
    { cwd = root }
  )
  if code ~= 0 then
    return nil, (stderr ~= '' and stderr or ('docker compose ps exited ' .. code))
  end

  if vim.trim(stdout) == '' then
    return {}, nil
  end

  local decoded, err = docker.decode(stdout)
  if not decoded then
    return nil, err
  end
  if not vim.islist(decoded) then
    decoded = { decoded }
  end
  return decoded, nil
end

--- The compose services for this project, as `docker compose ps --all`
--- reports them.
---
--- Exported for the `requires` preflight: when a server cannot attach
--- because the image lacks a toolchain, the other services in the same
--- compose project are the candidates worth naming, and it is the developer
--- who knows which of them is their build stage.
---@param cfg table
---@param root string host project path
---@return table[]? services
---@return string? err
function M.services(cfg, root)
  return compose_ps(cfg, root)
end

--- The running container for `service_name`, else the first one listed:
--- replicas, or a stopped container beside the one that replaced it.
---@param services table[]
---@param service_name string
---@return table?
local function find_service(services, service_name)
  local first
  for _, svc in ipairs(services) do
    if svc.Service == service_name then
      if is_running_state(svc.State) then
        return svc
      end
      first = first or svc
    end
  end
  return first
end

--- A compose service's container found by the labels compose puts on it,
--- the same way wherever the compose file is and whatever `-f` or `-p` it
--- was started with. The running one if there are several.
---@param cfg table
---@param project string
---@param service string
---@return string? id
local function find_by_labels(cfg, project, service)
  local rows = docker.ps(cfg, {
    all = true,
    filters = {
      'label=com.docker.compose.project=' .. project,
      'label=com.docker.compose.service=' .. service,
    },
    fields = { '.ID', '.State' },
  })
  local first
  for _, row in ipairs(rows) do
    if is_running_state(row[2]) then
      return row[1]
    end
    first = first or row[1]
  end
  return first
end

--- Priority 1: `.rift.json` names a container explicitly. Each way of
--- naming it is tried in turn, most durable first: compose labels (survive
--- a recreate), `docker compose ps` in the root (files written before
--- `compose_project` was recorded), the name, the id. A miss falls through;
--- the first miss is what is reported if nothing after it resolves.
---@param cfg table
---@param root string
---@return table? app
---@return table? err
local function discover_explicit(cfg, root)
  local c = cfg.container or {}
  local miss

  if c.compose_service and c.compose_project then
    local id = find_by_labels(cfg, c.compose_project, c.compose_service)
    if id then
      return inspect_and_report(cfg, id)
    end
    miss = {
      kind = 'none',
      message = string.format(
        'rift: no container for compose service `%s` in project `%s`',
        c.compose_service,
        c.compose_project
      ),
    }
  elseif c.compose_service then
    -- Only without a project: with one, the labels above have already
    -- answered, and compose in the root could only name another project.
    local services, err = compose_ps(cfg, root)
    if not services then
      local unreachable = docker.unreachable_message(cfg, err)
      if unreachable then
        return nil, { kind = 'docker', message = unreachable }
      end
      miss = { kind = 'none', message = 'rift: `docker compose ps` failed: ' .. err }
    else
      local match = find_service(services, c.compose_service)
      if match then
        return inspect_and_report(cfg, match.ID or match.Name)
      end
      miss = {
        kind = 'none',
        message = string.format(
          'rift: compose service `%s` not found in `docker compose ps`',
          c.compose_service
        ),
      }
    end
  end

  if c.name then
    local app, err = inspect_and_report(cfg, c.name)
    if app or err.kind ~= 'none' then
      return app, err
    end
    miss = miss or err
  end

  if c.id then
    local app, err = inspect_and_report(cfg, c.id)
    if app or err.kind ~= 'none' then
      return app, err
    end
    -- Only an id to go on, and a recreated container has a new one.
    miss = miss
      or {
        kind = 'none',
        message = string.format(
          'rift: container %s not found; it may have been recreated. Run :RiftInit',
          c.id:sub(1, 12)
        ),
      }
  end

  return nil, miss or { kind = 'none', message = 'rift: no container binding in .rift.json' }
end

--- What to say when compose finds no service for the project, and the ways
--- on from there.
---
--- In a git worktree this is the usual case: the compose file is the other
--- checkout's too, but compose names the project after the directory, so
--- the stack started there is not this one's. Its app is still one the
--- worktree can bind, since `resolve` moves its binds onto this checkout.
--- So the running containers that mount another checkout of the repository
--- are named, never bound: choosing one is the developer's call. Asked only
--- on this miss, never on a connect.
---@param cfg table
---@param root string
---@return string
local function no_services(cfg, root)
  local lines = {
    'rift: no compose services found for this project. Start them (`docker compose up -d`), '
      .. 'or bind a running container with :RiftInit <container>',
  }

  local other = worktree.other_checkouts(root)
  if not other then
    return lines[1]
  end

  local stdout, code = docker.run(cfg, { 'ps', '--format', '{{.ID}}' })
  local ids = code == 0 and vim.split(vim.trim(stdout), '\n', { trimempty = true }) or {}
  for _, app in ipairs(M.inspect_many(cfg, ids)) do
    -- rift's own containers mount the other checkout too, at its host path;
    -- they are never the app to bind.
    for _, m in ipairs(app.rift_kind and {} or app.mounts) do
      local checkout = m.type == 'bind' and m.source and other(m.source)
      if checkout then
        lines[#lines + 1] = string.format(
          "`%s` runs another checkout of this repository (%s): `:RiftInit %s` binds it, and rift's "
            .. 'servers read this worktree',
          app.name,
          checkout,
          app.name
        )
        break
      end
    end
  end
  return table.concat(lines, '\n')
end

--- Priority 2: a compose file is present; bind the one running service.
---@param cfg table
---@param root string
---@return table? app
---@return table? err
local function discover_compose(cfg, root)
  local services, err = compose_ps(cfg, root)
  if not services then
    return nil, { kind = 'docker', message = docker.unreachable_message(cfg, err) or err }
  end

  if #services == 0 then
    return nil, { kind = 'none', message = no_services(cfg, root) }
  end

  local running = {}
  for _, svc in ipairs(services) do
    if is_running_state(svc.State) then
      running[#running + 1] = svc
    end
  end

  if #running == 0 then
    return nil,
      {
        kind = 'stopped',
        message = 'rift: compose services exist for this project but none are running; '
          .. 'start one and retry',
        candidates = services,
      }
  end

  if #running > 1 then
    return nil,
      {
        kind = 'ambiguous',
        message = 'rift: multiple running compose services; pick one',
        candidates = running,
      }
  end

  return inspect_and_report(cfg, running[1].ID or running[1].Name)
end

--- Priority 3: no explicit binding, no compose file — match running
--- containers by bind mount.
---@param cfg table
---@param root string
---@return table? app
---@return table? err
local function discover_bind_mount(cfg, root)
  local stdout, code, stderr = docker.run(cfg, { 'ps', '--format', '{{.ID}}' })
  if code ~= 0 then
    return nil,
      {
        kind = 'docker',
        message = docker.unreachable_message(cfg, stderr)
          or (stderr ~= '' and stderr or ('docker ps exited ' .. code)),
      }
  end

  local ids = {}
  for line in vim.gsplit(vim.trim(stdout), '\n', { plain = true, trimempty = true }) do
    ids[#ids + 1] = line
  end

  if #ids == 0 then
    return nil, { kind = 'none', message = 'rift: no running containers found' }
  end

  -- One inspect for all of them; the platform lookup only for the ones that
  -- turn out to be candidates. Never rift's own: another Neovim's servers
  -- for this project mount it too.
  local candidates = {}
  for _, app in ipairs(M.inspect_many(cfg, ids)) do
    if not app.rift_kind and M.project_mount(app, root) then
      with_platform(cfg, app)
      candidates[#candidates + 1] = app
    end
  end

  if #candidates == 0 then
    return nil,
      { kind = 'none', message = string.format('rift: no running container mounts `%s`', root) }
  end

  if #candidates > 1 then
    return nil,
      {
        kind = 'ambiguous',
        message = 'rift: multiple containers mount this project; pick one',
        candidates = candidates,
      }
  end

  return candidates[1], nil
end

--- Re-resolve the container `.rift.json` already names: discovery's
--- priority-1 step on its own, with the compose service looked up again
--- because `docker compose up` gives it a new id.
---
--- `session.connect` calls this rather than `discover`. It must never
--- *choose* a container -- only find the one it was told about -- and this
--- is the only step that cannot pick something new.
---
--- The app comes back as rift's servers see it: when `root` is a worktree
--- and the app mounts another checkout of the repository, its binds are
--- moved onto `root`'s (`worktree.rebase`), and the binds inside the
--- project are spelled as `root` is (`in_root_spelling`).
---@param cfg table
---@param root string
---@return table? app
---@return table? err
function M.resolve(cfg, root)
  local app, err = discover_explicit(cfg, root)
  if app then
    app = worktree.rebase(app, root)
    for _, m in ipairs(app.mounts) do
      if m.type == 'bind' and m.source then
        m.source = in_root_spelling(m.source, root)
      end
    end
  end
  return app, err
end

--- Resolve the app container bound to `root`, in priority order: explicit
--- `.rift.json` binding, compose auto-detect, bind-mount fallback.
---@param cfg table
---@param root string
---@return table? app
---@return table? err `{ kind = "none"|"stopped"|"ambiguous"|"docker", message, candidates? }`
function M.discover(cfg, root)
  local c = cfg.container or {}

  if c.compose_service or c.name or c.id then
    return discover_explicit(cfg, root)
  end

  if has_compose_file(root) then
    return discover_compose(cfg, root)
  end

  return discover_bind_mount(cfg, root)
end

--- The bind mount covering `root` (`root` itself or under it), if any.
--- `nil` is a warning, not an error — the tooling container mounts the
--- project itself regardless.
---@param app table
---@param root string
---@return table? mount
function M.project_mount(app, root)
  for _, m in ipairs(app.mounts) do
    if m.type == 'bind' and m.source and path.under(root, in_root_spelling(m.source, root)) then
      return m
    end
  end
  return nil
end

--- Whether `root` is under a path `engine` shares into its VM by default.
--- Returns `nil` when it is fine, else a message pointing at the fix.
---
--- Only the engines whose defaults are known are judged: Docker Desktop
--- shares a few top-level directories, colima only the home directory.
--- OrbStack shares the whole Mac, Linux has no VM in the way, and an engine
--- rift cannot name gets no guess.
---@param root string
---@param engine string? `docker.engine`
---@return string? warning
function M.shareable(root, engine)
  if vim.fn.has('linux') == 1 then
    return nil
  end

  if engine == 'colima' then
    local home = vim.uv.os_homedir()
    if not home or path.under(root, home) then
      return nil
    end
    return string.format(
      "rift: `%s` is outside colima's default mount, your home directory; unless colima was "
        .. 'started with a `--mount` for it, restart it with one, or move the project',
      root
    )
  end

  if engine ~= 'docker-desktop' then
    return nil
  end

  for _, prefix in ipairs(SHARED_PREFIXES) do
    if path.under(root, prefix) then
      return nil
    end
  end

  return string.format(
    "rift: `%s` is outside Docker Desktop's shared paths; add it under "
      .. 'Settings → Resources → File sharing, or move the project',
    root
  )
end

--- `shareable` for the engine `cfg` reaches. Linux is answered first, so it
--- never waits on a `docker info` whose answer cannot matter.
---@param cfg table
---@param root string
---@return string? warning
function M.share_warning(cfg, root)
  if vim.fn.has('linux') == 1 then
    return nil
  end
  return M.shareable(root, docker.engine(cfg))
end

return M
