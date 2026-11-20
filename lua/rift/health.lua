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
local session = require('rift.session')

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
        'is Docker Desktop running?',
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

  -- One call for both: the init binary, and the memory and CPUs every
  -- container on this daemon shares (Docker Desktop's VM, or the host).
  local info_out, init_code = docker.run(
    cfg,
    { 'info', '--format', '{{.InitBinary}}\t{{.MemTotal}}\t{{.NCPU}}' },
    { timeout = 5000 }
  )
  -- Not trimmed whole: an empty first field would take the others' places.
  local fields = vim.split((info_out or ''):gsub('%s+$', ''), '\t', { plain = true })
  local init_binary = vim.trim(fields[1] or '')
  local memory, cpus = tonumber(fields[2]), tonumber(fields[3])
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
          .. 'crate, raise Docker Desktop → Settings → Resources → Memory',
        memory / 2 ^ 30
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
    local warning = container.shareable(root)
    if warning then
      health.warn(warning)
    else
      health.ok("project is under one of Docker Desktop's shared paths")
    end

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

  health.info('log: ' .. log.path())
end

return M
