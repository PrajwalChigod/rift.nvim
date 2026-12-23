--- `:checkhealth rift` -- the substrate: the host tools downloads need,
--- docker, the binding, the project's reachability from the daemon, and
--- containers left behind.
---
--- Scoped, not aggregated: this never runs the LSP checks. `:checkhealth
--- rift.lsp` is a separate report because "is docker there" and "is ty's
--- binary in the cache" are answered by different people on different days.
---
--- Nothing here changes anything. Strays are counted, not removed; that is
--- `:RiftConnect`'s job and it says so.
local adapters = require('rift.adapters.lsp')
local config = require('rift.config')
local container = require('rift.container')
local docker = require('rift.docker')
local log = require('rift.log')
local path = require('rift.path')
local provision = require('rift.provision')
local run = require('rift.run')
local session = require('rift.session')
local volume = require('rift.volume')

local health = vim.health

local M = {}

--- What to run docker as when `.rift.json` cannot be read. Not a guess: a
--- file rift refuses cannot be trusted for `docker.bin` either, and
--- the default is what an unbound project would use anyway.
local FALLBACK_CFG = { docker = { bin = 'docker', args = {} } }

--- Where Docker Desktop keeps its settings on macOS. A function so tests can
--- point it somewhere readable; the real files are inside an app group
--- container, which the OS may refuse to open for a terminal Neovim.
---@return string[]
function M.settings_files()
  local dir = vim.fn.expand('~/Library/Group Containers/group.com.docker')
  return { dir .. '/settings-store.json', dir .. '/settings.json' }
end

--- Host paths of Docker Desktop's synchronized file shares, read out of a
--- settings-store document.
---
--- There is no CLI for this, so the file is the only source, and its shape
--- has moved between releases: a list of strings, a list of objects naming
--- the host side, or an object wrapping either in `paths`. Accept all of
--- them and ignore anything unrecognised -- a settings file rift cannot read
--- is an unknown, never a failure.
---@param contents string raw JSON
---@return string[] normalized host paths
function M.synchronized_dirs(contents)
  local ok, decoded = pcall(vim.json.decode, contents)
  if not ok or type(decoded) ~= 'table' then
    return {}
  end

  local value = decoded.SynchronizedDirectories
  if type(value) == 'table' and not vim.islist(value) then
    value = value.paths or value.Paths or value.directories
  end
  if not vim.islist(value) then
    return {}
  end

  local out = {}
  for _, entry in ipairs(value) do
    local host = entry
    if type(entry) == 'table' then
      host = entry.host or entry.hostPath or entry.path or entry.source
    end
    if type(host) == 'string' and host ~= '' then
      out[#out + 1] = vim.fs.normalize(host)
    end
  end
  return out
end

--- The entry of `dirs` that contains `root`, if any.
---@param dirs string[]
---@param root string
---@return string?
function M.covering(dirs, root)
  for _, dir in ipairs(dirs) do
    if path.under(root, dir) then
      return dir
    end
  end
  return nil
end

--- Read `.rift.json` for the report. A file `config.load` refuses -- one
--- that does not parse, is from a newer schema or fails validation -- is a
--- line in the report, not a reason to stop: the docker checks run with the
--- fallback.
---@param root string
---@return table cfg always usable
---@return string status `absent` | `ok` | `invalid`
---@return string? err
local function read_config(root)
  if vim.fn.filereadable(config.path(root)) == 0 then
    return config.load(root), 'absent'
  end

  local cfg, err = config.load(root)
  if not cfg then
    return vim.deepcopy(FALLBACK_CFG), 'invalid', err
  end
  return cfg, 'ok'
end

--- The synchronized file share covering `root`.
---@param root string
---@return string? share
---@return string? file the settings document that was read
local function synchronized_share(root)
  for _, file in ipairs(M.settings_files()) do
    if vim.fn.filereadable(file) == 1 then
      local ok, contents = pcall(function()
        return table.concat(vim.fn.readfile(file), '\n')
      end)
      if ok then
        return M.covering(M.synchronized_dirs(contents), root), file
      end
    end
  end
  return nil, nil
end

--- Whether `.rift.json` names a container at all.
---@param cfg table
---@return string? binding
local function bound_to(cfg)
  local c = cfg.container or {}
  return c.compose_service or c.name or c.id
end

--- Whether `tool`, or something that stands in for it, is on `PATH`.
---@param tool rift.provision.HostTool
---@return boolean
local function installed(tool)
  for _, bin in ipairs(vim.list_extend({ tool.bin }, tool.alternatives or {})) do
    if vim.fn.executable(bin) == 1 then
      return true
    end
  end
  return false
end

--- The host tools installing a server runs: `curl`, the unpackers, the
--- checksum. A missing one otherwise surfaces as an extraction error on the
--- first attach of whichever server needs it. Every adapter rift ships, not
--- only this project's: a tool is a property of the machine.
local function check_host_tools()
  local all = {}
  for _, name in ipairs(adapters.names()) do
    all[#all + 1] = adapters.get(name)
  end

  local linux = vim.fn.has('linux') == 1
  local present, missing = {}, false
  for _, tool in ipairs(provision.host_tools(all)) do
    if linux or not tool.linux_only then
      if installed(tool) then
        present[#present + 1] = tool.bin
      else
        missing = true
        health.warn(
          string.format(
            '`%s` is not installed; rift needs it to install %s',
            tool.bin,
            table.concat(tool.servers, ', ')
          ),
          { 'install it with the system package manager' }
        )
      end
    end
  end
  if not missing then
    health.ok('host tools present: ' .. table.concat(present, ', '))
  end
end

--- The engines `docker.engine_of` can name: what to call each, and how to
--- give its VM more memory.
local ENGINES = {
  ['docker-desktop'] = {
    name = 'Docker Desktop',
    memory = 'raise Docker Desktop → Settings → Resources → Memory',
  },
  orbstack = {
    name = 'OrbStack',
    memory = 'raise OrbStack → Settings → System → Memory limit',
  },
  colima = {
    name = 'colima',
    memory = 'restart colima with more (`colima stop`, then `colima start --memory <GiB>`)',
  },
}

--- The filesystem the line of `/proc/mounts` mounting `root` names: how the
--- project reaches the engine's VM. The last such line, since a later mount
--- covers an earlier one. `/proc/mounts` spells a space, tab, newline and
--- backslash in a path as octal escapes.
---@param text string `/proc/mounts`, or more after it
---@param root string
---@return string?
function M.share_type(text, root)
  local found
  for line in vim.gsplit(text, '\n', { plain = true }) do
    local mountpoint, fstype = line:match('^%S+ (%S+) (%S+) ')
    if mountpoint then
      mountpoint = mountpoint:gsub('\\(%d%d%d)', function(octal)
        return string.char(tonumber(octal, 8))
      end)
      if mountpoint == root then
        found = fstype
      end
    end
  end
  return found
end

--- Whether the kernel command line is Docker VMM's, which marks itself with
--- `sailor.*` parameters.
---@param cmdline string
---@return boolean
function M.docker_vmm(cmdline)
  return cmdline:find('%f[%S]sailor%.') ~= nil
end

--- Whether the project is on one of Docker Desktop's synchronized file
--- shares, which keep a copy inside the VM (a paid Docker plan).
---@param root string
local function check_synchronized_share(root)
  local share, file = synchronized_share(root)
  if share then
    health.ok(string.format('project is on the synchronized file share %s', share))
  elseif file then
    health.info(
      'project is not on a synchronized file share; for a large repo, Docker Desktop → '
        .. 'Settings → Resources → File sharing → Synchronized file shares replaces virtiofs '
        .. 'with a faster cache'
    )
  else
    health.info(
      string.format(
        'synchronized file shares not checked: %s is not readable '
          .. '(macOS keeps it inside an app group container)',
        M.settings_files()[1]
      )
    )
  end
end

--- How the project reaches the engine's VM, read from inside it: one probe
--- in the app's image, the way a tooling container mounts the project. The
--- settings file that would say is often unreadable to a terminal Neovim
--- (macOS privacy protection), and other engines have none.
---
--- Numbers from the macOS file-sharing measurements of 2026-10-31; see
--- `:h rift-macos-performance`.
---@param cfg table
---@param app table
---@param root string
---@param engine string?
local function check_file_sharing(cfg, app, root, engine)
  local out, err = run.probe(
    cfg,
    app,
    root,
    'cat',
    { '/proc/mounts', '/proc/cmdline' },
    { name = run.name(root, 'probe-share') }
  )
  if not out then
    health.info(
      "how the project reaches docker's VM was not checked: "
        .. (err == 'missing' and 'the image has no `cat`' or tostring(err))
    )
    return
  end

  local fstype = M.share_type(out, root)
  if fstype == 'fuse.grpcfuse' then
    health.warn(
      "the project reaches Docker Desktop's VM over gRPC FUSE, measured 3.5-4x slower than "
        .. 'VirtioFS (gopls on 9,000 files: 24 s instead of 7 s)',
      {
        'Docker Desktop → Settings → General → file sharing implementation: VirtioFS',
        'see :h rift-macos-performance',
      }
    )
  elseif fstype then
    health.info(string.format("the project reaches docker's VM over %s", fstype))
  end

  if engine == 'docker-desktop' and M.docker_vmm(out) then
    health.info(
      'Docker Desktop runs on Docker VMM: over the file share 15-20% faster than Apple '
        .. 'Virtualization at 9,000 files, but 10-30% slower for work inside the VM, and without '
        .. 'Rosetta, so amd64 images run under slow emulation (:h rift-macos-performance)'
    )
  end
end

--- What only macOS has: the engine's VM between the project and the
--- containers. Whether the VM can see the project, how it gets at it, and
--- what would be faster.
---@param cfg table
---@param app table
---@param root string
---@param engine string? `docker.engine_of`
---@param probe boolean false for a remote daemon, which sees none of this machine
local function check_vm(cfg, app, root, engine, probe)
  local warning = container.shareable(root, engine)
  if warning then
    health.warn(warning)
  elseif engine == 'docker-desktop' then
    health.ok("project is under one of Docker Desktop's shared paths")
  end

  if engine == 'docker-desktop' then
    check_synchronized_share(root)
  end

  if probe then
    check_file_sharing(cfg, app, root, engine)
  end

  if engine == 'docker-desktop' then
    health.info(
      "OrbStack's file sharing measured 2-3x faster than Docker Desktop's on the same Mac "
        .. '(gopls on 9,000 files: 2.2-2.5 s instead of 6.9-7.2 s); '
        .. 'see :h rift-macos-performance'
    )
  end
end

function M.check()
  health.start('rift')

  health.info('rift.nvim ' .. require('rift').version)

  -- Reported only when it fails: every other check below assumes 0.12 APIs,
  -- so there is nothing useful to say after this one.
  if vim.fn.has('nvim-0.12') == 0 then
    health.error(
      'rift needs Neovim 0.12+, this is ' .. tostring(vim.version()),
      { 'rift uses vim.lsp.config, vim.lsp.enable and vim.uv, none of which exist before 0.12' }
    )
    return
  end

  check_host_tools()

  local root = config.root()
  local cfg, status, read_err = read_config(root)

  local reachable, version, stderr = docker.available(cfg)
  if not reachable then
    health.error(
      string.format(
        '`%s version` failed: %s',
        cfg.docker.bin,
        stderr ~= '' and stderr or 'no answer'
      ),
      {
        'is your docker engine (Docker Desktop, OrbStack, colima) running?',
        'if the docker binary is not on your $PATH, set `docker.bin` in .rift.json',
      }
    )
    return
  end
  health.ok(string.format('docker daemon reachable (server %s)', version))

  local remote_engine = docker.remote(cfg)
  if remote_engine then
    health.error(remote_engine, {
      'use a local engine: `docker context use default`, or unset DOCKER_HOST',
    })
  else
    local endpoint = docker.endpoint(cfg)
    health.ok(
      endpoint ~= '' and string.format('docker engine is local (%s)', endpoint)
        or 'docker engine is local'
    )
  end

  -- One call for all of it: the init binary, the memory and CPUs every
  -- container on this daemon shares (its VM's, or the host's), and which
  -- engine it is.
  local info_out, init_code = docker.run(cfg, {
    'info',
    '--format',
    '{{.InitBinary}}\t{{.MemTotal}}\t{{.NCPU}}\t{{.OperatingSystem}}\t{{.Name}}',
  }, { timeout = 5000 })
  -- Not trimmed whole: an empty first field would take the others' places.
  local fields = vim.split((info_out or ''):gsub('%s+$', ''), '\t', { plain = true })
  local init_binary = vim.trim(fields[1] or '')
  local memory, cpus = tonumber(fields[2]), tonumber(fields[3])
  local engine = init_code == 0 and docker.engine_of(fields[4], fields[5]) or nil
  if init_code ~= 0 or init_binary == '' then
    health.warn('the daemon reports no init binary, so `docker run --init` may fail', {
      'servers still run, but nothing reaps zombie processes inside a tooling container',
    })
  else
    health.ok(string.format('`--init` available (%s)', init_binary))
  end

  if init_code == 0 and memory and memory > 0 then
    health.info(
      string.format(
        'docker has %.1f GiB of memory and %d CPUs for its containers',
        memory / 2 ^ 30,
        cpus or 0
      )
    )
  end
  if engine then
    health.info('engine: ' .. ENGINES[engine].name)
  end

  if status == 'invalid' then
    health.error(read_err, { 'fix it by hand, or delete it and run :RiftInit' })
    return
  end

  if status == 'absent' or not bound_to(cfg) then
    health.info(string.format('%s: not bound; run :RiftInit', config.path(root)))
    health.info('log: ' .. log.path())
    return
  end
  health.ok(config.path(root) .. ' is valid')

  -- What a large crate runs into first, and nothing rift can change: the
  -- VM's memory is the developer's setting. Measured 2026-10-03: in an
  -- 8 GiB VM `rustc` was killed during `cargo check` at 6,000 generated
  -- files; 3,000 fit. Native Linux has no VM to size.
  if
    memory
    and vim.fn.has('linux') == 0
    and vim.tbl_contains(session.languages(cfg, root), 'rust')
  then
    -- `info` takes no advice list, so the way out is in the line itself.
    health.info(
      string.format(
        "rust-analyzer's `cargo check` runs within those %.1f GiB: in an 8 GiB Docker VM, "
          .. '`rustc` ran out of memory on a crate of 6,000 files (3,000 fit). For a large '
          .. 'crate, %s',
        memory / 2 ^ 30,
        engine and ENGINES[engine].memory or "raise the memory of docker's VM"
      )
    )
  end

  local app, err = container.resolve(cfg, root)
  if not app then
    health.error(err.message, { 'start the container, or re-bind with :RiftInit' })
    health.info('log: ' .. log.path())
    return
  end

  if app.running then
    health.ok(string.format('bound to `%s` (%s), running', app.name, app.image_ref or app.image))
  else
    health.warn(string.format('`%s` is stopped', app.name), {
      'LSP still works: its image, env and mounts are all the tooling container needs',
      'DAP attach (Phase 2) needs it running',
    })
  end

  -- Only a Neovim that connected has anything to watch with.
  if session.current() then
    if session.watching() then
      health.ok('watching container for changes')
    else
      health.warn('not watching the container for changes', {
        'a recreated container is only noticed by :RiftConnect',
      })
    end
  end

  local mount = container.project_mount(app, root)
  if app.other_checkout then
    -- `resolve` moved the app's binds onto this worktree, so `mount` is the
    -- tooling containers' view, not the app's.
    health.warn(string.format('`%s` runs the code in %s', app.name, app.other_checkout), {
      'that is another checkout of this repository; language servers read this one, at '
        .. (mount and mount.destination or 'its own path'),
      'the app container cannot see your edits',
    })
  elseif mount then
    health.ok(string.format('`%s` mounts the project at %s', app.name, mount.destination))
  else
    health.warn(string.format('`%s` has no bind mount covering %s', app.name, root), {
      'language servers still read your files: the tooling container mounts the project itself',
      'but the app container cannot see your edits',
    })
  end

  if vim.fn.has('linux') == 0 then
    check_vm(cfg, app, root, engine, not remote_engine)
  end

  local strays = 0
  for _, c in ipairs(session.containers(cfg, root)) do
    if not c.alive and not c.foreign then
      strays = strays + 1
    end
  end
  if strays > 0 then
    health.warn(
      string.format('%d tooling container(s) left behind by a Neovim that is gone', strays),
      { 'run :RiftConnect to remove them' }
    )
  else
    health.ok('no stray tooling containers')
  end

  local snapshots = #session.snapshots(cfg, root)
  if snapshots > 0 then
    health.info(
      string.format(
        '%d snapshot image(s) of the app container, each a copy of its writable layer',
        snapshots
      ),
      { ':RiftCleanup removes them' }
    )
  end

  local drift = volume.drift(cfg)
  if drift then
    health.warn((drift:gsub('^rift: ', '')))
  end
  local src, target = volume.list(cfg, volume.RUST_SRC), volume.list(cfg, volume.RUST_TARGET, root)
  if #src + #target > 0 then
    health.info(
      string.format(
        "Docker volumes: %d of std's source (shared by every project), %d of this project's "
          .. 'cargo builds. :RiftCleanup removes them with what they replace; to remove every '
          .. 'one: docker volume rm $(docker volume ls -q --filter label=rift.kind)',
        #src,
        #target
      )
    )
  end

  health.info('log: ' .. log.path())
end

return M
