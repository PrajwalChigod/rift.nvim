--- Python.
---
--- Starting a server asks the image nothing (`resolve`): `ty`, `pyright` and
--- `ruff` find the interpreter and `site-packages` themselves.
---
--- `introspect` is one `-c` round trip against the image's own interpreter:
--- `sys.path`, `sys.prefix` and the version are what that interpreter
--- reports, never a path rift assembled. For a debug adapter, which runs the
--- program with that interpreter. Missing Python is not an error here.
--- Servers that need it declare `python` in their `requires`, and the
--- preflight produces the error.
local languages = require('rift.languages')
local log = require('rift.log')
local run = require('rift.run')

local M = {}

M.name = 'python'

--- One statement, one JSON line on stdout. `json` is stdlib back to 2.6, so
--- this runs on any interpreter the image could plausibly ship.
local PROBE = 'import sys,json;'
  .. 'print(json.dumps({"path":sys.path,"prefix":sys.prefix,"version":sys.version}))'

--- Interpreters to try, in order.
---
--- An explicit `cfg.languages.python.interpreter` is taken verbatim and is
--- the only candidate: if the developer named one, a silent fallback to a
--- different interpreter would resolve a different `sys.path`.
--- Otherwise a `VIRTUAL_ENV` in the app's environment wins, because that is
--- the interpreter the image's entrypoint actually runs when several exist.
---@param cfg table
---@param app table
---@return string[]
local function candidates(cfg, app)
  local configured = vim.tbl_get(cfg, 'languages', 'python', 'interpreter')
  if configured and configured ~= '' and configured ~= 'auto' then
    return { configured }
  end

  local out = {}
  local venv = languages.env(app, 'VIRTUAL_ENV')
  if venv and venv ~= '' then
    out[#out + 1] = venv .. '/bin/python'
  end
  out[#out + 1] = 'python3'
  out[#out + 1] = 'python'
  return out
end

--- Decode one probe's stdout into `info` fields.
---@param stdout string
---@return table? info fields
local function parse(stdout)
  local ok, decoded = pcall(vim.json.decode, vim.trim(stdout))
  if not ok or type(decoded) ~= 'table' then
    return nil
  end

  local version = type(decoded.version) == 'string' and decoded.version:match('^%S+') or nil
  return {
    sys_path = type(decoded.path) == 'table' and decoded.path or {},
    prefix = type(decoded.prefix) == 'string' and decoded.prefix or nil,
    version = version,
  }
end

--- `env` stays empty: the interpreter is already the image's own, and
--- PYTHONPATH additions arrive with `python_package` delivery.
---@param _cfg table
---@param _app table from `container.inspect`
---@param root string host project path
---@return table resolved partial: `env` and `info`
function M.resolve(_cfg, _app, root)
  return { env = {}, workdir = root, info = {} }
end

--- What the image's interpreter reports about itself.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return table info `interpreter` (nil when none answered), `sys_path`,
---  `prefix`, `version`
function M.introspect(cfg, app, root)
  local tried = candidates(cfg, app)

  for _, interpreter in ipairs(tried) do
    local stdout, err = run.probe(cfg, app, root, interpreter, { '-c', PROBE })

    if stdout then
      local info = parse(stdout)
      if info then
        info.interpreter = interpreter
        return info
      end
      log.debug(
        string.format(
          'rift: python probe `%s` returned unparseable output: %s',
          interpreter,
          stdout
        )
      )
    else
      log.debug(string.format('rift: python probe `%s` failed: %s', interpreter, err))
    end
  end

  log.warn(
    string.format(
      'rift: no Python interpreter in image %s (tried %s); '
        .. 'servers that need one will not attach',
      app.image_ref or app.image,
      table.concat(tried, ', ')
    )
  )

  return {}
end

return M
