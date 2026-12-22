--- LSP adapter registry: one module per language server.
---
--- An adapter owns three things and nothing else — how its artifact is
--- delivered (`provision`), what the image must already contain
--- (`requires`), and how to turn a resolved toolchain into a
--- `vim.lsp.config()` table (`inject`). It never assembles docker flags of
--- its own; `run.argv` does that, so Phase 2 can change them in one place.
local guard = require('rift.lsp.guard')
local path = require('rift.path')
local run = require('rift.run')

local M = {}

--- Servers attached for a language when `.rift.json` does not say.
--- A list because a language may attach several (a checker plus a linter).
--- JavaScript's default is a decision only the project's own TypeScript
--- version can make, so `languages/javascript.lua` makes it. The entry here
--- is only for a lookup with no container to ask, and `tsc` is the one that
--- needs nothing: no runtime, and no TypeScript from the project.
local DEFAULTS = {
  python = { 'ty' },
  go = { 'gopls' },
  javascript = { 'tsc' },
  rust = { 'rust_analyzer' },
  c = { 'clangd' },
  cpp = { 'clangd' },
}

--- Servers rift used to have an adapter for, and what took their place.
--- `config.validate` turns a `.rift.json` that still names one into a
--- message saying so, instead of "unknown server".
M.REPLACED = {
  vtsls = {
    by = 'ts_ls',
    since = '0.1.6',
    -- Why the settings cannot just be carried over under the new name.
    note = "its settings are not vtsls's, so move them by hand",
  },
}

--- Where `.rift.json` keeps the per-language server list, for `vim.tbl_get`.
--- One definition, because `select` reads it and `session.adopt_servers`
--- writes it; the two drifting apart would make a detection invisible to
--- the very code that records it.
M.SERVERS_KEY = { 'adapters', 'lsp', 'servers' }

--- The `adapters.lsp.servers[lang]` entry, normalised to a list, or nil when
--- `.rift.json` does not say.
---@param cfg table
---@param lang string
---@return string[]?
function M.configured(cfg, lang)
  local value = vim.tbl_get(cfg, 'adapters', 'lsp', 'servers', lang)
  if type(value) == 'string' then
    value = { value }
  end
  if vim.islist(value) and #value > 0 then
    return value
  end
  return nil
end

--- The `.rift.json` snippet that would attach `decision.servers` plus what
--- the one-primary rule passed over, quoted the way the file wants them so
--- the fix is copy-pasteable. Shared by the connect-time warning and
--- `:checkhealth rift.lsp`, which must not disagree about the key path.
---@param lang string
---@param decision rift.lsp.Decision
---@return string
function M.explicit_list(lang, decision)
  local all = vim.list_extend(vim.deepcopy(decision.servers), decision.passed_over)
  local quoted = vim.tbl_map(function(name)
    return '"' .. name .. '"'
  end, all)
  return string.format(
    '"adapters": { "lsp": { "servers": { "%s": [%s] } } }',
    lang,
    table.concat(quoted, ', ')
  )
end

--- What this Neovim had enabled the first time each language was asked
--- about. See `M.detect`.
local detected = {}

---@class rift.lsp.Adapter
---@field name string
---@field languages string[] first entry is the language module to resolve
---@field filetypes string[]
---@field role 'primary'|'auxiliary' see `M.role`
---@field priority integer lower wins between primaries, see `M.priority`
---@field provision table delivery descriptor, see `provision.ensure`
---@field requires { bin: string, why: string, env: table<string, string>? }[] preflighted
---  before attach; `env` goes to the probe, for a `bin` that is a proxy (`cargo`)
---@field state boolean? give the server a writable `/opt/rift-state/<name>`
---@field watches_client_pid boolean? the server exits when it cannot see the
---  client pid, so `M.config` nulls `processId`; a property of the binary,
---  measured, never inferred from its language or delivery kind
---@field version fun(resolved: rift.Resolved): string?? a version derived
---  from the project, which a `.rift.json` pin still beats
---@field inject fun(ctx: rift.lsp.Ctx): table the `vim.lsp.config()` table,
---  normally `M.config(ctx, adapter, { args = ... })`

---@class rift.lsp.Ctx
---@field cfg table
---@field app table from `container.inspect`
---@field root string host project path
---@field resolved rift.Resolved from `languages.resolve`
---@field server_bin string in-container path, e.g. `/opt/rift/ty`
---@field name string tooling container name
---@field bin_mount string host dir mounted at `/opt/rift`
---@field extra_mounts table[] language's mounts plus this adapter's state
---@field state_dir string? in-container scratch dir, when `state` is set
---@field launch string[]? arguments that come before the server's own, for a
---  delivery whose entrypoint is a loader rather than the server (LLVM's
---  clangd through rift's runtime)
---@field entry string? in-container path of the script a `js_bundle` server
---  runs -- versioned when the version is pinned, so an adapter passes this
---  rather than working the path out for itself

--- The adapters are the files beside this one, and nowhere else.
---
--- Not the runtimepath: there any plugin could add an adapter by writing
--- `lua/rift/adapters/lsp/<name>.lua`, which would make the adapter shape
--- (this file's `rift.lsp.Adapter`, `rift.lsp.Ctx`, `M.config`, every
--- delivery descriptor) a public API by accident; and a file earlier on the
--- runtimepath would replace one of rift's own. The help file says the
--- adapters are internal; this is what makes that true.
local HERE = vim.fs.dirname((debug.getinfo(1, 'S').source:gsub('^@', '')))

--- Adapters a test put in for the session; see `M._register`.
local registered = {}

--- The adapter file names beside this one, as a set. Read once: they are
--- rift's own files, and they do not change while Neovim runs.
---@type table<string, true>?
local own

---@return table<string, true>
local function own_names()
  if not own then
    own = {}
    for entry, kind in vim.fs.dir(HERE) do
      local name = entry:match('^([%w_%-]+)%.lua$')
      if name and name ~= 'init' and (kind == 'file' or kind == 'link') then
        own[name] = true
      end
    end
  end
  return own
end

--- The module `get` last returned for each name, so the usual call is one
--- comparison rather than a look at where the module came from.
local loaded = {}

---@param file string
---@return string
local function real(file)
  return vim.uv.fs_realpath(file) or vim.fs.normalize(file)
end

--- Whether `mod` was loaded from `file`. Every adapter defines `inject`
--- in its own file, so where that function was compiled says where the
--- module came from.
---@param mod any
---@param file string
---@return boolean
local function from_file(mod, file)
  if type(mod) ~= 'table' or type(mod.inject) ~= 'function' then
    return false
  end
  local source = debug.getinfo(mod.inject, 'S').source
  return source:sub(1, 1) == '@' and real(source:sub(2)) == real(file)
end

--- Load the adapter module for `name`: rift's own file, never another
--- plugin's (see `HERE`).
---
--- Shares `package.loaded` with `require`, so the module a test or a
--- health check `require`s is the one this returns, and a field set on one
--- is seen through the other. A copy that `require` found somewhere else on
--- the runtimepath is replaced in `package.loaded` with rift's own, without
--- running the other file.
---@param name string
---@return rift.lsp.Adapter? adapter
---@return string? err
function M.get(name)
  if type(name) ~= 'string' or not name:match('^[%w_%-]+$') then
    return nil, string.format('rift: invalid server name `%s`', tostring(name))
  end

  if registered[name] then
    return registered[name], nil
  end

  -- "rift does not support this server" and "the adapter is broken" are
  -- different problems: only a name with no file is the first, and every
  -- failure after this point is reported as the second.
  if not own_names()[name] then
    return nil, string.format('rift: no LSP adapter for `%s`', name)
  end

  local modname = 'rift.adapters.lsp.' .. name
  local mod = package.loaded[modname]
  if mod == nil or not rawequal(mod, loaded[name]) then
    local file = HERE .. '/' .. name .. '.lua'
    if not from_file(mod, file) then
      local chunk, lerr = loadfile(file)
      if not chunk then
        return nil, string.format('rift: failed to load %s: %s', modname, lerr)
      end
      local ok, result = pcall(chunk, modname, file)
      if not ok then
        return nil, string.format('rift: failed to load %s: %s', modname, result)
      end
      mod = result
    end
    if type(mod) ~= 'table' or type(mod.inject) ~= 'function' then
      return nil, string.format('rift: %s does not implement inject()', modname)
    end
    package.loaded[modname] = mod
    loaded[name] = mod
  end

  return mod, nil
end

--- Add `mod` as the adapter for `name` for the rest of the session, ahead
--- of rift's own files. A test seam, so a spec can have a second adapter
--- for a language without writing one to disk; nothing in rift calls it.
---@param name string
---@param mod rift.lsp.Adapter
function M._register(name, mod)
  registered[name] = mod
end

--- Drop everything `M._register` added.
function M._reset()
  registered = {}
end

--- Every server rift has an adapter for: its own files, plus any a test
--- registered.
---
--- Listed from the directory rather than written out: an adapter file is
--- its own registration, which is what keeps adding a server to one small
--- file.
---@return string[] sorted, deduplicated
function M.names()
  local set = vim.tbl_extend('force', {}, own_names())
  for name in pairs(registered) do
    set[name] = true
  end
  local found = vim.tbl_keys(set)
  table.sort(found)
  return found
end

--- Every server rift has an adapter for that can serve `lang`.
---@param lang string
---@return string[] sorted, deduplicated
function M.candidates(lang)
  return vim.tbl_filter(function(name)
    local adapter = M.get(name)
    return adapter ~= nil and vim.tbl_contains(adapter.languages or {}, lang)
  end, M.names())
end

--- The servers for `lang` this Neovim already has enabled, however they were
--- enabled -- `vim.lsp.enable()` in a config, or a plugin that calls it.
---
--- The signal is `vim.lsp.is_enabled`, never `vim.lsp.config[name]`:
--- nvim-lspconfig ships an `lsp/<server>.lua` for hundreds of servers, so a
--- config resolves for all of them and says nothing about what the user
--- runs. Being enabled is a decision; having a config is not.
---
--- Memoised, so the answer holds for the whole session unless something
--- asks again: `forget()` clears it. Once rift has enabled a server itself,
--- `vim.lsp.is_enabled` says yes for it whatever the user did, so the guard
--- is asked first. It saw every `vim.lsp.enable` that was not rift's, and
--- `vim.lsp.is_enabled` is only the fallback for a server it has not seen.
---@param lang string
---@return string[]
function M.detect(lang)
  if not detected[lang] then
    local enabled = {}
    for _, name in ipairs(M.candidates(lang)) do
      local by_user = guard.user_enabled(name)
      if by_user == nil then
        by_user = vim.lsp.is_enabled(name)
      end
      if by_user then
        enabled[#enabled + 1] = name
      end
    end
    detected[lang] = enabled
  end

  return vim.deepcopy(detected[lang])
end

--- Drop the memoised detection so the next look is fresh. `:RiftInit` and
--- `:RiftDisconnect` call it: both are the user saying "work this out
--- again", and a config that enables its servers lazily may have run since
--- the last look. So does `session.redetect`, which runs when the user's
--- config enables one of rift's servers after the connect.
function M.forget()
  detected = {}
end

--- Whether `adapter` is the one server that answers for a buffer, or one
--- that attaches beside it.
---
--- A **primary** completes and type-checks: `ty`, `pyright`, `gopls`,
--- `clangd`. Two of them on one buffer publish contradictory diagnostics
--- over each other, so at most one attaches. An **auxiliary** lints or
--- formats and has no opinion about types: `ruff` and `biome` exist
--- precisely to run alongside a checker, and `ruff` is in Python's default
--- list for that reason.
---
--- An adapter that declares neither is treated as a primary of the worst
--- priority. That is the safe direction: a new adapter that forgets the
--- field still attaches when it is the only server for its language, and
--- loses to a declared primary rather than quietly becoming a second one.
---@param adapter rift.lsp.Adapter
---@return boolean
local function is_primary(adapter)
  return adapter.role ~= 'auxiliary'
end
M.is_primary = is_primary

--- Tie-break between primaries; lower wins. The numbers are the priority
--- column in `dev-docs/LSP_SUPPORT.md`, so the two stay in step.
---@param adapter rift.lsp.Adapter
---@return integer
local function priority_of(adapter)
  return tonumber(adapter.priority) or 99
end

--- Apply the one-primary rule to a candidate list.
---
--- Keeps every auxiliary and the single highest-priority primary, in the
--- order they arrived. Ties go to the first entry, and `candidates()` is
--- sorted, so the answer does not depend on the filesystem.
---
--- A name with no loadable adapter is kept rather than dropped: "rift has no
--- adapter for this" is `lsp.attach`'s error to report against the server
--- the user actually named, and swallowing it here would turn a typo in
--- `.rift.json` into a server that silently never attaches.
---@param names string[]
---@return string[] kept
---@return string[] passed_over primaries that lost
---@return string? primary the one that won
local function one_primary(names)
  local winner, best
  for _, name in ipairs(names) do
    local adapter = M.get(name)
    if adapter and is_primary(adapter) then
      local p = priority_of(adapter)
      if best == nil or p < best then
        winner, best = name, p
      end
    end
  end

  local kept, passed_over = {}, {}
  for _, name in ipairs(names) do
    local adapter = M.get(name)
    if adapter and is_primary(adapter) and name ~= winner then
      passed_over[#passed_over + 1] = name
    else
      kept[#kept + 1] = name
    end
  end

  return kept, passed_over, winner
end

---@class rift.lsp.Decision
---@field servers string[] what to attach
---@field source 'config'|'enabled'|'rule'|'default' where the list came from
---@field primary string? the primary that answers for the language
---@field passed_over string[] primaries dropped by the one-primary rule
---@field note rift.lsp.Note? what the language's own rule has to say about
---  its choice, when it has something to say; only for `source = 'rule'`

---@class rift.lsp.Note
---@field level 'info'|'warn'
---@field message string without the `rift: ` prefix
---@field advice string[]? what to do about it

--- Which servers to attach for `lang`, and why. Sources, in precedence
--- order:
---
--- 1. `cfg.adapters.lsp.servers[lang]` -- what `.rift.json` says, a string
---    or a list;
--- 2. what this Neovim already has enabled for the language;
--- 3. the language module's own rule, when it has one;
--- 4. rift's static default.
---
--- Step 2 is why a pyright user does not silently get `ty`. rift runs the
--- server they already chose, in a container, rather than choosing one for
--- them. Empty list for a language with no adapter and no default.
---
--- Step 3 needs a container probe, so it only runs when `ctx` is supplied --
--- health checks and tests call this without one and get the static default.
--- JavaScript is the only language with such a rule: `tsc` *is* the
--- TypeScript compiler, so a project pinned below 7 cannot use it at all and
--- the choice belongs to the project, not to rift. The rule may decide on
--- nothing, and says why in `note`, which the connect and `:checkhealth
--- rift.lsp` both show.
---
--- **Step 1 is exempt from the one-primary rule.** A list in `.rift.json` is
--- a decision the developer wrote down, two checkers included; rift does not
--- know better than a file they edited by hand. Every other source is rift
--- inferring, and inference that produces two checkers is a bug rather than
--- a choice -- `ty` and `pyright` both enabled in a config is much more
--- often "I tried both" than "I want both on every buffer".
---@param cfg table
---@param lang string
---@param ctx { app: table, root: string }? enables the language's own rule
---@return rift.lsp.Decision
function M.select(cfg, lang, ctx)
  local configured = M.configured(cfg, lang)
  if configured then
    local _, _, primary = one_primary(configured)
    return {
      servers = vim.deepcopy(configured),
      source = 'config',
      primary = primary,
      passed_over = {},
    }
  end

  local names, source, note = nil, nil, nil

  local enabled = M.detect(lang)
  if #enabled > 0 then
    names, source = enabled, 'enabled'
  elseif ctx and ctx.app and ctx.root then
    local languages = require('rift.languages')
    -- An empty list is an answer here, not a missing one: the rule decided
    -- that nothing can serve this project, and the static default must not
    -- overrule it.
    local chosen, why = languages.default_servers(cfg, ctx.app, ctx.root, lang)
    if chosen then
      names, source, note = chosen, 'rule', why
    end
  end

  if not names then
    names, source = vim.deepcopy(DEFAULTS[lang] or {}), 'default'
  end

  local kept, passed_over, primary = one_primary(names)
  return {
    servers = kept,
    source = source,
    primary = primary,
    passed_over = passed_over,
    note = note,
  }
end

--- Just the server list from `M.select`. The shape most callers want.
---@param cfg table
---@param lang string
---@param ctx { app: table, root: string }?
---@return string[]
function M.for_language(cfg, lang, ctx)
  return M.select(cfg, lang, ctx).servers
end

--- The `vim.lsp.config()` table every stdio server shares, so an adapter is
--- a descriptor plus one call rather than fifteen lines that differ in the
--- argv alone.
---
--- What every adapter contributes and nothing else: `cmd` through
--- `run.argv`, a `root_dir` that is the host path (path parity: the project
--- is mounted at itself, so the root the server reports back is one the
--- editor already understands), its `filetypes`, and the user's `settings`
--- from the override block. A server that watches the client pid gets
--- `before_init` nulling `processId`, derived from `watches_client_pid` so
--- the fact is declared once; `:checkhealth rift.lsp` still asks the
--- resolved hook what it does rather than trusting the flag.
---
--- `root_dir` is a function so it can decline. A string would have Neovim
--- start or reuse the client for every buffer of a matching filetype,
--- wherever the file lives, and a file outside the project gets a container
--- that cannot see its directory. Only a buffer under the project, or one
--- `remote.lua` fetched from the container (the second hop from a
--- dependency), gets the server; for anything else `on_dir` is never
--- called and nothing starts.
---
--- `spec.extra` is merged over the result for the rare adapter that needs
--- another field.
---@param ctx rift.lsp.Ctx
---@param adapter rift.lsp.Adapter
---@param spec { args: string[]?, extra: table? }?
---@return table config for `vim.lsp.config()`
function M.config(ctx, adapter, spec)
  spec = spec or {}
  local root = ctx.root

  local conf = {
    cmd = run.argv(ctx.cfg, {
      app = ctx.app,
      project = ctx.root,
      entrypoint = ctx.server_bin,
      -- A delivery started through a loader or wrapper (LLVM's clangd, rift's
      -- Node on a musl image) puts its own arguments first.
      args = vim.list_extend(vim.deepcopy(ctx.launch or {}), spec.args or {}),
      env = ctx.resolved.env,
      name = ctx.name,
      server = adapter.name,
      kind = 'lsp',
      bin_mount = ctx.bin_mount,
      extra_mounts = ctx.extra_mounts,
    }),
    root_dir = function(bufnr, on_dir)
      local name = vim.api.nvim_buf_get_name(bufnr)
      if vim.b[bufnr].rift_remote or (name ~= '' and path.under(name, root)) then
        return on_dir(root)
      end
      -- A dependency file `remote.lua` is about to fetch is not marked yet:
      -- Neovim's own filetype detection handles `BufNewFile` first, and its
      -- `FileType` is the only one that brings us here, since the one
      -- `remote.render` fires comes after `buftype=acwrite`, which Neovim's
      -- enable callback skips. The shim runs within this same event, so
      -- look again once it is over.
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(bufnr) and vim.b[bufnr].rift_remote then
          on_dir(root)
        end
      end)
    end,
    filetypes = adapter.filetypes,
    settings = vim.deepcopy(M.overrides(ctx.cfg, adapter.name).settings or {}),
  }

  if adapter.watches_client_pid then
    conf.before_init = function(params)
      params.processId = vim.NIL
    end
  end

  return vim.tbl_extend('force', conf, spec.extra or {})
end

--- The user's `adapters.lsp.overrides.<name>` block, always a table.
--- Adapters read `settings` from it; `provision` reads `version`.
---@param cfg table
---@param name string
---@return table
function M.overrides(cfg, name)
  local o = vim.tbl_get(cfg, 'adapters', 'lsp', 'overrides', name)
  return type(o) == 'table' and o or {}
end

--- Which version of `adapter`'s server to install, in precedence order:
--- the version rift itself pins (`provision.pin`, which `.rift.json`
--- cannot move: the pin is a checksum as much as a version, and a version
--- the developer names has none), then what the developer pinned in
--- `.rift.json`, then what the adapter derives from the project (`tsc`
--- *is* the TypeScript compiler, so the version the project depends on is
--- the only correct one), then nil for the latest release.
---
--- Here rather than in `provision`, which knows nothing about the LSP
--- registry and must not start to; and shared, because `lsp.attach` and
--- `:checkhealth rift.lsp` must ask for the same artifact.
---@param cfg table
---@param adapter rift.lsp.Adapter
---@param resolved rift.Resolved?
---@return string? version
function M.version(cfg, adapter, resolved)
  local rift_pin = (adapter.provision or {}).pin
  if rift_pin then
    return rift_pin.version
  end
  local pinned = M.overrides(cfg, adapter.name).version
  if pinned then
    return pinned
  end
  if resolved and type(adapter.version) == 'function' then
    return adapter.version(resolved)
  end
  return nil
end

return M
