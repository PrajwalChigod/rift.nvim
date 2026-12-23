--- Delivery kind `go_source`: build a small Go program that ships with rift
--- (`tools/<name>`) in a throwaway `golang` container.
---
--- Keyed by the digest of its source, so an updated rift rebuilds it and
--- nothing else ever does. No network: the program uses only Go's standard
--- library.
local docker = require('rift.docker')
local log = require('rift.log')
local provision = require('rift.provision')
local run = require('rift.run')

local M = {}

---@return string[]
function M.host_tools()
  return {}
end

--- Where the sources of `tools/<name>` are on the host.
---@param name string
---@return string
local function source_dir(name)
  local here = debug.getinfo(1, 'S').source:sub(2)
  return vim.fs.normalize(vim.fs.dirname(here) .. '/../../../tools/' .. name)
end

---@param dir string
---@return string
local function digest(dir)
  local parts = {}
  for _, file in ipairs({ 'go.mod', 'main.go' }) do
    parts[#parts + 1] = table.concat(vim.fn.readfile(dir .. '/' .. file), '\n')
  end
  return vim.fn.sha256(table.concat(parts, '\0')):sub(1, 12)
end

---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local src = source_dir(desc.source)
  local dir = string.format('%s/versions/%s/%s', ctx.bin_dir, name, digest(src))
  local built = dir .. '/' .. desc.bin
  if vim.uv.fs_stat(built) then
    return built, nil
  end
  if ctx.dry_run then
    return nil, provision.not_installed(desc.bin)
  end

  log.progress('rift: building ' .. name .. '…')
  local tmp = provision.stage_version(dir)
  local _, code, stderr = docker.exec(
    run.builder_argv(ctx.cfg, {
      image = desc.builder_image,
      platform = ctx.platform.id,
      project = ctx.root,
      name = run.name(ctx.root, 'build-' .. name),
      kind = 'build',
      entrypoint = 'go',
      args = {
        'build',
        '-C',
        '/src',
        '-buildvcs=false',
        '-trimpath',
        '-ldflags=-s -w',
        '-o',
        '/out/' .. desc.bin,
        '.',
      },
      env = { CGO_ENABLED = '0', GOCACHE = '/tmp/gocache', GOPATH = '/tmp/go', HOME = '/tmp' },
      mounts = {
        { source = src, destination = '/src', readonly = true },
        { source = tmp, destination = '/out' },
      },
    }),
    { timeout = 300000 }
  )
  if code ~= 0 then
    vim.fn.delete(tmp, 'rf')
    return nil, string.format('rift: building %s failed: %s', name, vim.trim(stderr))
  end
  local ok, err = provision.commit_version(tmp, dir, desc.bin)
  if not ok then
    return nil, 'rift: ' .. err
  end
  return built, nil
end

return M
