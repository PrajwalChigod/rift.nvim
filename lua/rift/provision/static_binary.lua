--- Delivery kind `static_binary`: one self-contained executable from a
--- GitHub release, placed at `/opt/rift/<bin>`.
---
--- Descriptor: `{ kind, repo = 'owner/name', asset, bin, strip? }` where
--- `asset` is a `string.format` pattern taking the arch name (`aarch64`,
--- `x86_64`), or a function of the platform for projects that spell it
--- differently (`gopls` uses `arm64`/`amd64`).
---
--- The asset may be a tarball (`.tar.gz`, `.tar.xz`, `.tgz`), a `.zip`, a
--- bare gzipped executable (`.gz`), or the raw binary itself; each lands at
--- the same place.
---
--- Prefer musl-static assets: they run identically on Alpine, Debian and
--- `scratch`, so libc never has to be detected.
---
--- `checksum = 'sha256_file'` when the project publishes `<asset>.sha256`
--- beside each asset: the download is checked against it and refused on a
--- mismatch. See `provision.release_checksum`.
local log = require('rift.log')
local provision = require('rift.provision')

local M = {}

--- The release asset name for `platform`.
---
--- A function asset may return `nil, reason` when the project publishes
--- nothing for this platform -- rust-analyzer has no aarch64 musl build --
--- so the refusal reaches the developer as a sentence instead of a 127 from
--- a binary that could not be exec'd.
---@param desc table the descriptor
---@param platform rift.Platform
---@param tag string
---@return string? asset
---@return string? err
function M.asset_name(desc, platform, tag)
  if type(desc.asset) == 'function' then
    return desc.asset(vim.tbl_extend('force', platform, { tag = tag }))
  end
  return string.format(desc.asset, platform.arch_name)
end

--- A platform to name an asset for when no image is at hand: which host
--- tools an adapter needs depends on the asset's suffix, and no adapter's
--- suffix depends on the platform.
local SAMPLE_PLATFORM = {
  id = 'linux/amd64',
  os = 'linux',
  arch = 'amd64',
  arch_name = 'x86_64',
  arch_npm = 'x64',
  libc = 'gnu',
}

--- Host tools installing `desc` needs, for `provision.host_tools`.
---@param desc table
---@return string[]
function M.host_tools(desc)
  local tools = { 'curl' }
  local ok, asset = pcall(M.asset_name, desc, SAMPLE_PLATFORM, 'latest')
  if ok and type(asset) == 'string' then
    vim.list_extend(tools, provision.archive_tools(asset))
  end
  if desc.checksum then
    tools[#tools + 1] = 'shasum'
  end
  return tools
end

---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local link = ctx.bin_dir .. '/' .. desc.bin

  -- Hot path. Whatever is at the link -- our symlink or a binary the
  -- developer placed by hand -- is what the container will run, unless it
  -- was installed for a C library this image does not have.
  if ctx.version == 'latest' then
    if vim.fn.filereadable(link) == 1 and not provision.wrong_libc(ctx, link) then
      return link, nil
    end
  else
    local pinned = provision.find_file(provision.version_dir(ctx, ctx.version), desc.bin, 2)
    if pinned then
      return provision.install_bin(ctx, pinned)
    end
  end

  local tag = ctx.version
  if tag == 'latest' then
    local terr
    tag, terr = provision.github_latest(desc.repo, ctx.downloads)
    if not tag then
      return nil, 'rift: cannot resolve the latest ' .. name .. ' release: ' .. terr
    end
  end

  local asset, aerr = M.asset_name(desc, provision.platform_for(ctx), tag)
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

  local dir = provision.version_dir(ctx, tag)
  local tmp = provision.stage_version(dir)

  local found
  if provision.is_archive(archive) then
    local xok, xerr = provision.extract(archive, tmp, desc.strip)
    if not xok then
      vim.fn.delete(archive)
      vim.fn.delete(tmp, 'rf')
      return nil, 'rift: ' .. xerr
    end
    found = provision.find_file(tmp, desc.bin, 2)
  elseif archive:match('%.gz$') then
    -- A bare gzipped executable rather than a tarball -- how rust-analyzer
    -- publishes its server. There is exactly one file in it and it is the
    -- binary, so it lands under the name the adapter asked for instead of
    -- the asset's long triple-suffixed one.
    found = tmp .. '/' .. desc.bin
    local gok, gerr = provision.gunzip(archive, found)
    if not gok then
      vim.fn.delete(archive)
      vim.fn.delete(tmp, 'rf')
      return nil, 'rift: ' .. gerr
    end
  else
    found = tmp .. '/' .. desc.bin
    vim.uv.fs_rename(archive, found)
  end
  vim.fn.delete(archive)

  if not found or not vim.uv.fs_stat(found) then
    vim.fn.delete(tmp, 'rf')
    return nil, string.format('rift: %s did not contain a `%s` binary', url, desc.bin)
  end

  local relative = found:sub(#tmp + 2)
  local mok, merr = provision.commit_version(tmp, dir, relative)
  if not mok then
    return nil, 'rift: ' .. merr
  end

  local installed, ierr = provision.install_bin(ctx, dir .. '/' .. relative)
  if not installed then
    return nil, ierr
  end

  log.debug(string.format('rift: installed %s %s at %s', name, tag, installed))
  return installed, nil
end

return M
