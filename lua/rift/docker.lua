--- The one place every `docker` (or `podman`, via `.rift.json`) invocation
--- goes through. No inspect parsing here — see `container.lua`.
local async = require('rift.async')
local log = require('rift.log')

local M = {}

--- Build a docker argv: `{ cfg.docker.bin, ...cfg.docker.args, ... }`.
---@param cfg table
---@param ... string
---@return string[]
function M.argv(cfg, ...)
  local argv = { cfg.docker.bin }
  for _, a in ipairs(cfg.docker.args) do
    argv[#argv + 1] = a
  end
  for _, a in ipairs({ ... }) do
    argv[#argv + 1] = a
  end
  return argv
end

--- An argv as one line, for messages and the log.
---@param argv any
---@return string
function M.describe(argv)
  if type(argv) == 'table' then
    return table.concat(vim.tbl_map(tostring, argv), ' ')
  end
  return tostring(argv)
end

--- Run an already-built argv. The single place a command is run for the
--- container engine, so `run.argv` output (which carries its own
--- `cfg.docker.bin`) goes through the same logging and never throws either.
--- Inside a rift task it yields to the editor while the command runs.
---@param argv string[]
---@param opts { timeout: integer?, cwd: string?, stdin: string?, binary: boolean? }?
---@return string stdout
---@return integer code
---@return string stderr
function M.exec(argv, opts)
  opts = opts or {}
  log.debug('rift.docker: ' .. table.concat(argv, ' '))

  local result, err = async.system(argv, {
    -- A tar stream (`docker cp … -`) is bytes, which `text` would mangle.
    text = not opts.binary,
    timeout = opts.timeout or 10000,
    cwd = opts.cwd,
    stdin = opts.stdin,
  })

  if not result then
    log.debug('rift.docker: failed to run: ' .. tostring(err))
    return '', 1, tostring(err)
  end

  return result.stdout or '', result.code, result.stderr or ''
end

--- How the engine phrases "I could not reach my daemon", lowercased. It
--- differs across docker versions, podman and remote engines, so each is
--- listed; one that is missed falls back to the command's own error.
local DAEMON_PHRASES = {
  'cannot connect to the docker daemon', -- docker CLI, most versions
  'failed to connect to the docker api', -- docker CLI 29
  'is the docker daemon running',
  'error during connect', -- docker over tcp or a named pipe
  'cannot connect to podman',
  'unable to connect to podman',
}

--- Why a docker call failed before it reached any container, from the error
--- it returned: `'cli'` when the engine binary could not be run at all,
--- `'daemon'` when it ran but could not reach its daemon, and nil when the
--- daemon answered and the error is the command's own ("no such object").
---
--- Matched on wording, because that is all a failed CLI call leaves behind.
---@param err string?
---@return 'cli'|'daemon'|nil
function M.unreachable(err)
  err = err or ''
  -- `vim.system` could not spawn the binary: libuv's own error names, which
  -- no daemon message uses.
  if err:find('ENOENT', 1, true) or err:find('EACCES', 1, true) then
    return 'cli'
  end

  local lower = err:lower()
  for _, phrase in ipairs(DAEMON_PHRASES) do
    if lower:find(phrase, 1, true) then
      return 'daemon'
    end
  end
  return nil
end

--- A message for a docker call that failed because of the engine rather
--- than the command, naming what to do about it -- or nil when the command
--- itself failed and its own error is the right thing to show.
---
--- Without this a stopped Docker Desktop reads as "container not found",
--- which sends the developer looking for a container that is fine.
---@param cfg table
---@param err string?
---@return string?
function M.unreachable_message(cfg, err)
  local kind = M.unreachable(err)
  if not kind then
    return nil
  end

  local detail = vim.split(vim.trim(err or ''), '\n', { plain = true })[1] or ''
  if kind == 'cli' then
    return string.format(
      'rift: `%s` could not be run (%s). Install Docker, or set docker.bin in .rift.json to the '
        .. 'engine you use, then run :RiftConnect.',
      cfg.docker.bin,
      detail:match('(E%u+:.*)') or detail
    )
  end
  return string.format(
    "rift: Docker isn't running, or rift cannot reach it (%s). Start it, then run :RiftConnect.",
    detail
  )
end

--- Run a docker command. Never throws, even if the binary is missing.
---@param cfg table
---@param args string[]
---@param opts { timeout: integer?, cwd: string? }?
---@return string stdout
---@return integer code
---@return string stderr
function M.run(cfg, args, opts)
  return M.exec(M.argv(cfg, unpack(args)), opts)
end

--- Follow the engine's `die` and `destroy` events for one container, in the
--- background, until the returned handle is killed or the CLI exits.
---
--- The events come out as JSON lines because `{{.Status}}`, the obvious
--- format, is gone from the event type in current Docker. The action sits
--- under `Action`, or under `status` in what older engines and podman print.
--- A line that is not an event object is skipped.
---
--- Both callbacks run scheduled, never in a fast context, and `on_exit` also
--- follows a `kill`: a caller that stopped the process on purpose has to
--- recognise its own exit.
---@param cfg table
---@param id string the full container id; a short one matches nothing
---@param on_action fun(action: string)
---@param on_exit fun(code: integer, stderr: string)
---@return vim.SystemObj? handle
---@return string? err when the binary could not be run
function M.events(cfg, id, on_action, on_exit)
  local argv = M.argv(
    cfg,
    'events',
    '--filter',
    'container=' .. id,
    '--filter',
    'event=die',
    '--filter',
    'event=destroy',
    '--format',
    '{{json .}}'
  )
  log.debug('rift.docker: ' .. table.concat(argv, ' '))

  -- A chunk can end mid-line and can hold several lines.
  local pending = ''
  local ok, handle = pcall(vim.system, argv, {
    text = true,
    stdout = function(_, data)
      if not data then
        return
      end
      pending = pending .. data
      local lines = vim.split(pending, '\n', { plain = true })
      pending = table.remove(lines)
      for _, line in ipairs(lines) do
        local decoded_ok, event = pcall(vim.json.decode, line)
        local action = decoded_ok and type(event) == 'table' and (event.Action or event.status)
        if type(action) == 'string' then
          vim.schedule(function()
            on_action(action)
          end)
        end
      end
    end,
  }, function(result)
    vim.schedule(function()
      on_exit(result.code, result.stderr or '')
    end)
  end)

  if not ok then
    return nil, tostring(handle)
  end
  return handle, nil
end

--- `docker ps` as rows of fields.
---
--- `fields` are Go template expressions (`'.ID'`, `'.Label "rift.session"'`)
--- and come back tab-split in that order, one row per container; a field
--- the daemon leaves empty is `''`, never nil. `filters` are `docker ps
--- --filter` values. An error is an empty list: callers have nothing useful
--- to do with a `ps` that failed beyond carrying on.
---@param cfg table
---@param opts { fields: string[], filters: string[]?, all: boolean?, timeout: integer? }
---@return string[][] rows
function M.ps(cfg, opts)
  local args = { 'ps' }
  if opts.all then
    args[#args + 1] = '-a'
  end
  for _, filter in ipairs(opts.filters or {}) do
    vim.list_extend(args, { '--filter', filter })
  end
  local template = {}
  for _, field in ipairs(opts.fields) do
    template[#template + 1] = '{{' .. field .. '}}'
  end
  vim.list_extend(args, { '--format', table.concat(template, '\t') })

  local stdout, code = M.run(cfg, args, { timeout = opts.timeout })
  if code ~= 0 then
    return {}
  end

  local rows = {}
  for line in vim.gsplit(vim.trim(stdout), '\n', { plain = true, trimempty = true }) do
    local fields = vim.split(line, '\t', { plain = true })
    if fields[1] and fields[1] ~= '' then
      for i = 1, #opts.fields do
        fields[i] = fields[i] or ''
      end
      rows[#rows + 1] = fields
    end
  end
  return rows
end

--- Run a docker command and decode its stdout as JSON. Handles both a
--- single JSON value and newline-delimited JSON objects (some docker/compose
--- versions emit NDJSON for `--format json`).
---@param cfg table
---@param args string[]
---@param opts { timeout: integer?, cwd: string? }?
---@return any? decoded
---@return string? err
function M.json(cfg, args, opts)
  local stdout, code, stderr = M.run(cfg, args, opts)
  if code ~= 0 then
    return nil, (stderr ~= '' and stderr or ('docker exited ' .. code))
  end
  return M.decode(stdout)
end

--- Decode docker stdout as JSON: a single value, or NDJSON objects.
---@param stdout string
---@return any? decoded
---@return string? err
function M.decode(stdout)
  local trimmed = vim.trim(stdout)
  if trimmed == '' then
    return nil, 'empty output'
  end

  local ok, decoded = pcall(vim.json.decode, trimmed)
  if ok then
    return decoded, nil
  end

  local items = {}
  for line in vim.gsplit(trimmed, '\n', { plain = true, trimempty = true }) do
    local line_ok, obj = pcall(vim.json.decode, line)
    if not line_ok then
      return nil, 'failed to decode docker output: ' .. tostring(obj)
    end
    items[#items + 1] = obj
  end

  if #items == 0 then
    return nil, 'failed to decode docker output'
  end

  return items, nil
end

--- Whether the docker CLI can reach a daemon, the version it reports and
--- what it wrote to stderr, for a message when it cannot.
---@param cfg table
---@return boolean ok
---@return string version
---@return string stderr
function M.available(cfg)
  local out, code, stderr = M.run(
    cfg,
    { 'version', '--format', '{{.Server.Version}}' },
    { timeout = 5000 }
  )
  return code == 0, vim.trim(out), vim.trim(stderr)
end

--- What picks the daemon: the binary, its args (`docker.args` may name a
--- context), and the two variables the CLI reads, `DOCKER_HOST` and
--- `DOCKER_CONTEXT`. What rift learns about a daemon is kept per key.
---@param cfg table
---@return string
local function daemon_key(cfg)
  return table.concat({
    cfg.docker.bin,
    table.concat(cfg.docker.args, ' '),
    vim.env.DOCKER_HOST or '',
    vim.env.DOCKER_CONTEXT or '',
  }, '\0')
end

local endpoints = {}

--- Where the CLI's daemon is: `DOCKER_HOST` when set, else the current
--- context's endpoint. `''` when neither says (a CLI without contexts, such
--- as podman's, reaches its default socket).
---
--- Asked once per `daemon_key`: a session's servers all run against the
--- answer it got first.
---@param cfg table
---@return string endpoint
function M.endpoint(cfg)
  local host = vim.env.DOCKER_HOST
  local key = daemon_key(cfg)
  if endpoints[key] then
    return endpoints[key]
  end

  if not host or host == '' then
    local out, code = M.run(
      cfg,
      { 'context', 'inspect', '--format', '{{.Endpoints.docker.Host}}' },
      { timeout = 5000 }
    )
    host = code == 0 and vim.trim(out) or ''
  end
  endpoints[key] = host
  return host
end

--- Why rift cannot use this engine, when its daemon is on another machine:
--- every mount rift makes is a path on this one. nil when the daemon is
--- local, which is what a unix socket, a named pipe and loopback tcp are.
--- colima, Docker Desktop, rootless docker and podman machine all present
--- one of those, even though their daemon runs in a VM that shares the
--- filesystem.
---@param cfg table
---@return string?
function M.remote(cfg)
  local host = M.endpoint(cfg)
  if not (host:match('^tcp://') or host:match('^ssh://')) then
    return nil
  end
  -- `tcp://localhost:2375`, not `tcp://localhost.example.com`.
  local name = host:match('^tcp://([^/:]+)') or host:match('^tcp://(%[::1%])')
  if name == '127.0.0.1' or name == 'localhost' or name == '[::1]' then
    return nil
  end
  return string.format(
    "rift: the docker engine at %s is remote, and rift bind-mounts this machine's files into "
      .. 'every tooling container, which a remote daemon cannot see. Use a local engine, or a '
      .. 'checkout on that host with a Neovim running there.',
    host
  )
end

--- Which desktop engine a daemon is, from what `docker info` says about
--- itself: its `OperatingSystem` and `Name`. `docker-desktop`, `orbstack`,
--- `colima`, or nil for anything else -- a native engine, rootless docker,
--- podman -- which has no VM of its own to give advice about.
---@param os_name string? `{{.OperatingSystem}}`
---@param name string? `{{.Name}}`
---@return string?
function M.engine_of(os_name, name)
  os_name, name = os_name or '', name or ''
  if os_name == 'Docker Desktop' or name == 'docker-desktop' then
    return 'docker-desktop'
  end
  if os_name == 'OrbStack' or name == 'orbstack' then
    return 'orbstack'
  end
  -- A colima profile other than the default is `colima-<profile>`.
  if name == 'colima' or name:match('^colima%-') then
    return 'colima'
  end
  return nil
end

local engines = {}

--- `engine_of` for the daemon `cfg` reaches. Asked once per `daemon_key`,
--- like `endpoint`; nil when the daemon does not answer.
--- Only an answer is kept: an engine still starting when Neovim did is
--- asked again next time.
---@param cfg table
---@return string?
function M.engine(cfg)
  local key = daemon_key(cfg)
  if engines[key] == nil then
    local out, code = M.run(
      cfg,
      { 'info', '--format', '{{.OperatingSystem}}\t{{.Name}}' },
      { timeout = 5000 }
    )
    if code ~= 0 then
      return nil
    end
    -- Not trimmed whole: an empty first field would take the second's place.
    local fields = vim.split((out or ''):gsub('%s+$', ''), '\t', { plain = true })
    engines[key] = M.engine_of(vim.trim(fields[1] or ''), vim.trim(fields[2] or '')) or false
  end
  return engines[key] or nil
end

--- The CPU architecture a `docker version` answer names, in Docker's own
--- spelling (`amd64`, `arm64`), or nil for anything rift has no build for.
--- Engines report Go's GOARCH; the kernel's spelling is accepted too.
---@param raw string?
---@return string?
function M.arch_of(raw)
  raw = vim.trim(raw or ''):lower()
  if raw == 'amd64' or raw == 'x86_64' then
    return 'amd64'
  end
  if raw == 'arm64' or raw == 'aarch64' then
    return 'arm64'
  end
  return nil
end

local engine_archs = {}

--- The architecture of the daemon's own CPU: what a container runs natively,
--- whatever platform its image was built for. On Apple Silicon this is
--- `arm64` even for the `linux/amd64` containers rift advises, which is why
--- the native clangd (RIFT-11) chooses by it and not by the image.
---
--- One `docker version` per `daemon_key` per session, like `engine`; only an
--- answer is kept, so an engine still starting is asked again next time.
--- nil when the daemon does not answer or names an architecture rift has no
--- build for.
---@param cfg table
---@return string? arch `amd64` or `arm64`
function M.engine_arch(cfg)
  local key = daemon_key(cfg)
  if engine_archs[key] == nil then
    local out, code = M.run(cfg, { 'version', '--format', '{{.Server.Arch}}' }, { timeout = 5000 })
    if code ~= 0 then
      return nil
    end
    engine_archs[key] = M.arch_of(out) or false
  end
  return engine_archs[key] or nil
end

return M
