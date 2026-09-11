--- LSP adapter registry: one module per language server.
---
--- An adapter owns three things and nothing else — how its artifact is
--- delivered (`provision`), what the image must already contain
--- (`requires`), and how to turn a resolved toolchain into a
--- `vim.lsp.config()` table (`inject`). It never assembles docker flags of
--- its own; `run.argv` does that, so Phase 2 can change them in one place.
local M = {}

--- Servers attached for a language when `.rift.json` does not say.
--- A list because a language may attach several (a checker plus a linter).
local DEFAULTS = {
  python = { 'ty' },
  go = { 'gopls' },
}

--- What this Neovim had enabled the first time each language was asked
--- about. See `M.detect`.
local detected = {}

---@class rift.lsp.Adapter
---@field name string
---@field languages string[] first entry is the language module to resolve
---@field filetypes string[]
---@field provision table delivery descriptor, see `provision.ensure`
---@field requires { bin: string, why: string }[] preflighted before attach
---@field inject fun(ctx: rift.lsp.Ctx): table the `vim.lsp.config()` table

---@class rift.lsp.Ctx
---@field cfg table
---@field app table from `container.inspect`
---@field root string host project path
---@field resolved rift.Resolved from `languages.resolve`
---@field server_bin string in-container path, e.g. `/opt/rift/ty`
---@field name string tooling container name
---@field bin_mount string host dir mounted at `/opt/rift`

--- Load the adapter module for `name`.
---@param name string
---@return rift.lsp.Adapter? adapter
---@return string? err
function M.get(name)
  if type(name) ~= 'string' or not name:match('^[%w_%-]+$') then
    return nil, string.format('rift: invalid server name `%s`', tostring(name))
  end

  local modname = 'rift.adapters.lsp.' .. name
  local ok, mod = pcall(require, modname)
  if not ok then
    -- "rift does not support this server" and "the adapter is broken" are
    -- different problems; do not report the second as the first.
    if tostring(mod):match("module '" .. vim.pesc(modname) .. "' not found") then
      return nil, string.format('rift: no LSP adapter for `%s`', name)
    end
    return nil, string.format('rift: failed to load %s: %s', modname, mod)
  end

  if type(mod) ~= 'table' or type(mod.inject) ~= 'function' then
    return nil, string.format('rift: %s does not implement inject()', modname)
  end

  return mod, nil
end

--- Every server rift has an adapter for that can serve `lang`.
---
--- Globbed rather than listed: an adapter file is its own registration,
--- which is what keeps the rest of the rollout to one small file each.
---@param lang string
---@return string[] sorted, deduplicated
function M.candidates(lang)
  local seen, found = {}, {}

  for _, file in ipairs(vim.api.nvim_get_runtime_file('lua/rift/adapters/lsp/*.lua', true)) do
    local name = vim.fn.fnamemodify(file, ':t:r')
    if name ~= 'init' and not seen[name] then
      seen[name] = true
      local adapter = M.get(name)
      if adapter and vim.tbl_contains(adapter.languages or {}, lang) then
        found[#found + 1] = name
      end
    end
  end

  table.sort(found)
  return found
end

--- The servers for `lang` this Neovim already has enabled, however they were
--- enabled -- `vim.lsp.enable()` in a config, or a plugin that calls it.
---
--- The signal is `vim.lsp.is_enabled`, never `vim.lsp.config[name]`:
--- nvim-lspconfig ships an `lsp/<server>.lua` for hundreds of servers, so a
--- config resolves for all of them and says nothing about what the user
--- runs. Being enabled is a decision; having a config is not.
---
--- Memoised for the life of the session, because rift enables whatever it
--- attaches: a second look would read rift's own choice back as the user's.
--- `forget()` clears it.
---@param lang string
---@return string[]
function M.detect(lang)
  if not detected[lang] then
    local enabled = {}
    for _, name in ipairs(M.candidates(lang)) do
      if vim.lsp.is_enabled(name) then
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
--- the last look.
function M.forget()
  detected = {}
end

--- Servers to attach for `lang`, in order of precedence:
---
--- 1. `cfg.adapters.lsp[lang]` -- what `.rift.json` says, a string or a list;
--- 2. what this Neovim already has enabled for the language;
--- 3. rift's own default.
---
--- Step 2 is why a pyright user does not silently get `ty`. rift runs the
--- server they already chose, in a container, rather than choosing one for
--- them. Empty list for a language with no adapter and no default.
---@param cfg table
---@param lang string
---@return string[]
function M.for_language(cfg, lang)
  local configured = vim.tbl_get(cfg, 'adapters', 'lsp', lang)
  if type(configured) == 'string' then
    return { configured }
  end
  if vim.islist(configured) and #configured > 0 then
    return vim.deepcopy(configured)
  end

  local enabled = M.detect(lang)
  if #enabled > 0 then
    return enabled
  end

  return vim.deepcopy(DEFAULTS[lang] or {})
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

return M
