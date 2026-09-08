--- Language registry: one module per language, each introspecting the
--- toolchain **inside a throwaway tooling container** and returning a
--- generic `resolved` table.
---
--- Nothing here knows about a language server. Adapters consume `resolved`;
--- they never introspect for themselves, and no value in it is ever guessed
--- host-side — every fact came out of the toolchain's own mouth.
local docker = require('rift.docker')
local run = require('rift.run')

local M = {}

--- A probe is a one-shot container: bounded, so a wedged image cannot hang
--- the editor on the attach path.
local PROBE_TIMEOUT_MS = 10000

---@class rift.Resolved
---@field language string
---@field env table<string, string> extra env for `run.argv`
---@field workdir string host project path (path parity)
---@field info table language-specific facts, for health and messages

--- Load the module for `name`.
---@param name string
---@return table? module
---@return string? err
function M.get(name)
  if type(name) ~= 'string' or not name:match('^[%w_]+$') then
    return nil, string.format('rift: invalid language name `%s`', tostring(name))
  end

  local modname = 'rift.languages.' .. name
  local ok, mod = pcall(require, modname)
  if not ok then
    -- Distinguish "no such language" from "the module is broken": the second
    -- is a bug in rift and must not be reported as an unsupported language.
    if tostring(mod):match("module '" .. vim.pesc(modname) .. "' not found") then
      return nil, string.format('rift: no language module for `%s`', name)
    end
    return nil, string.format('rift: failed to load %s: %s', modname, mod)
  end

  if type(mod) ~= 'table' or type(mod.resolve) ~= 'function' then
    return nil, string.format('rift: %s does not implement resolve()', modname)
  end

  return mod, nil
end

--- Value of `key` in the app container's environment, or nil.
--- Docker keeps the last assignment when `.Config.Env` repeats a key, so
--- this does too (`run.envfile` agrees).
---@param app table from `container.inspect`
---@param key string
---@return string?
function M.env(app, key)
  local found
  for _, line in ipairs(app.env or {}) do
    local k, v = line:match('^([^=]*)=(.*)$')
    if k == key then
      found = v
    end
  end
  return found
end

--- Host dir bind-mounted read-only at `/opt/rift`. A probe reads nothing
--- from it, but `run.argv` always mounts it, so it needs a real path.
--- Callers that already resolved it (the orchestrator) pass `opts.bin_mount`.
---@param app table
---@return string
local function default_bin_mount(app)
  local platform = (app.platform or ''):gsub('/', '-')
  if platform == '' then
    platform = 'unknown'
  end
  local dir = run.cache_dir() .. '/bin/' .. platform
  vim.fn.mkdir(dir, 'p')
  return dir
end

--- Run `entrypoint args...` in a one-shot tooling container cloned from
--- `app` and return its stdout.
---
--- Docker itself answers before anything in the image runs: **127** when the
--- entrypoint does not exist, **126** when it is not executable. That is the
--- whole mechanism behind both toolchain introspection and the adapters'
--- `requires` preflight, so it lives here rather than in either caller.
---@param cfg table from `config.load`
---@param app table from `container.inspect`
---@param root string host project path
---@param entrypoint string
---@param args string[]?
---@param opts { bin_mount: string?, timeout: integer?, name: string? }?
---@return string? stdout
---@return string? err `"missing"` (127), `"not-executable"` (126), else stderr
function M.probe(cfg, app, root, entrypoint, args, opts)
  opts = opts or {}

  local argv = run.argv(cfg, {
    app = app,
    project = root,
    entrypoint = entrypoint,
    args = args or {},
    name = opts.name or run.name(root, 'probe-' .. vim.fs.basename(entrypoint)),
    bin_mount = opts.bin_mount or default_bin_mount(app),
  })

  local stdout, code, stderr = docker.exec(argv, { timeout = opts.timeout or PROBE_TIMEOUT_MS })
  if code == 0 then
    return stdout, nil
  end
  if code == 127 then
    return nil, 'missing'
  end
  if code == 126 then
    return nil, 'not-executable'
  end

  stderr = vim.trim(stderr)
  return nil, (stderr ~= '' and stderr or ('probe exited ' .. code))
end

--- Introspect `name`'s toolchain in `app` and return `resolved`, with the
--- defaults every adapter can rely on filled in.
---@param cfg table
---@param app table
---@param root string host project path
---@param name string language name
---@return rift.Resolved? resolved
---@return string? err set only when the language has no module
function M.resolve(cfg, app, root, name)
  local mod, err = M.get(name)
  if not mod then
    return nil, err
  end

  local resolved = mod.resolve(cfg, app, root) or {}

  return {
    language = name,
    env = resolved.env or {},
    workdir = resolved.workdir or root,
    info = resolved.info or {},
  }
end

return M
