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
---@param opts { timeout: integer?, cwd: string? }?
---@return string stdout
---@return integer code
---@return string stderr
function M.exec(argv, opts)
  opts = opts or {}
  log.debug('rift.docker: ' .. table.concat(argv, ' '))

  local result, err =
    async.system(argv, { text = true, timeout = opts.timeout or 10000, cwd = opts.cwd })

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

--- Whether the docker CLI can reach a daemon.
---@param cfg table
---@return boolean
function M.available(cfg)
  local _, code = M.run(cfg, { 'version', '--format', '{{.Server.Version}}' }, { timeout = 5000 })
  return code == 0
end

return M
