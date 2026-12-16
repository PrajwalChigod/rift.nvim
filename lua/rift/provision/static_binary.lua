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

--- The shared link `latest` runs from: one per C library for a
--- libc-sensitive build (`provision.link_name`).
---@param ctx rift.provision.Ctx
---@return string
local function link_of(ctx)
  return ctx.bin_dir .. '/' .. provision.link_name(ctx)
end

--- Download `tag`, unpack it into its own version directory and return the
--- binary to run: the shared link for `latest`, the versioned file for a
--- pin, which must not move a link every other project reads.
---@param ctx rift.provision.Ctx
---@param tag string
---@return string? host_bin
---@return string? err
local function install(ctx, tag)
  local desc, name = ctx.descriptor, ctx.adapter.name

  -- Unpacked already: the release is on disk and only the link is missing.
  -- For a libc-sensitive server that is a link per C library an older rift
  -- never made, over a release it unpacked. Not for a pin, which must not
  -- move that link (and finds its own version before it gets here).
  local unpacked = provision.find_file(provision.version_dir(ctx, tag), desc.bin, 2)
  if unpacked and ctx.version == 'latest' then
    local linked, lerr = provision.install_bin(ctx, unpacked)
    if not linked then
      return nil, lerr
    end
    log.debug(string.format('rift: linked %s %s at %s', name, tag, linked))
    return linked, nil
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

  -- `found` is under the staged directory, which is gone after the commit;
  -- the same relative path under `dir` is what survives it.
  local relative = found:sub(#tmp + 2)
  local mok, merr = provision.commit_version(tmp, dir, relative)
  if not mok then
    return nil, 'rift: ' .. merr
  end

  local installed = dir .. '/' .. relative
  if ctx.version ~= 'latest' then
    vim.uv.fs_chmod(installed, 493) -- 0755
    log.debug(string.format('rift: installed %s %s at %s', name, tag, installed))
    return installed, nil
  end

  local linked, ierr = provision.install_bin(ctx, installed)
  if not linked then
    return nil, ierr
  end

  log.debug(string.format('rift: installed %s %s at %s', name, tag, linked))
  return linked, nil
end

--- The release the one link an older rift kept for both C libraries points
--- at, linked under this C library's own name, when it is this image's
--- build. Without it the first connect after an upgrade would resolve
--- `latest` again and move the server to a newer release, which only
--- `:RiftUpdate` may do. A dry run says what would run and links nothing.
---@param ctx rift.provision.Ctx
---@param link string this C library's link
---@return string? host_bin
local function adopt_shared(ctx, link)
  local old = ctx.bin_dir .. '/' .. ctx.descriptor.bin
  if old == link or vim.fn.filereadable(old) == 0 then
    return nil
  end
  -- Only rift's own symlink: a binary placed by hand names no C library.
  local target = vim.uv.fs_readlink(old)
  if not target or provision.wrong_libc(ctx, old) then
    return nil
  end
  if ctx.dry_run then
    return old
  end
  local ok, err = provision.link(link, target)
  if not ok then
    log.debug('rift: could not link ' .. link .. ': ' .. tostring(err))
    return nil
  end
  log.debug(string.format('rift: linked %s at %s, as the shared link had it', target, link))
  return link
end

---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name

  -- Hot path. The link rift made is what the container will run; a
  -- libc-sensitive one's link names this image's C library. rift owns
  -- `bin/<platform>/`: a binary placed there by hand is not supported, and
  -- one at a libc-sensitive server's plain name is never run. Choosing a
  -- version is the pin's job. A pin runs the version it names, wherever
  -- that version already is.
  if ctx.version == 'latest' then
    local link = link_of(ctx)
    if vim.fn.filereadable(link) == 1 then
      return link, nil
    end
    local adopted = adopt_shared(ctx, link)
    if adopted then
      return adopted, nil
    end
  else
    local pinned = provision.find_file(provision.version_dir(ctx, ctx.version), desc.bin, 2)
    if pinned then
      vim.uv.fs_chmod(pinned, 493) -- 0755
      return pinned, nil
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

  return provision.updated(link_of(ctx), provision.version_dir(ctx, tag), tag, function()
    return install(ctx, tag)
  end)
end

return M
