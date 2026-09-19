--- `:checkhealth rift` -- the substrate: docker, the binding, the project's
--- reachability from the daemon, and containers left behind.
---
--- Scoped, not aggregated: this never runs the LSP checks. `:checkhealth
--- rift.lsp` is a separate report because "is docker there" and "is ty's
--- binary in the cache" are answered by different people on different days.
---
--- Nothing here changes anything. Strays are counted, not removed; that is
--- `:RiftConnect`'s job and it says so.
local config = require('rift.config')
local container = require('rift.container')
local docker = require('rift.docker')
local log = require('rift.log')
local session = require('rift.session')

local health = vim.health

local M = {}

--- What to run docker as when `.rift.json` cannot be read. Not a guess: a
--- file that does not parse cannot be trusted for `docker.bin` either, and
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
  local normalized = vim.fs.normalize(root)
  for _, dir in ipairs(dirs) do
    if normalized == dir or vim.startswith(normalized, dir .. '/') then
      return dir
    end
  end
  return nil
end

--- Read `.rift.json` without going through `config.load`, which reports a
--- parse failure by notifying. In a health report the failure is a line in
--- the report.
---@param root string
---@return table cfg always usable
---@return string status `absent` | `ok` | `invalid`
---@return string? err
local function read_config(root)
  local file = config.path(root)
  if vim.fn.filereadable(file) == 0 then
    return config.load(root), 'absent'
  end

  local content = table.concat(vim.fn.readfile(file), '\n')
  local ok, err = pcall(vim.json.decode, content)
  if not ok then
    return vim.deepcopy(FALLBACK_CFG), 'invalid', tostring(err)
  end

  return config.load(root), 'ok'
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

  local root = config.root()
  local cfg, status, parse_err = read_config(root)

  local version, code, stderr = docker.run(
    cfg,
    { 'version', '--format', '{{.Server.Version}}' },
    { timeout = 5000 }
  )
  if code ~= 0 then
    stderr = vim.trim(stderr)
    health.error(
      string.format(
        '`%s version` failed: %s',
        cfg.docker.bin,
        stderr ~= '' and stderr or ('exited ' .. code)
      ),
      {
        'is Docker Desktop running?',
        'for podman, colima or a remote engine, set `docker.bin` in .rift.json',
      }
    )
    return
  end
  health.ok(string.format('docker daemon reachable (server %s)', vim.trim(version)))

  local init_binary, init_code = docker.run(cfg, { 'info', '--format', '{{.InitBinary}}' }, {
    timeout = 5000,
  })
  init_binary = vim.trim(init_binary)
  if init_code ~= 0 or init_binary == '' then
    health.warn('the daemon reports no init binary, so `docker run --init` may fail', {
      'servers still run, but nothing reaps zombie processes inside a tooling container',
    })
  else
    health.ok(string.format('`--init` available (%s)', init_binary))
  end

  if status == 'invalid' then
    health.error(
      string.format('%s is not valid JSON: %s', config.path(root), parse_err),
      { 'fix it by hand, or delete it and run :RiftInit' }
    )
    return
  end

  if status == 'absent' or not bound_to(cfg) then
    health.info(string.format('%s: not bound; run :RiftInit', config.path(root)))
    health.info('log: ' .. log.path())
    return
  end
  health.ok(config.path(root) .. ' is valid')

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

  local mount = container.project_mount(app, root)
  if mount then
    health.ok(string.format('`%s` mounts the project at %s', app.name, mount.destination))
  else
    health.warn(string.format('`%s` has no bind mount covering %s', app.name, root), {
      'LSP is unaffected: the tooling container mounts the project itself',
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
    if not c.alive then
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

  health.info('log: ' .. log.path())
end

return M
