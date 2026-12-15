--- Language registry: one module per language, each returning a generic
--- `resolved` table.
---
--- Two questions, kept apart because one is asked on every server start and
--- the other almost never:
---
--- * `resolve`: what starting a server needs -- environment, mounts, the
---   compilation database. Answered on the host wherever it can be, because a
---   probe container costs 130-280 ms. JavaScript is the one language that
---   probes here: the project's TypeScript decides which server runs.
--- * `introspect`: what the image's toolchain says about itself -- the
---   interpreter and `sys.path`, `go env`. For whoever reads it (a debug
---   adapter), never on the LSP path.
---
--- Nothing here knows about a language server. Adapters consume `resolved`;
--- they never introspect for themselves, and no toolchain fact is ever
--- guessed host-side -- it comes out of the toolchain's own mouth, through
--- `run.probe`.
local async = require('rift.async')
local path = require('rift.path')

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

--- Whether a volume or bind of the app holds `p`: a throwaway container
--- gets it through `--volumes-from`, and what a server writes there stays.
---@param app table from `container.inspect`
---@param p string
---@return boolean
function M.on_a_mount(app, p)
  for _, m in ipairs(app.mounts or {}) do
    if
      (m.type == 'volume' or m.type == 'bind')
      and type(m.destination) == 'string'
      and path.under(p, m.destination)
    then
      return true
    end
  end
  return false
end

--- Resolutions for this session, keyed
--- `<container id>\0<image id>\0<language>\0<root>`.
---
--- A probe costs a container, and `lsp.attach` runs once per *server*: with
--- `tsc` and `biome` on one project that is the same TypeScript question
--- asked twice, and the JavaScript version rule asks a third time before it
--- even picks a server. Keyed on what the answer depends on: the image, and
--- the container's mounts, which a recreate can change while the image stays
--- (a `node_modules` volume added to the Compose file). A rebuild or a
--- recreate changes the key and retires the entry by itself; a snapshot
--- keeps the id and changes the image.
---
--- Servers attach side by side, so `tsc` and `biome` can ask at the same
--- moment: the second waits for the first's answer rather than starting a
--- probe of its own (`async.exclusive`, under the same key).
local resolved_cache = {}

--- `introspect` answers, keyed like `resolved_cache`.
local introspected_cache = {}

---@param app table
---@param root string
---@param name string
---@return string
local function cache_key(app, root, name)
  return table.concat({ tostring(app.id), tostring(app.image), name, root }, '\0')
end

--- Drop the memoised resolutions so the next attach probes again. Called
--- alongside `adapters.forget()` and `lsp.forget()`.
function M.forget()
  resolved_cache = {}
  introspected_cache = {}
  -- A language may keep session state of its own (Rust's failed fetches);
  -- only modules already loaded can hold any.
  for name, mod in pairs(package.loaded) do
    if
      name:match('^rift%.languages%.[%w_]+$')
      and type(mod) == 'table'
      and type(mod.forget) == 'function'
    then
      mod.forget()
    end
  end
end

--- What starting a server for `name` needs, with the defaults every adapter
--- can rely on filled in. Costs no container except for JavaScript.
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

  local key = cache_key(app, root, name)
  async.exclusive('resolve\0' .. key, function()
    if resolved_cache[key] then
      return
    end

    local resolved = mod.resolve(cfg, app, root) or {}
    resolved_cache[key] = {
      language = name,
      env = resolved.env or {},
      workdir = resolved.workdir or root,
      info = resolved.info or {},
    }
  end)
  return vim.deepcopy(resolved_cache[key]), nil
end

--- `resolved` with whatever the language delivers from rift's cache for a
--- server to start with: Rust's std source. The third question, after
--- `resolve` and `introspect`, and the only one that may download, so only
--- an attach asks it -- never `:checkhealth` or `:RiftUpdate`, which
--- `resolve` also serves. A language with nothing to deliver hands
--- `resolved` back as it is.
---
--- Not memoised here: a language that downloads keeps its own artifact in
--- the cache, so every attach after the first is a `stat`.
---@param cfg table
---@param app table
---@param root string host project path
---@param name string language name
---@param resolved rift.Resolved from `resolve`, this attach's own copy
---@return rift.Resolved
function M.deliver(cfg, app, root, name, resolved)
  local mod = M.get(name)
  if not mod or type(mod.deliver) ~= 'function' then
    return resolved
  end
  return mod.deliver(cfg, app, root, resolved) or resolved
end

--- `resolve`, plus what the image's toolchain says about itself, merged into
--- `info`: Python's interpreter, `sys.path` and version, Go's `go env`. A
--- language with nothing to ask answers what `resolve` does.
---
--- One probe container per language and container for the session.
---@param cfg table
---@param app table
---@param root string host project path
---@param name string language name
---@return rift.Resolved? resolved
---@return string? err set only when the language has no module
function M.introspect(cfg, app, root, name)
  local resolved, err = M.resolve(cfg, app, root, name)
  if not resolved then
    return nil, err
  end

  local mod = M.get(name)
  if not mod or type(mod.introspect) ~= 'function' then
    return resolved, nil
  end

  local key = cache_key(app, root, name)
  async.exclusive('introspect\0' .. key, function()
    if not introspected_cache[key] then
      introspected_cache[key] = mod.introspect(cfg, app, root) or {}
    end
  end)

  resolved.info = vim.tbl_extend('force', resolved.info, vim.deepcopy(introspected_cache[key]))
  return resolved, nil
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

  return mod.warnings(resolved, app, root, cfg) or {}
end

return M
