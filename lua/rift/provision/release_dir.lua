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

--- What must be in the cache for this kind to run, for `:checkhealth`.
---@param bin_dir string
---@param desc table
---@return { path: string, what: string }[]
function M.host_artifacts(bin_dir, desc)
  return { { path = M.host_bin(bin_dir, desc), what = desc.bin } }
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

---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local link_bin = M.host_bin(ctx.bin_dir, desc)
  local link_dir = ctx.bin_dir .. '/' .. desc.dir

  for _, field in ipairs({ 'repo', 'dir', 'subdir', 'bin' }) do
    if type(desc[field]) ~= 'string' then
      return nil, string.format('rift: adapter `%s` declares an incomplete release_dir', name)
    end
  end

  -- Hot path: a single stat, no network -- unless what is linked was
  -- installed for a C library this image does not have, in which case it
  -- would exec straight into a 127.
  if
    ctx.version == 'latest'
    and vim.fn.filereadable(link_bin) == 1
    and not provision.wrong_libc(ctx, link_dir)
  then
    return link_bin, nil
  end

  local tag = ctx.version
  if tag == 'latest' then
    local terr
    tag, terr = provision.github_latest(desc.repo, ctx.downloads)
    if not tag then
      return nil, 'rift: cannot resolve the latest ' .. name .. ' release: ' .. terr
    end
  end

  local dir = provision.version_dir(ctx, tag)

  -- A pinned version already unpacked only needs relinking.
  local found = provision.find_file(dir, desc.bin, 4)
  if not found then
    local asset, aerr = static_binary.asset_name(desc, provision.platform_for(ctx), tag)
    if not asset then
      return nil, string.format('rift: cannot install %s: %s', name, aerr or 'no asset')
    end

    local url =
      string.format('https://github.com/%s/releases/download/%s/%s', desc.repo, tag, asset)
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

    local relative = staged:sub(#tmp + 2)
    local mok, merr = provision.commit_version(tmp, dir, relative)
    if not mok then
      return nil, 'rift: ' .. merr
    end
    found = dir .. '/' .. relative
  end

  -- Release archives do not always carry the executable bit through, and the
  -- container may run as a different user than the host.
  vim.uv.fs_chmod(found, 493) -- 0755

  local root = M.package_root(found, desc.subdir)
  local target = root:sub(#ctx.bin_dir + 2)
  local ok, lerr = provision.link(link_dir, target)
  if not ok then
    return nil, 'rift: ' .. lerr
  end

  log.debug(string.format('rift: installed %s %s at %s', name, tag, link_bin))
  return link_bin, nil
end

return M
