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
}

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

--- Servers to attach for `lang`: `cfg.adapters.lsp[lang]` (a string or a
--- list) if set, else the default. Empty list for a language rift has no
--- default for.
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
