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
---@param opts { bin_mount: string?, timeout: integer?, name: string?, extra_mounts: table[]? }?
---@return string? stdout
---@return string? err `"missing"` (127), `"not-executable"` (126), else stderr
---@return integer? code docker's own exit code, for callers that need to
---  tell "the entrypoint ran and failed" from "docker could not run it"
function M.probe(cfg, app, root, entrypoint, args, opts)
  opts = opts or {}

  local argv = run.argv(cfg, {
    app = app,
    project = root,
    entrypoint = entrypoint,
    args = args or {},
    name = opts.name or run.name(root, 'probe-' .. vim.fs.basename(entrypoint)),
    -- A probe reads nothing from `/opt/rift`, but `run.argv` always mounts it.
    bin_mount = opts.bin_mount or run.bin_mount(app),
    -- A probe that asks about the project's dependencies has to see them
    -- where the server will: JavaScript's `node_modules` is often on a
    -- volume that only arrives through an extra mount.
    extra_mounts = opts.extra_mounts,
  })

  local stdout, code, stderr = docker.exec(argv, { timeout = opts.timeout or PROBE_TIMEOUT_MS })
  if code == 0 then
    return stdout, nil, code
  end
  if code == 127 then
    return nil, 'missing', code
  end
  if code == 126 then
    return nil, 'not-executable', code
  end

  stderr = vim.trim(stderr)
  return nil, (stderr ~= '' and stderr or ('probe exited ' .. code)), code
end

--- Resolutions for this session, keyed `<image id>\0<language>\0<root>`.
---
--- A probe costs a container, and `lsp.attach` runs once per *server*: with
--- `ty` and `ruff` on one project that is the same `sys.path` question asked
--- twice, and the JavaScript version rule asks a third time before it even
--- picks a server. Keyed on the image because that is what the answer
--- depends on -- a rebuild changes it and retires the entry by itself.
local resolved_cache = {}

--- Drop the memoised resolutions so the next attach probes again. Called
--- alongside `adapters.forget()` and `lsp.forget()`.
function M.forget()
  resolved_cache = {}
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

  local key = table.concat({ tostring(app.image), name, root }, '\0')
  if resolved_cache[key] then
    return vim.deepcopy(resolved_cache[key]), nil
  end

  local resolved = mod.resolve(cfg, app, root) or {}

  local out = {
    language = name,
    env = resolved.env or {},
    workdir = resolved.workdir or root,
    info = resolved.info or {},
  }
  resolved_cache[key] = out
  return vim.deepcopy(out), nil
end

--- The servers a language would attach by default, when the language itself
--- has a rule for it. Returns nil when it does not, so the caller falls back
--- to the adapter registry's static default.
---
--- Only JavaScript has one today, and it is load-bearing there: `tsc` *is*
--- the TypeScript compiler, so the project's own version decides whether it
--- can be used at all.
---@param cfg table
---@param app table
---@param root string
---@param name string language name
---@return string[]? servers
function M.default_servers(cfg, app, root, name)
  local mod = M.get(name)
  if not mod or type(mod.default_servers) ~= 'function' then
    return nil
  end

  local resolved = M.resolve(cfg, app, root, name)
  if not resolved then
    return nil
  end

  local servers = mod.default_servers(resolved)
  return vim.islist(servers) and #servers > 0 and servers or nil
end

return M
