--- Delivery kind `python_package`: a pure-Python wheel from PyPI, unzipped
--- into the host cache. No pip, on the host or in the image.
---
--- Descriptor:
---   `{ kind = 'python_package', package = 'debugpy', bin = 'debugpy' }`
---
--- `bin` is the importable directory inside the wheel. Only a
--- `py*-none-any` wheel is taken: one with compiled parts would tie the
--- cache to one Python version and one C library.
local provision = require('rift.provision')
local log = require('rift.log')

local M = {}

---@return string[]
function M.host_tools()
  return { 'curl', 'unzip', 'shasum' }
end

--- The pure wheel of `version` from PyPI's JSON answer.
---@param body string
---@return { version: string, url: string, sha256: string, filename: string, python: string? }?
---@return string? err
function M.parse(body)
  local ok, decoded = pcall(vim.json.decode, body)
  if not ok or type(decoded) ~= 'table' or type(decoded.urls) ~= 'table' then
    return nil, 'unreadable answer from pypi.org'
  end
  for _, file in ipairs(decoded.urls) do
    if file.packagetype == 'bdist_wheel' and file.filename:match('%-none%-any%.whl$') then
      return {
        version = decoded.info.version,
        url = file.url,
        sha256 = file.digests.sha256,
        filename = file.filename,
        python = type(decoded.info.requires_python) == 'string' and decoded.info.requires_python
          or nil,
      }
    end
  end
  return nil, 'no pure-Python wheel is published'
end

--- Whether a Python `version` is one `spec` allows. Of a specifier like
--- `>=3.8,<4` only the lower bound is read, which is all a package that
--- still works on new Pythons sets.
---@param spec string?
---@param version string?
---@return boolean
function M.runs_on(spec, version)
  local floor = spec and spec:match('>=%s*([%d.]+)')
  local want, have = vim.version.parse(floor or ''), vim.version.parse(version or '')
  return not want or not have or vim.version.ge(have, want)
end

---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local link = ctx.bin_dir .. '/lib/python/' .. desc.package
  local versions = ctx.bin_dir .. '/versions/' .. name

  if ctx.version == 'latest' then
    if vim.fn.isdirectory(link .. '/' .. desc.bin) == 1 then
      return link .. '/' .. desc.bin, nil
    end
  else
    local pinned = versions .. '/' .. ctx.version .. '/' .. desc.bin
    if vim.fn.isdirectory(pinned) == 1 then
      return pinned, nil
    end
  end

  if ctx.dry_run then
    return nil, provision.not_installed(desc.package)
  end

  local api = ctx.version == 'latest'
      and string.format('https://pypi.org/pypi/%s/json', desc.package)
    or string.format('https://pypi.org/pypi/%s/%s/json', desc.package, ctx.version)
  local body, ferr = provision.fetch(api)
  if not body then
    return nil, 'rift: ' .. ferr
  end
  local wheel, werr = M.parse(body)
  if not wheel then
    return nil, string.format('rift: cannot install %s: %s', desc.package, werr)
  end

  if not M.runs_on(wheel.python, ctx.language_version) then
    return nil,
      string.format(
        'rift: %s %s needs Python %s and the image has %s; pin an older version in .rift.json',
        desc.package,
        wheel.version,
        wheel.python,
        ctx.language_version
      )
  end

  local dir = versions .. '/' .. wheel.version
  if vim.fn.isdirectory(dir .. '/' .. desc.bin) == 0 then
    log.progress(string.format('rift: downloading %s %s…', desc.package, wheel.version))
    local file = provision.download_path(ctx.downloads, wheel.filename)
    local ok, derr = provision.download(wheel.url, file, { checksum = { sha256 = wheel.sha256 } })
    if not ok then
      return nil, 'rift: ' .. derr
    end
    local tmp = provision.stage_version(dir)
    local xok, xerr = provision.extract(file, tmp)
    vim.fn.delete(file)
    if not xok then
      vim.fn.delete(tmp, 'rf')
      return nil, 'rift: ' .. xerr
    end
    local mok, merr = provision.commit_version(tmp, dir, desc.bin)
    if not mok then
      return nil, 'rift: ' .. merr
    end
  end

  if ctx.version ~= 'latest' then
    return dir .. '/' .. desc.bin, nil
  end
  local ok, lerr =
    provision.link(link, provision.climb(ctx.bin_dir, link) .. dir:sub(#ctx.bin_dir + 2))
  if not ok then
    return nil, 'rift: ' .. lerr
  end
  return link .. '/' .. desc.bin, nil
end

return M
