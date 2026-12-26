--- `.rift.json` read/write: the per-developer, per-project binding.
local async = require('rift.async')
local log = require('rift.log')

local M = {}

local FILENAME = '.rift.json'

--- The `.rift.json` schema this build reads and writes. A file from a newer
--- rift is refused rather than misread; a file from an older one is
--- migrated in memory by `migrate` and rewritten in the current shape on
--- the next write.
M.SCHEMA_VERSION = 1

local defaults = {
  version = M.SCHEMA_VERSION,
  docker = { bin = 'docker', args = {} },
  run = { extra_args = {} },
}

--- Bring a decoded table up to the current shape, in place. Returns what
--- was changed, in words, for the log -- or nil when nothing was.
---
--- `adapters.lsp` once held language keys and `overrides` side by side
--- (`"python": "ty"` beside `"overrides": {...}`). Servers now live under
--- `adapters.lsp.servers`, so the two namespaces cannot collide and Phase 2's
--- `adapters.dap` copies a shape that has room for both.
---@param tbl table
---@return string? changed
local function migrate(tbl)
  local lsp = vim.tbl_get(tbl, 'adapters', 'lsp')
  if type(lsp) ~= 'table' or lsp.servers ~= nil then
    return nil
  end

  local servers, moved = {}, {}
  for key, value in pairs(lsp) do
    if key ~= 'overrides' then
      servers[key] = value
      moved[#moved + 1] = key
    end
  end
  if #moved == 0 then
    return nil
  end

  for _, key in ipairs(moved) do
    lsp[key] = nil
  end
  lsp.servers = servers
  table.sort(moved)
  return 'moved adapters.lsp.{' .. table.concat(moved, ',') .. '} under adapters.lsp.servers'
end

--- Files whose migration has been reported this session.
local migrated = {}

--- Fill in missing keys from `defaults` without touching keys the caller set.
---@param tbl table
---@return table
local function with_defaults(tbl)
  return vim.tbl_deep_extend('keep', tbl, vim.deepcopy(defaults))
end

--- A copy of the defaults: the engine to ask when no `.rift.json` names one.
---@return table
function M.defaults()
  return vim.deepcopy(defaults)
end

--- Sort a table's keys for deterministic, human-diffable output.
---@param tbl table
---@return table
local function sorted_keys(tbl)
  local keys = {}
  for k in pairs(tbl) do
    keys[#keys + 1] = k
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  return keys
end

--- Pretty-print a Lua value as indented, sorted-key JSON.
--- `vim.json.encode` only produces single-line output, so this walks the
--- value itself. Empty tables follow `vim.islist`: a plain `{}` and a
--- JSON-decoded `[]` both read as a list (see `:h vim.islist`), a
--- JSON-decoded `{}` does not, so both agree on `[]` vs `{}`.
---@param value any
---@param depth integer
---@return string
local function encode(value, depth)
  if type(value) ~= 'table' then
    return vim.json.encode(value)
  end

  local indent = string.rep('  ', depth)
  local child_indent = string.rep('  ', depth + 1)

  if next(value) == nil then
    return vim.islist(value) and '[]' or '{}'
  end

  if vim.islist(value) then
    local parts = {}
    for _, item in ipairs(value) do
      parts[#parts + 1] = child_indent .. encode(item, depth + 1)
    end
    return '[\n' .. table.concat(parts, ',\n') .. '\n' .. indent .. ']'
  end

  local parts = {}
  for _, k in ipairs(sorted_keys(value)) do
    parts[#parts + 1] = child_indent
      .. vim.json.encode(tostring(k))
      .. ': '
      .. encode(value[k], depth + 1)
  end
  return '{\n' .. table.concat(parts, ',\n') .. '\n' .. indent .. '}'
end

--- `value` as sorted-key JSON: the same table always encodes the same way,
--- so the result can be hashed and compared.
---@param value any
---@return string
function M.encode_sorted(value)
  return encode(value, 0)
end

--- Every file name `docker compose` looks for, in its own order.
M.COMPOSE_FILES = { 'docker-compose.yml', 'docker-compose.yaml', 'compose.yml', 'compose.yaml' }

--- Project root: the nearest ancestor with `.rift.json`; failing that, the
--- nearest with `.git` or a compose file, whichever is closer, so a
--- monorepo with compose in `backend/` roots there; failing both, cwd.
---@return string
function M.root()
  return vim.fs.root(0, { FILENAME, vim.list_extend({ '.git' }, M.COMPOSE_FILES) })
    or vim.fn.getcwd()
end

--- Path to `root`'s `.rift.json`, whether or not it exists.
---@param root string
---@return string
function M.path(root)
  return root .. '/' .. FILENAME
end

--- The keys rift defines, level by level, for the unknown-key warning: `true`
--- is a value, a table is a level of its own. The levels whose keys are
--- language or server names are walked by `validate` itself.
local KNOWN = {
  version = true,
  container = {
    compose_service = true,
    compose_project = true,
    name = true,
    id = true,
    image = true,
  },
  docker = { bin = true, args = true },
  run = { extra_args = true },
  languages = true,
  adapters = {
    lsp = { servers = true, overrides = true },
    dap = { aliases = true, overrides = true },
  },
  volumes = true,
}

--- The keys under `languages.<lang>`, per language. A language not listed
--- has none.
local LANGUAGE_KEYS = {
  c = { build_dir = true },
  cpp = { build_dir = true },
  python = { interpreter = true },
}

--- The keys under `adapters.lsp.overrides.<server>`.
local OVERRIDE_KEYS = { version = true, settings = true, source = true }

--- Warn about every key of `tbl` that `known` does not list, recursing into
--- the levels `known` defines. Appends to `out`.
---@param tbl table
---@param known table<string, true|table>
---@param prefix string key path of `tbl`, `''` at the top
---@param out string[]
local function unknown_keys(tbl, known, prefix, out)
  for _, key in ipairs(sorted_keys(tbl)) do
    local path = prefix .. tostring(key)
    local want = known[key]
    if want == nil then
      out[#out + 1] = string.format('unknown key `%s`', path)
    elseif type(want) == 'table' and type(tbl[key]) == 'table' then
      unknown_keys(tbl[key], want, path .. '.', out)
    end
  end
end

local function is_object(v)
  return type(v) == 'table' and (next(v) == nil or not vim.islist(v))
end

local function list_of_strings(v)
  return vim.islist(v) and vim.iter(v):all(function(x)
    return type(x) == 'string'
  end)
end

local function optional_string(tbl, key)
  return tbl[key] == nil or type(tbl[key]) == 'string'
end

--- The refusal for a server rift has replaced: which one took its place,
--- since when, and why the entry cannot simply be renamed.
---@param path string
---@param name string
---@return string
local function replaced(path, name)
  local r = require('rift.adapters.lsp').REPLACED[name]
  return string.format(
    '%s: `%s` was replaced by `%s` in rift %s; name `%s` instead (%s)',
    path,
    name,
    r.by,
    r.since,
    r.by,
    r.note
  )
end

--- Check `adapters.dap`: which nvim-dap types rift answers for, and the
--- version of each debug adapter.
---@param dap any
---@param warnings string[] appended to
---@return string? err
local function validate_dap(dap, warnings)
  local debuggers = require('rift.adapters.dap')
  if not is_object(dap) then
    return 'adapters.dap: expected an object'
  end
  for _, key in ipairs({ 'aliases', 'overrides' }) do
    if dap[key] ~= nil and not is_object(dap[key]) then
      return string.format('adapters.dap.%s: expected an object', key)
    end
  end

  for _, kind in ipairs(sorted_keys(dap.aliases or {})) do
    local path, name = 'adapters.dap.aliases.' .. kind, dap.aliases[kind]
    if name ~= false and type(name) ~= 'string' then
      return path .. ': expected the name of a debug adapter, or false'
    end
    if name and not debuggers.get(name) then
      return string.format("%s: unknown debug adapter '%s'", path, name)
    end
  end

  for _, name in ipairs(sorted_keys(dap.overrides or {})) do
    local path, o = 'adapters.dap.overrides.' .. name, dap.overrides[name]
    if not debuggers.get(name) then
      return string.format("%s: unknown debug adapter '%s'", path, name)
    end
    if not is_object(o) then
      return path .. ': expected an object'
    end
    if not optional_string(o, 'version') then
      return path .. '.version: expected a string'
    end
    unknown_keys(o, { version = true }, path .. '.', warnings)
  end
  return nil
end

--- Check a decoded, migrated `.rift.json` for values of the wrong type and
--- names rift does not know. Defaults are never validated: `read` runs this
--- before they are applied.
---
--- A wrong value is an error: rift would fail later and further from the
--- cause, or attach nothing and not say why. An unknown key is only a
--- warning: it is ignored, and a file from a newer rift may carry one.
---@param tbl table
---@return string? err the first problem, naming its key path
---@return string[] warnings unknown keys, in key order
function M.validate(tbl)
  local warnings = {}
  local function fail(path, want)
    return string.format('%s: expected %s', path, want), warnings
  end

  if tbl.docker ~= nil then
    local d = tbl.docker
    if not is_object(d) then
      return fail('docker', 'an object')
    end
    if d.bin ~= nil and (type(d.bin) ~= 'string' or d.bin == '') then
      return fail('docker.bin', 'a non-empty string')
    end
    if d.args ~= nil and not list_of_strings(d.args) then
      return fail('docker.args', 'a list of strings')
    end
  end

  if tbl.run ~= nil then
    if not is_object(tbl.run) then
      return fail('run', 'an object')
    end
    if tbl.run.extra_args ~= nil and not list_of_strings(tbl.run.extra_args) then
      return fail('run.extra_args', 'a list of strings')
    end
  end

  if tbl.container ~= nil then
    local c = tbl.container
    if not is_object(c) then
      return fail('container', 'an object')
    end
    for _, key in ipairs({ 'compose_service', 'compose_project', 'name', 'id', 'image' }) do
      if not optional_string(c, key) then
        return fail('container.' .. key, 'a string')
      end
    end
    if not (c.compose_service or c.name or c.id) then
      return fail('container', 'at least one of compose_service, name, id')
    end
  end

  -- Required here, not at the top: `config` is loaded at startup, the
  -- registries only once a file names a language or a server.
  local languages = require('rift.languages')
  local adapters = require('rift.adapters.lsp')

  if tbl.languages ~= nil then
    local l = tbl.languages
    if not is_object(l) then
      return fail('languages', 'an object')
    end
    if l.enabled ~= nil then
      if not list_of_strings(l.enabled) then
        return fail('languages.enabled', 'a list of strings')
      end
      for _, name in ipairs(l.enabled) do
        if not languages.get(name) then
          return string.format("languages.enabled: unknown language '%s'", name), warnings
        end
      end
    end
    for _, name in ipairs(sorted_keys(l)) do
      local path = 'languages.' .. name
      if name ~= 'enabled' and not languages.get(name) then
        warnings[#warnings + 1] = string.format('unknown key `%s`', path)
      elseif name ~= 'enabled' then
        if not is_object(l[name]) then
          return fail(path, 'an object')
        end
        -- Every per-language key rift defines is a string.
        for _, key in ipairs(sorted_keys(LANGUAGE_KEYS[name] or {})) do
          if not optional_string(l[name], key) then
            return fail(path .. '.' .. key, 'a string')
          end
        end
        unknown_keys(l[name], LANGUAGE_KEYS[name] or {}, path .. '.', warnings)
      end
    end
  end

  local lsp = vim.tbl_get(tbl, 'adapters', 'lsp')
  if tbl.adapters ~= nil and not is_object(tbl.adapters) then
    return fail('adapters', 'an object')
  end
  if lsp ~= nil and not is_object(lsp) then
    return fail('adapters.lsp', 'an object')
  end

  local servers = lsp and lsp.servers
  if servers ~= nil then
    if not is_object(servers) then
      return fail('adapters.lsp.servers', 'an object')
    end
    for _, lang in ipairs(sorted_keys(servers)) do
      local path = 'adapters.lsp.servers.' .. lang
      if not languages.get(lang) then
        return string.format("%s: unknown language '%s'", path, lang), warnings
      end
      local names = servers[lang]
      if type(names) == 'string' then
        names = { names }
      end
      if not list_of_strings(names) then
        return fail(path, 'a server name or a list of them')
      end
      for _, name in ipairs(names) do
        if adapters.REPLACED[name] then
          return replaced(path, name), warnings
        end
        if not adapters.get(name) then
          return string.format("%s: unknown server '%s'", path, name), warnings
        end
      end
    end
  end

  local overrides = lsp and lsp.overrides
  if overrides ~= nil then
    if not is_object(overrides) then
      return fail('adapters.lsp.overrides', 'an object')
    end
    for _, name in ipairs(sorted_keys(overrides)) do
      local path = 'adapters.lsp.overrides.' .. name
      local o = overrides[name]
      if adapters.REPLACED[name] then
        return replaced(path, name), warnings
      end
      if not is_object(o) then
        return fail(path, 'an object')
      end
      if not optional_string(o, 'version') then
        return fail(path .. '.version', 'a string')
      end
      -- A version for a server rift pins would run something rift cannot
      -- vouch for; `adapters.version` ignores it, and this says so.
      local adapter = o.version and adapters.get(name)
      local pin = adapter and (adapter.provision or {}).pin
      if pin then
        warnings[#warnings + 1] = string.format(
          '`%s.version` is not used: rift pins %s to %s, checked against its sha512',
          path,
          name,
          pin.version
        )
      end
      if o.settings ~= nil and not is_object(o.settings) then
        return fail(path .. '.settings', 'an object')
      end
      -- Where the server comes from: rift's download, or the image's own
      -- (RIFT-11 P5). Only a server whose adapter can run the image's copy.
      if o.source ~= nil then
        if o.source ~= 'download' and o.source ~= 'image' then
          return fail(path .. '.source', '"download" or "image"')
        end
        local a = adapters.get(name)
        if o.source == 'image' and not (a and a.image_source) then
          return string.format(
            '%s.source: "image" is supported only for clangd, not for %s',
            path,
            name
          ),
            warnings
        end
      end
      unknown_keys(o, OVERRIDE_KEYS, path .. '.', warnings)
    end
  end

  local dap = vim.tbl_get(tbl, 'adapters', 'dap')
  if dap ~= nil then
    local err = validate_dap(dap, warnings)
    if err then
      return err, warnings
    end
  end

  unknown_keys(tbl, KNOWN, '', warnings)
  return nil, warnings
end

--- Warnings already shown, keyed `<file>\0<warning>`: `read` runs on every
--- connect, and one per session is enough.
local warned = {}

--- Read `root`'s `.rift.json` as written: decoded, migrated in memory,
--- validated, `version` stamped. No defaults, so what `update` writes back
--- is only what the file held.
---
--- Returns `{ version = 1 }` if the file is absent. Returns `nil, err` when
--- the file does not parse, is from a newer schema or fails validation,
--- after logging `err` -- callers must treat `nil` as "do not proceed".
---@param root string
---@return table? tbl
---@return string? err one line, naming the file
function M.read(root)
  local file = M.path(root)
  if vim.fn.filereadable(file) == 0 then
    return { version = M.SCHEMA_VERSION }
  end

  local function refuse(err)
    log.error('rift: ' .. err)
    return nil, err
  end

  local content = table.concat(vim.fn.readfile(file), '\n')
  local ok, decoded = pcall(vim.json.decode, content)
  if not ok then
    return refuse(string.format('%s is not valid JSON: %s', file, decoded))
  end
  if type(decoded) ~= 'table' or vim.islist(decoded) then
    return refuse(string.format('%s is not a JSON object', file))
  end

  -- A newer schema is refused, not guessed at: a key this build does not
  -- know how to read could mean anything, and "do not proceed" is the one
  -- answer that cannot start the wrong container.
  if type(decoded.version) == 'number' and decoded.version > M.SCHEMA_VERSION then
    return refuse(
      string.format(
        '%s is schema version %d, but this rift reads version %d; upgrade rift.nvim',
        file,
        decoded.version,
        M.SCHEMA_VERSION
      )
    )
  end

  local changed = migrate(decoded)
  if changed and not migrated[file] then
    -- Once per file per session: `load` runs on every connect, and the file
    -- keeps its old shape until something writes it back.
    migrated[file] = true
    log.info(
      string.format('rift: migrated %s in memory (%s); rewritten on next save', file, changed)
    )
  end
  decoded.version = M.SCHEMA_VERSION

  local err, warnings = M.validate(decoded)
  if err then
    return refuse(string.format('%s: %s', file, err))
  end
  for _, warning in ipairs(warnings) do
    local key = file .. '\0' .. warning
    if not warned[key] then
      warned[key] = true
      log.warn(string.format('rift: %s: %s', file, warning))
    end
  end

  return decoded
end

--- `root`'s `.rift.json` with rift's defaults filled in, for everything that
--- uses the config. `nil, err` exactly when `read` refuses the file.
---@param root string
---@return table? cfg
---@return string? err
function M.load(root)
  local tbl, err = M.read(root)
  if not tbl then
    return nil, err
  end
  return with_defaults(tbl)
end

--- Encode `tbl` as pretty JSON and write it to `root`'s `.rift.json`
--- atomically (temp file + rename).
---@param root string
---@param tbl table
---@return boolean ok
function M.save(root, tbl)
  local file = M.path(root)
  local tmp = string.format('%s.tmp.%d', file, vim.fn.getpid())

  -- What is written is always the current shape: `read` migrated it.
  tbl.version = M.SCHEMA_VERSION

  local fd = io.open(tmp, 'w')
  if not fd then
    log.error('rift: failed to open ' .. tmp .. ' for writing')
    return false
  end
  fd:write(encode(tbl, 0) .. '\n')
  fd:close()

  local ok, err = os.rename(tmp, file)
  if not ok then
    log.error(string.format('rift: failed to write %s: %s', file, err))
    os.remove(tmp)
    return false
  end

  return true
end

--- Parse-modify-write: read `root`'s config as written, call `fn(tbl)` to
--- mutate it in place, then save. Preserves keys `fn` does not touch and
--- adds none of rift's defaults. Returns the table written, or `nil`
--- (without writing) if the read fails.
---@param root string
---@param fn fun(tbl: table)
---@return table?
function M.update(root, fn)
  local tbl = M.read(root)
  if tbl == nil then
    return nil
  end

  fn(tbl)

  if not M.save(root, tbl) then
    return nil
  end

  return tbl
end

--- The exclude file git reads for `root`. Ask git: in a worktree or a
--- submodule `.git` is a file, and the file lives in the common directory.
--- Without git, the plain checkout's path.
---@param root string
---@return string
local function exclude_path(root)
  local result = async.system({ 'git', '-C', root, 'rev-parse', '--git-path', 'info/exclude' })
  if result and result.code == 0 then
    local path = vim.trim(result.stdout)
    -- relative to the cwd, which is `root` (`-C`)
    if path ~= '' then
      return vim.startswith(path, '/') and path or (root .. '/' .. path)
    end
  end
  return root .. '/.git/info/exclude'
end

--- If `.rift.json` isn't already git-ignored, append it to git's exclude
--- file (never `.gitignore`, which is shared).
---@param root string
function M.ensure_excluded(root)
  local exclude_file = exclude_path(root)
  if vim.fn.filereadable(exclude_file) == 0 then
    return
  end

  local result = async.system({ 'git', 'check-ignore', '-q', FILENAME }, { cwd = root })
  if not result or result.code == 0 then
    return
  end

  local fd = io.open(exclude_file, 'a')
  if not fd then
    log.error('rift: failed to open ' .. exclude_file)
    return
  end
  fd:write(FILENAME .. '\n')
  fd:close()
  log.info('rift: added ' .. FILENAME .. ' to ' .. exclude_file)
end

--- Delete `root`'s `.rift.json`.
---@param root string
---@return boolean removed false when there was no file to remove
function M.remove(root)
  return os.remove(M.path(root)) ~= nil
end

--- A `.rift.json` git does not ignore, in any worktree of `root`'s
--- repository, or nil when there is none.
---@param root string
---@return string?
local function unignored_binding(root)
  local result = async.system({ 'git', '-C', root, 'worktree', 'list', '--porcelain' })
  if not result or result.code ~= 0 then
    return nil
  end
  for worktree in result.stdout:gmatch('worktree ([^\n]+)') do
    local files = async.system({
      'git',
      '-C',
      worktree,
      'ls-files',
      '--others',
      '--exclude-standard',
      '--',
      ':(glob)**/' .. FILENAME,
    })
    local file = files and files.code == 0 and files.stdout:match('[^\n]+')
    if file then
      return worktree .. '/' .. file
    end
  end
  return nil
end

--- Take the `.rift.json` line back out of git's exclude file: the one
--- `ensure_excluded` adds. Every other line stays as it is.
---
--- The exclude file is the repository's, shared by all its worktrees (and by
--- every project inside one checkout). When another binding would show up
--- in `git status` without the line, it goes back, and its path is returned.
---@param root string
---@return boolean removed
---@return string? kept_for a `.rift.json` that still needs the line
function M.unexclude(root)
  local exclude_file = exclude_path(root)
  if vim.fn.filereadable(exclude_file) == 0 then
    return false
  end

  local lines = vim.fn.readfile(exclude_file)
  local kept = vim.tbl_filter(function(line)
    return line ~= FILENAME
  end, lines)
  if #kept == #lines then
    return false
  end

  if vim.fn.writefile(kept, exclude_file) ~= 0 then
    log.error('rift: failed to write ' .. exclude_file)
    return false
  end

  local other = unignored_binding(root)
  if other then
    if vim.fn.writefile(lines, exclude_file) ~= 0 then
      log.error('rift: failed to write ' .. exclude_file)
    end
    return false, other
  end
  return true
end

return M
