--- Delivery kind `release_dir`: a GitHub release that unpacks to a
--- **directory** the server cannot be separated from.
---
--- Descriptor:
---   `{ kind = 'release_dir',
---      repo = 'clangd/clangd',
---      asset = <pattern or function>,  -- as `static_binary`
---      dir = 'clangd',                 -- link name under the mount
---      subdir = 'bin',                 -- path from package root to the binary
---      bin = 'clangd' }`
---
--- `static_binary` fetches the same way but links one file, which is wrong
--- here: clangd resolves its bundled builtin headers (`lib/clang/<ver>/
--- include/stddef.h` and friends) relative to its own location, so a lone
--- binary fails on the first `#include`. `npm_binary` has the right layout
--- but the wrong source -- it resolves through the npm registry.
---
--- So this is the third combination: a release archive whose whole package
--- directory is linked into the mount, with the entrypoint at
--- `/opt/rift/<dir>/<subdir>/<bin>`.
---
--- The package directory inside the archive is **not** named in the
--- descriptor, because it carries the version (`clangd_22.1.6/`) and a pin
--- would have to be chased on every release. It is found from the binary
--- instead: locate `<bin>` in the extracted tree and climb back out through
--- `<subdir>`.
local log = require('rift.log')
local provision = require('rift.provision')
local static_binary = require('rift.provision.static_binary')

local M = {}

--- Host tools installing `desc` needs: the same fetch as `static_binary`.
M.host_tools = static_binary.host_tools

--- The binary's path **inside the container**.
---@param desc table
---@return string
function M.server_bin(desc)
  return string.format('%s/%s/%s/%s', provision.RIFT_BIN, desc.dir, desc.subdir, desc.bin)
end

--- The same file on the **host**, under the directory mounted at `/opt/rift`.
---@param bin_dir string
---@param desc table
---@return string
function M.host_bin(bin_dir, desc)
  return string.format('%s/%s/%s/%s', bin_dir, desc.dir, desc.subdir, desc.bin)
end

--- The package root holding `found`, given where the binary sits inside it.
---
--- `<pkg>/bin/clangd` with `subdir = 'bin'` gives `<pkg>`. A `subdir` of
--- several segments climbs once per segment, so the descriptor never has to
--- name the versioned directory the archive wraps everything in.
---@param found string absolute path of the binary
---@param subdir string
---@return string
function M.package_root(found, subdir)
  local dir = vim.fs.dirname(found)
  for _ in subdir:gmatch('[^/]+') do
    dir = vim.fs.dirname(dir)
  end
  return dir
end

--- The binary to run, given the one found inside its package directory:
--- the shared link for `latest`, the versioned file for a pin, which must
--- not move a link every other project reads.
---@param ctx rift.provision.Ctx
---@param found string the binary inside its version directory
---@return string? host_bin
---@return string? err
local function place(ctx, found)
  -- Release archives do not always carry the executable bit through, and the
  -- container may run as a different user than the host.
  vim.uv.fs_chmod(found, 493) -- 0755

  if ctx.version ~= 'latest' then
    return found, nil
  end

  local root = M.package_root(found, ctx.descriptor.subdir)
  local ok, lerr =
    provision.link(ctx.bin_dir .. '/' .. ctx.descriptor.dir, root:sub(#ctx.bin_dir + 2))
  if not ok then
    return nil, 'rift: ' .. lerr
  end
  return M.host_bin(ctx.bin_dir, ctx.descriptor), nil
end

--- Unpack `tag` into its own version directory, or reuse one already there,
--- and place the binary it holds.
---@param ctx rift.provision.Ctx
---@param tag string
---@return string? host_bin
---@return string? err
local function install(ctx, tag)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local dir = provision.version_dir(ctx, tag)

  -- A version already unpacked -- by an earlier pin, or by a link that has
  -- since been removed -- only needs placing.
  local found = provision.find_file(dir, desc.bin, 4)
  if found then
    return place(ctx, found)
  end

  local asset, aerr = static_binary.asset_name(desc, provision.platform_for(ctx), tag)
  if not asset then
    return nil, string.format('rift: cannot install %s: %s', name, aerr or 'no asset')
  end

  local url = string.format('https://github.com/%s/releases/download/%s/%s', desc.repo, tag, asset)
  log.progress(string.format('rift: downloading %s %s for %s…', name, tag, ctx.platform.id))

  local sums, cerr = provision.release_checksum(desc, url)
  if cerr then
    return nil, 'rift: ' .. cerr
  end

  local archive = provision.download_path(ctx.downloads, asset)
  local ok, derr = provision.download(url, archive, { checksum = sums })
  if not ok then
    return nil, 'rift: ' .. derr
  end

  local tmp = provision.stage_version(dir)
  local xok, xerr = provision.extract(archive, tmp, desc.strip)
  vim.fn.delete(archive)
  if not xok then
    vim.fn.delete(tmp, 'rf')
    return nil, 'rift: ' .. xerr
  end

  local staged = provision.find_file(tmp, desc.bin, 4)
  if not staged then
    vim.fn.delete(tmp, 'rf')
    return nil, string.format('rift: %s did not contain a `%s` binary', url, desc.bin)
  end

  -- `staged` is under the directory the commit moves away; the same relative
  -- path under `dir` is what survives it.
  local relative = staged:sub(#tmp + 2)
  local mok, merr = provision.commit_version(tmp, dir, relative)
  if not mok then
    return nil, 'rift: ' .. merr
  end

  local placed, perr = place(ctx, dir .. '/' .. relative)
  if not placed then
    return nil, perr
  end

  log.debug(string.format('rift: installed %s %s at %s', name, tag, placed))
  return placed, nil
end

---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local link_bin = M.host_bin(ctx.bin_dir, desc)

  for _, field in ipairs({ 'repo', 'dir', 'subdir', 'bin' }) do
    if type(desc[field]) ~= 'string' then
      return nil, string.format('rift: adapter `%s` declares an incomplete release_dir', name)
    end
  end

  -- Hot path: a single stat, no network -- unless what is linked was
  -- installed for a C library this image does not have, in which case it
  -- would exec straight into a 127.
  if ctx.version == 'latest' then
    if
      vim.fn.filereadable(link_bin) == 1
      and not provision.wrong_libc(ctx, ctx.bin_dir .. '/' .. desc.dir)
    then
      return link_bin, nil
    end
  else
    -- A pin runs from its own package directory rather than relinking the
    -- one every project shares.
    local found = provision.find_file(provision.version_dir(ctx, ctx.version), desc.bin, 4)
    if found then
      return place(ctx, found)
    end
  end

  if ctx.dry_run then
    return nil, provision.not_installed(desc.bin)
  end

  local tag = ctx.version
  if tag == 'latest' then
    local terr
    tag, terr = provision.github_latest(desc.repo, ctx.downloads)
    if not tag then
      return nil, 'rift: cannot resolve the latest ' .. name .. ' release: ' .. terr
    end
  end

  return install(ctx, tag)
end

--- Move the shared link to the newest release, for `:RiftUpdate`.
---@param ctx rift.provision.Ctx
---@return rift.provision.Update?
---@return string? err
function M.update(ctx)
  local tag, terr = provision.github_latest(ctx.descriptor.repo, ctx.downloads, { force = true })
  if not tag then
    return nil, 'rift: cannot resolve the latest ' .. ctx.adapter.name .. ' release: ' .. terr
  end

  local link = ctx.bin_dir .. '/' .. ctx.descriptor.dir
  return provision.updated(link, provision.version_dir(ctx, tag), tag, function()
    return install(ctx, tag)
  end)
end

return M
