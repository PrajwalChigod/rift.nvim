--- The one place a `docker run` argv is assembled. Every phase (LSP, DAP,
--- NeoTest) starts its server as PID 1 of a throwaway container cloned from
--- the app container's inspect table; this module turns that clone spec into
--- an argv and writes the env file it points at.
local docker = require('rift.docker')
local log = require('rift.log')

local M = {}

--- Where the host cache is mounted inside every tooling container. The one
--- definition: `provision` re-exports it for the delivery kinds.
M.RIFT_BIN = '/opt/rift'
local RIFT_BIN = M.RIFT_BIN

local DEFAULT_PATH = '/usr/local/bin:/usr/bin:/bin'

--- A probe is a one-shot container: bounded, so a wedged image cannot hang
--- the editor on the attach path.
local PROBE_TIMEOUT_MS = 10000

--- Root of rift's host cache. A function so tests can redirect it.
---@return string
function M.cache_dir()
  return vim.fn.stdpath('cache') .. '/rift'
end

--- `mkdir -p` that survives another process creating the same directories
--- at the same moment -- two Neovims on a cold cache. Vim's checks each
--- component, then creates it, and raises E739 when it loses that race; the
--- component is then there, so trying again goes on past it.
---@param dir string
function M.mkdir(dir)
  for _ = 1, 5 do
    local ok, err = pcall(vim.fn.mkdir, dir, 'p')
    if vim.fn.isdirectory(dir) == 1 then
      return
    end
    if not ok and not tostring(err):find('E739', 1, true) then
      error(err, 0)
    end
  end
  vim.fn.mkdir(dir, 'p')
end

--- Host dir bind-mounted read-only at `/opt/rift`, for the **image's**
--- platform rather than the host's: on Apple Silicon a `linux/amd64` image
--- under Rosetta needs amd64 binaries. An image whose platform could not be
--- read gets its own directory instead of a guess, so a wrong binary is
--- never handed to a container. `provision.ensure` is what refuses an
--- unsupported platform; a probe only needs the path to exist.
---@param app table from `container.inspect`
---@return string
function M.bin_mount(app)
  local platform = (app.platform or ''):gsub('/', '-')
  if platform == '' then
    platform = 'unknown'
  end
  local dir = M.cache_dir() .. '/bin/' .. platform
  M.mkdir(dir)
  return dir
end

--- `s` restricted to `[a-zA-Z0-9_.-]`, the charset docker accepts in a
--- container name; every other byte becomes `-`. Also what keeps a project
--- basename safe as a cache directory segment.
---@param s string
---@return string
function M.sanitise(s)
  return (s:gsub('[^%w_.%-]', '-'))
end

--- What each container rift starts is for, as its `rift.kind` label says.
local KINDS = { 'lsp', 'dap', 'test', 'probe', 'build' }

--- Six random hex chars from the OS. Not `math.random`: Neovim never seeds
--- it, so every Neovim would draw the same sequence.
---@return string
local function nonce()
  local bytes = assert(vim.uv.random(3))
  return (bytes:gsub('.', function(c)
    return string.format('%02x', c:byte())
  end))
end

--- One id per Neovim, drawn once. The pid alone is not enough to tell a
--- container's Neovim is still this one: after a reboot, or in another pid
--- namespace, the same pid comes round again.
local session_nonce = nonce()

--- The `rift.session` label of every container this Neovim starts:
--- `<pid>-<nonce>`. The reaper reads the pid back from the front.
---@return string
function M.session_label()
  return string.format('%d-%s', vim.fn.getpid(), session_nonce)
end

--- Container name for `server` in `project`:
--- `rift-<project>-<server>-<pid>-<nonce>`, restricted to `[a-zA-Z0-9_.-]`
--- and starting alphanumerically, as docker requires.
---
--- Never the same twice. A client that is stopped does not wait for its
--- container, so a replacement of the same name could find the old one still
--- there and fail to start; and a health check's probes run while a
--- background connect's do. Only the prefix up to the server is a promise
--- (see `rift-containers` in the help): whoever needs a name later reads it
--- from where it was recorded, never rebuilds it.
---@param project string host path of the project
---@param server string
---@return string
function M.name(project, server)
  local base = vim.fs.basename(vim.fs.normalize(project))
  local name = string.format(
    'rift-%s-%s-%d-%s',
    M.sanitise(base),
    M.sanitise(server),
    vim.fn.getpid(),
    nonce()
  )
  if not name:match('^%w') then
    name = 'r' .. name
  end
  return name
end

--- The container name an `argv` from `M.argv` runs under, or nil for
--- anything else.
---@param argv any
---@return string?
function M.name_of(argv)
  if type(argv) ~= 'table' then
    return nil
  end
  for i = 1, #argv - 1 do
    if argv[i] == '--name' then
      return argv[i + 1]
    end
  end
  return nil
end

--- The labels every container rift starts carries, so it can be found again
--- without its name: which project, which Neovim on which host, and what it
--- is for. `rift-containers` in the help is the contract.
---@param project string host path of the project
---@param kind string one of `KINDS`
---@return string[] argv fragment
local function labels(project, kind)
  if not vim.tbl_contains(KINDS, kind) then
    error(
      string.format(
        'rift.run: spec.kind must be one of %s, got %s',
        table.concat(KINDS, ', '),
        vim.inspect(kind)
      )
    )
  end
  return {
    '--label',
    'rift.project=' .. project,
    '--label',
    'rift.session=' .. M.session_label(),
    '--label',
    'rift.host=' .. (vim.uv.os_gethostname() or 'unknown'),
    '--label',
    'rift.kind=' .. kind,
  }
end

--- Split one `KEY=value` env line. A bare `KEY` (docker allows it, meaning
--- "inherit from the client") has no value on the daemon side; treat it as
--- empty so the file stays well-formed.
---@param line string
---@return string key
---@return string value
local function split_env(line)
  local key, value = line:match('^([^=]*)=(.*)$')
  if key then
    return key, value
  end
  return line, ''
end

--- Merge env sources into an ordered `{ { key, value }, ... }` list.
--- Later sources override earlier ones; a key keeps its first position so
--- the file stays stable between connects.
---@param app_env string[] `KEY=value` lines from `.Config.Env`
---@param extra table<string, string>? adapter additions
---@return { [1]: string, [2]: string }[]
local function merge_env(app_env, extra)
  local order, values = {}, {}
  local function set(key, value)
    if values[key] == nil then
      order[#order + 1] = key
    end
    values[key] = value
  end

  for _, line in ipairs(app_env or {}) do
    if line ~= '' and not vim.startswith(line, '#') then
      set(split_env(line))
    end
  end

  local extra_keys = vim.tbl_keys(extra or {})
  table.sort(extra_keys)
  for _, key in ipairs(extra_keys) do
    set(key, tostring(extra[key]))
  end

  -- Cached binaries in /opt/rift must win over whatever the image ships.
  local path = values.PATH
  if path == nil or path == '' then
    path = DEFAULT_PATH
  end
  if path ~= RIFT_BIN and not vim.startswith(path, RIFT_BIN .. ':') then
    path = RIFT_BIN .. ':' .. path
  end
  set('PATH', path)

  local merged = {}
  for _, key in ipairs(order) do
    merged[#merged + 1] = { key, values[key] }
  end
  return merged
end

--- Write `content` to `path` atomically with mode 600: the temp file is
--- created 600, so the secrets in it are never world-readable, even briefly.
---@param path string
---@param content string
---@return boolean ok
---@return string? err
local function write_private(path, content)
  local tmp = string.format('%s.tmp.%d', path, vim.fn.getpid())
  local fd, err = vim.uv.fs_open(tmp, 'w', 384) -- 0600
  if not fd then
    return false, err
  end
  local _, werr = vim.uv.fs_write(fd, content)
  vim.uv.fs_close(fd)
  if werr then
    vim.uv.fs_unlink(tmp)
    return false, werr
  end
  -- umask does not apply to fs_chmod, so this pins the mode regardless.
  vim.uv.fs_chmod(tmp, 384)
  local _, rerr = vim.uv.fs_rename(tmp, path)
  if rerr then
    vim.uv.fs_unlink(tmp)
    return false, rerr
  end
  return true, nil
end

--- `<basename>-<sha256 prefix>` of a project root: the segment every
--- per-project directory in the cache is keyed by. The basename is for a
--- human reading `du` or `docker inspect`; the digest is what makes it
--- unique, since two checkouts may share a name.
---@param root string host project path
---@return string
function M.project_key(root)
  return string.format(
    '%s-%s',
    M.sanitise(vim.fs.basename(vim.fs.normalize(root))),
    vim.fn.sha256(root):sub(1, 12)
  )
end

--- Where the env files for `root` live: `<cache>/env/<project-key>`, or the
--- subdirectory for one container when `app_id` is given. Keyed by project
--- so `:RiftCleanup` can remove every one of them, and by container so a
--- connect can drop those of a container the project is no longer bound to.
---@param root string host project path
---@param app_id string?
---@return string
function M.env_dir(root, app_id)
  local dir = string.format('%s/env/%s', M.cache_dir(), M.project_key(root))
  if app_id then
    dir = dir .. '/' .. app_id:sub(1, 12)
  end
  return dir
end

--- Write `opts.server`'s env file for `app` (its `.Config.Env` plus `extra`)
--- and return its path. Env never goes on argv: `.Config.Env` carries
--- secrets and argv is visible in `ps`. `argv()` calls this; callers do not.
---
--- One file per server, never shared. Docker reads the file only when the
--- container starts -- lazily on a matching `FileType`, and again on every
--- restart -- so a shared file would start a server with whatever the last
--- writer left in it: another server's `extra`, or a probe's none.
---@param _cfg table unused today; reserved so the signature matches `argv`
---@param app table from `container.inspect`
---@param extra table<string, string>?
---@param opts { project: string, server: string }
---@return string path
function M.envfile(_cfg, app, extra, opts)
  if not (opts and opts.project and opts.server) then
    error('rift.run: envfile needs opts.project and opts.server')
  end
  local dir = M.env_dir(opts.project, app.id)
  M.mkdir(dir)
  local path = dir .. '/' .. M.sanitise(opts.server)

  local lines = {}
  for _, kv in ipairs(merge_env(app.env, extra)) do
    lines[#lines + 1] = kv[1] .. '=' .. kv[2]
  end

  local ok, err = write_private(path, table.concat(lines, '\n') .. '\n')
  if not ok then
    error(string.format('rift: failed to write env file %s: %s', path, err))
  end
  return path
end

--- Probe answers kept between sessions: one file per project and container,
--- beside that container's env files (a dot keeps it from ever being one).
--- So a recreate prunes it with them (`session`'s `prune_env`) and
--- `:RiftCleanup` removes it with them, and nothing else has to know.
local ANSWERS = 'probes.json'

--- Whether a probe's exit code is the image's answer: anything but docker
--- failing to run it (125) or the timeout (124). An answer that is not the
--- image's is never saved -- a later session asks again.
---@param code integer?
---@return boolean
function M.answered(code)
  return code ~= nil and code ~= 124 and code ~= 125
end

---@param root string
---@param app table
---@return string? path nil when there is nothing to key the answers on
local function answers_path(root, app)
  -- `provision` falls back to the cache directory when it has no project;
  -- answers saved there would belong to no project and never be cleaned up.
  if type(app) ~= 'table' or not app.id or not app.image or root == M.cache_dir() then
    return nil
  end
  return M.env_dir(root, app.id) .. '/' .. ANSWERS
end

--- The answers saved for `image`. An unreadable file, or one written for
--- another image -- a snapshot keeps the container id and changes the image
--- -- is no answers.
---@param path string
---@param image string
---@return table<string, string>
local function read_answers(path, image)
  local fd = io.open(path, 'r')
  if not fd then
    return {}
  end
  local body = fd:read('*a')
  fd:close()

  local ok, decoded = pcall(vim.json.decode, body)
  if not ok or type(decoded) ~= 'table' or decoded.image ~= image then
    return {}
  end
  return type(decoded.answers) == 'table' and decoded.answers or {}
end

--- What a probe of `app` found under `key` in an earlier session, or nil.
---
--- For answers that hold as long as the container and its image do: a
--- binary on the image's `PATH`, its C library. A probe container costs
--- 130-280 ms, and the same question asked on every start adds up.
---@param root string host project path
---@param app table from `container.inspect`
---@param key string
---@return string?
function M.recall(root, app, key)
  local path = answers_path(root, app)
  if not path then
    return nil
  end
  local value = read_answers(path, app.image)[key]
  return type(value) == 'string' and value or nil
end

--- Save `value` under `key` for `app`, for `recall` in a later session.
--- Best effort: a write that fails costs that session's probe again, not
--- the attach.
---@param root string host project path
---@param app table from `container.inspect`
---@param key string
---@param value string
function M.remember(root, app, key, value)
  local path = answers_path(root, app)
  if not path then
    return
  end
  local answers = read_answers(path, app.image)
  answers[key] = value

  local ok, err = pcall(M.mkdir, vim.fs.dirname(path))
  if ok then
    ok, err = write_private(path, vim.json.encode({ image = app.image, answers = answers }))
  end
  if not ok then
    log.debug(string.format('rift: could not save %s: %s', path, tostring(err)))
  end
end

--- Drop the answers saved for every container of `root`.
---@param root string host project path
function M.forget_answers(root)
  for _, file in ipairs(vim.fn.glob(M.env_dir(root) .. '/*/' .. ANSWERS, true, true)) do
    vim.fn.delete(file)
  end
end

--- Build the argv for a one-shot **builder** container: an arbitrary image,
--- run to produce an artifact for the host cache.
---
--- The second shape of container rift starts, and the reason it is here
--- rather than in `provision/`: the rule is that no module outside this one
--- assembles `docker run` flags, and a builder is still a `docker run`.
---
--- It is deliberately *not* a clone of the app container. It runs a
--- different image, and inheriting the app's environment would be actively
--- wrong -- a `GOFLAGS=-mod=vendor` meant for the app would break a build of
--- a server that has nothing to do with it. So env goes on argv here
--- (`-e K=V`) rather than through an env file: these are rift's own build
--- variables, and nothing secret passes through them.
---
--- `--platform` is what makes the artifact match the *app image's*
--- architecture rather than the host's, so a `linux/amd64` image on an
--- M-series Mac gets an amd64 binary. Cross-compiling with `GOOS`/`GOARCH`
--- instead would be faster, but `go install` refuses to write a
--- cross-compiled binary to `GOBIN`, so the builder has to be the target
--- platform itself.
---
--- Labelled like a tooling container so the stray reaper finds it if Neovim
--- dies mid-build.
---@param cfg table from `config.load`
---@param spec table
---  `image`, `entrypoint`, `project`, `name` and `kind` (`build`) are
---  required; `platform`,
---  `args` (string[]), `env` (table<string, string>) and `mounts`
---  (`{ source, destination, readonly? }[]`) are optional.
---@return string[] argv
function M.builder_argv(cfg, spec)
  for _, key in ipairs({ 'image', 'entrypoint', 'project', 'name' }) do
    if spec[key] == nil or spec[key] == '' then
      error('rift.run: builder spec.' .. key .. ' is required')
    end
  end

  local argv = { cfg.docker.bin }
  vim.list_extend(argv, cfg.docker.args or {})
  vim.list_extend(argv, {
    'run',
    '--rm',
    '--init',
    '--name',
    spec.name,
  })
  vim.list_extend(argv, labels(spec.project, spec.kind))

  if spec.platform and spec.platform ~= '' then
    vim.list_extend(argv, { '--platform', spec.platform })
  end

  -- The artifact must be owned by the user running Neovim: a root-owned
  -- file in the cache is one the next step cannot chmod or replace.
  local uid = vim.uv.getuid and vim.uv.getuid()
  local gid = vim.uv.getgid and vim.uv.getgid()
  if uid and gid then
    vim.list_extend(argv, { '--user', string.format('%d:%d', uid, gid) })
  end

  local keys = vim.tbl_keys(spec.env or {})
  table.sort(keys)
  for _, key in ipairs(keys) do
    vim.list_extend(argv, { '-e', key .. '=' .. tostring(spec.env[key]) })
  end

  for _, mount in ipairs(spec.mounts or {}) do
    local bind = mount.source .. ':' .. mount.destination
    if mount.readonly then
      bind = bind .. ':ro'
    end
    vim.list_extend(argv, { '-v', bind })
  end

  vim.list_extend(argv, { '--entrypoint', spec.entrypoint })
  argv[#argv + 1] = spec.image
  vim.list_extend(argv, spec.args or {})

  return argv
end

--- `docker create` of a container that is never started: something to
--- `docker cp` into a volume through, from the app's own image, so it needs
--- no shell or `tar` there. Labelled like a builder, so it can be found if
--- Neovim dies before removing it.
---@param cfg table
---@param spec { image: string, project: string, name: string,
---  mounts: { volume: string, destination: string }[] }
---@return string[] argv
function M.create_argv(cfg, spec)
  local argv = { cfg.docker.bin }
  vim.list_extend(argv, cfg.docker.args or {})
  vim.list_extend(argv, { 'create', '--name', spec.name })
  vim.list_extend(argv, labels(spec.project, 'build'))
  for _, mount in ipairs(spec.mounts or {}) do
    vim.list_extend(argv, { '-v', mount.volume .. ':' .. mount.destination })
  end
  -- An image with no default command (distroless) refuses a create without
  -- one; it never runs.
  vim.list_extend(argv, { '--entrypoint', '/rift-never-runs', spec.image })
  return argv
end

--- Create, as the developer, the directories the app's volumes and binds
--- below `moved` mount on in its new source. The daemon creates a missing
--- mountpoint itself, and a native Linux daemon does it as root, inside the
--- developer's checkout. The other checkout has them already: the app's own
--- start made them there.
---@param app table
---@param moved table a bind `worktree.rebase` moved
local function make_mountpoints(app, moved)
  if vim.fn.isdirectory(moved.source) == 0 then
    return
  end
  for _, m in ipairs(app.mounts or {}) do
    local nested = type(m.destination) == 'string'
      and vim.startswith(m.destination, moved.destination .. '/')
    local dir = m.type == 'volume' or (m.type == 'bind' and vim.fn.isdirectory(m.source) == 1)
    if nested and dir then
      local mountpoint = moved.source .. m.destination:sub(#moved.destination + 1)
      if vim.fn.isdirectory(mountpoint) == 0 then
        -- Best effort: if it cannot be made, the daemon makes it as before.
        pcall(M.mkdir, mountpoint)
      end
    end
  end
end

---@param spec table
local function validate(spec)
  for _, key in ipairs({ 'app', 'project', 'entrypoint', 'name', 'bin_mount', 'server' }) do
    if spec[key] == nil or spec[key] == '' then
      error('rift.run: spec.' .. key .. ' is required')
    end
  end
  if type(spec.app.id) ~= 'string' or spec.app.id == '' then
    error('rift.run: spec.app.id is required')
  end
  if type(spec.app.image) ~= 'string' or spec.app.image == '' then
    error('rift.run: spec.app.image is required (the image ID from docker inspect)')
  end
end

--- Build the `docker run` argv for a tooling container cloned from
--- `spec.app`. Writes the env file as a side effect.
---
--- Never passes `-t` (a TTY corrupts protocol framing and merges stderr into
--- stdout) and always passes `--init` (the server is PID 1 and needs a real
--- init for signals and zombies).
---@param cfg table from `config.load`
---@param spec table
---  `app` (from `container.inspect`), `project` (host path), `entrypoint`,
---  `name`, `bin_mount`, `server` (the short name whose env file this
---  is: the adapter name for LSP) and `kind` (`lsp`, `dap`, `test` or
---  `probe`) are required; `args` (string[]), `env`
---  (table<string, string>), `extra_mounts`
---  (`{ volume | source | image_path, dst, readonly? }[]`) and
---  `share_pid` (boolean, or `'plain'` for no `SYS_PTRACE`) are optional.
---@return string[] argv
function M.argv(cfg, spec)
  validate(spec)
  local app = spec.app
  local project = spec.project
  -- Before the env file is written: a spec that is refused leaves nothing.
  local label_args = labels(project, spec.kind)
  local envfile = M.envfile(cfg, app, spec.env, { project = project, server = spec.server })

  local argv = {
    cfg.docker.bin,
  }
  vim.list_extend(argv, cfg.docker.args or {})
  vim.list_extend(argv, {
    'run',
    '--rm',
    '-i',
    '--init',
    '--name',
    spec.name,
  })
  vim.list_extend(argv, label_args)
  vim.list_extend(argv, {
    '--entrypoint',
    spec.entrypoint,
    '--volumes-from',
    app.id,
  })

  -- `--volumes-from` works on a stopped container; `--network container:`
  -- does not (the daemon refuses to join a namespace that does not exist).
  -- A stopped app still gives LSP its image, env and volumes, so drop only
  -- the network share rather than failing outright. Compose DNS is gone
  -- until it runs again; DAP attach was never possible against it anyway.
  if app.running ~= false then
    vim.list_extend(argv, { '--network', 'container:' .. app.id })
  end

  vim.list_extend(argv, { '--env-file', envfile })

  if app.user and app.user ~= '' then
    vim.list_extend(argv, { '--user', app.user })
  end

  if spec.share_pid then
    vim.list_extend(argv, { '--pid', 'container:' .. app.id })
    -- `'plain'` is for a debugger the app reads files of through `/proc`:
    -- the kernel refuses that to a process with fewer capabilities.
    if spec.share_pid ~= 'plain' then
      vim.list_extend(argv, { '--cap-add', 'SYS_PTRACE' })
    end
  end

  vim.list_extend(argv, {
    '-v',
    project .. ':' .. project,
    '-w',
    project,
    '-v',
    spec.bin_mount .. ':' .. RIFT_BIN .. ':ro',
  })

  -- The app's binds that `worktree.rebase` moved from another checkout onto
  -- this one. An explicit `-v` at a destination replaces the mount
  -- `--volumes-from` brings there, and the app's volumes below it
  -- (`/src/build`) still mount on top (both verified 2026-11-19, Docker
  -- 29.8). The read-only flag is the app's own.
  for _, m in ipairs(app.mounts or {}) do
    if m.moved_from and m.destination ~= project then
      make_mountpoints(app, m)
      local bind = m.source .. ':' .. m.destination
      if m.rw == false then
        bind = bind .. ':ro'
      end
      vim.list_extend(argv, { '-v', bind })
    end
  end

  -- Mounts an adapter needs on top of the clone. Each is
  -- `{ volume | source, dst, readonly? }` -- a named volume, or a host path.
  --
  -- The case this exists for: a `node_modules` that is not part of the
  -- project's bind mount. Path parity mounts the project at its host path,
  -- but a `node_modules` volume arrives at the *app's* path
  -- (`/app/node_modules`) and a `node_modules` bind lives at some other host
  -- path entirely -- so a server rooted at the host path sees an empty
  -- directory where the dependencies should be. Mounting the same source a
  -- second time at the host-path location fixes it daemon-side, with nothing
  -- added to the repo.
  --
  -- `readonly` mirrors how the app container has it. rift must never hand a
  -- tooling container more access to the developer's data than the app
  -- itself has.
  for _, mount in ipairs(spec.extra_mounts or {}) do
    local source = mount.volume or mount.source
    if source and mount.dst then
      local bind = source .. ':' .. mount.dst
      if mount.readonly then
        bind = bind .. ':ro'
      end
      vim.list_extend(argv, { '-v', bind })
    elseif mount.image_path and mount.dst then
      -- A directory of the app's own image, read-only, somewhere else: the
      -- `node_modules` an image was built with, beside the host's source.
      -- Docker 28 or newer.
      M.mkdir(mount.dst)
      vim.list_extend(argv, {
        '--mount',
        string.format(
          'type=image,source=%s,image-subpath=%s,target=%s',
          app.image,
          (mount.image_path:gsub('^/', '')),
          mount.dst
        ),
      })
    end
  end

  vim.list_extend(argv, vim.tbl_get(cfg, 'run', 'extra_args') or {})

  argv[#argv + 1] = app.image
  vim.list_extend(argv, spec.args or {})

  return argv
end

--- Run `entrypoint args...` in a one-shot tooling container cloned from
--- `app` and return its stdout.
---
--- Docker itself answers before anything in the image runs: **127** when the
--- entrypoint does not exist, **126** when it is not executable. That is the
--- whole mechanism behind toolchain introspection, the adapters' `requires`
--- preflight and the libc probe, so it lives beside `argv` rather than in
--- any one of those callers.
---@param cfg table from `config.load`
---@param app table from `container.inspect`
---@param root string host project path
---@param entrypoint string
---@param args string[]?
---@param opts { bin_mount: string?, timeout: integer?, name: string?, extra_mounts: table[]?,
---  env: table<string, string>? }? `env` goes into the probe's own env file,
---  over the app's
---@return string? stdout
---@return string? err `"missing"` (127), `"not-executable"` (126), else stderr
---@return integer? code docker's own exit code, for callers that need to
---  tell "the entrypoint ran and failed" from "docker could not run it"
---@return string? stderr trimmed, whatever the code: a dynamic loader that
---  cannot find a library also exits 127, and only its message says so
function M.probe(cfg, app, root, entrypoint, args, opts)
  opts = opts or {}

  -- A file of its own, so a probe never rewrites a server's. Probes run side
  -- by side, so one with env of its own gets a file named by that env: a
  -- plain probe rewriting a shared file before docker read it would start
  -- this one without it.
  local server = 'probe'
  if opts.env and next(opts.env) then
    local keys = vim.tbl_keys(opts.env)
    table.sort(keys)
    local lines = {}
    for _, key in ipairs(keys) do
      lines[#lines + 1] = key .. '=' .. tostring(opts.env[key])
    end
    server = 'probe-' .. vim.fn.sha256(table.concat(lines, '\n')):sub(1, 12)
  end

  local argv = M.argv(cfg, {
    app = app,
    project = root,
    entrypoint = entrypoint,
    args = args or {},
    name = opts.name or M.name(root, 'probe-' .. vim.fs.basename(entrypoint)),
    env = opts.env,
    server = server,
    kind = 'probe',
    -- A probe reads nothing from `/opt/rift`, but `argv` always mounts it.
    bin_mount = opts.bin_mount or M.bin_mount(app),
    -- A probe that asks about the project's dependencies has to see them
    -- where the server will: JavaScript's `node_modules` is often on a
    -- volume that only arrives through an extra mount.
    extra_mounts = opts.extra_mounts,
  })

  local stdout, code, stderr = docker.exec(argv, { timeout = opts.timeout or PROBE_TIMEOUT_MS })
  stderr = vim.trim(stderr or '')
  if code == 0 then
    return stdout, nil, code, stderr
  end
  if code == 127 then
    return nil, 'missing', code, stderr
  end
  if code == 126 then
    return nil, 'not-executable', code, stderr
  end

  return nil, (stderr ~= '' and stderr or ('probe exited ' .. code)), code, stderr
end

return M
