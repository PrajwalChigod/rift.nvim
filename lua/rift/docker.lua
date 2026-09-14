--- The one place every `docker` (or `podman`, via `.rift.json`) invocation
--- goes through. No inspect parsing here — see `container.lua`.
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

--- Run an already-built argv. The single place `vim.system` is called for
--- the container engine, so `run.argv` output (which carries its own
--- `cfg.docker.bin`) goes through the same logging and never throws either.
---@param argv string[]
---@param opts { timeout: integer?, cwd: string? }?
---@return string stdout
---@return integer code
---@return string stderr
function M.exec(argv, opts)
  opts = opts or {}
  log.debug('rift.docker: ' .. table.concat(argv, ' '))

  local ok, result = pcall(function()
    return vim.system(argv, { text = true, timeout = opts.timeout or 10000, cwd = opts.cwd }):wait()
  end)

  if not ok then
    local err = tostring(result)
    log.debug('rift.docker: failed to run: ' .. err)
    return '', 1, err
  end

  return result.stdout or '', result.code, result.stderr or ''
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
