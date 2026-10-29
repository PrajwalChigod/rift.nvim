--- Language registry: one module per language, each introspecting the
--- toolchain **inside a throwaway tooling container** and returning a
--- generic `resolved` table.
---
--- Nothing here knows about a language server. Adapters consume `resolved`;
--- they never introspect for themselves, and no value in it is ever guessed
--- host-side — every fact came out of the toolchain's own mouth, through
--- `run.probe`.
local M = {}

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

--- Resolutions for this session, keyed
--- `<container id>\0<image id>\0<language>\0<root>`.
---
--- A probe costs a container, and `lsp.attach` runs once per *server*: with
--- `ty` and `ruff` on one project that is the same `sys.path` question asked
--- twice, and the JavaScript version rule asks a third time before it even
--- picks a server. Keyed on what the answer depends on: the image, and the
--- container's mounts, which a recreate can change while the image stays
--- (a `node_modules` volume added to the Compose file). A rebuild or a
--- recreate changes the key and retires the entry by itself; a snapshot
--- keeps the id and changes the image.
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

  local key = table.concat({ tostring(app.id), tostring(app.image), name, root }, '\0')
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
--- has a rule for it, and what the rule has to say about its choice. Returns
--- nil when it has no rule, so the caller falls back to the adapter
--- registry's static default.
---
--- An **empty list is an answer**: the rule looked at the project and found
--- nothing that can serve it, and the note says why. Only JavaScript has a
--- rule today, and it is load-bearing there: `tsc` *is* the TypeScript
--- compiler, so the project's own version decides whether it can be used
--- at all, and `ts_ls` cannot start without that TypeScript.
---
--- A note rather than a log call, for the reason `M.warnings` gives: the
--- connect says it once per session, `:checkhealth rift.lsp` every time.
---@param cfg table
---@param app table
---@param root string
---@param name string language name
---@return string[]? servers
---@return rift.lsp.Note? note
function M.default_servers(cfg, app, root, name)
  local mod = M.get(name)
  if not mod or type(mod.default_servers) ~= 'function' then
    return nil
  end

  local resolved = M.resolve(cfg, app, root, name)
  if not resolved then
    return nil
  end

  local servers, note = mod.default_servers(resolved)
  if not vim.islist(servers) then
    return nil
  end
  return servers, note
end

--- What a language has to say about this project that the developer should
--- hear: a shape it can attach to but not serve properly. Empty for a
--- language with nothing to say, which is most of them.
---
--- A list of `{ message, advice }` rather than a log call, because two
--- places say it: the connect, once per session, and `:checkhealth
--- rift.lsp`, every time it is asked.
---@param cfg table
---@param app table
---@param root string
---@param name string language name
---@return { message: string, advice: string[] }[]
function M.warnings(cfg, app, root, name)
  local mod = M.get(name)
  if not mod or type(mod.warnings) ~= 'function' then
    return {}
  end

  local resolved = M.resolve(cfg, app, root, name)
  if not resolved then
    return {}
  end

  return mod.warnings(resolved, app, root) or {}
end

return M
