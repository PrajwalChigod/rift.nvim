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

--- `ctx.platform` plus the image's C library.
---
--- Only on the download path: it costs a container, and the cache hit in
--- `ensure` has to stay a single stat. Assets spelled as a plain pattern
--- never read it, so nothing but a libc-aware adapter pays for it.
---@param ctx rift.provision.Ctx
---@return rift.Platform
local function platform_with_libc(ctx)
  return vim.tbl_extend('force', ctx.platform, {
    libc = provision.libc(ctx.cfg, ctx.app, ctx.root),
  })
end

--- Link `bin/<platform>/<bin>` at `found`, relative to the mount root.
---@param ctx rift.provision.Ctx
---@param found string absolute path inside `ctx.bin_dir`
---@return string? link
---@return string? err
local function install(ctx, found)
  local link = ctx.bin_dir .. '/' .. ctx.descriptor.bin
  local relative = found:sub(#ctx.bin_dir + 2)
  -- The container may run as a different user than the host: make sure
  -- everyone can execute it.
  vim.uv.fs_chmod(found, 493) -- 0755
  local ok, err = provision.link(link, relative)
  if not ok then
    return nil, 'rift: ' .. err
  end
  return link, nil
end

---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local link = ctx.bin_dir .. '/' .. desc.bin
  local versions = ctx.bin_dir .. '/versions/' .. name

  -- Hot path. Whatever is at the link -- our symlink or a binary the
  -- developer placed by hand -- is what the container will run.
  if ctx.version == 'latest' then
    if vim.fn.filereadable(link) == 1 then
      return link, nil
    end
  else
    local pinned = provision.find_file(versions .. '/' .. ctx.version, desc.bin, 2)
    if pinned then
      return install(ctx, pinned)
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

  local asset, aerr = M.asset_name(desc, platform_with_libc(ctx), tag)
  if not asset then
    local msg = string.format('rift: cannot install %s: %s', name, aerr or 'no asset')
    log.error(msg)
    return nil, msg
  end

  local url = string.format('https://github.com/%s/releases/download/%s/%s', desc.repo, tag, asset)
  log.info(string.format('rift: downloading %s %s for %s…', name, tag, ctx.platform.id))

  local archive = ctx.downloads .. '/' .. asset
  local ok, derr = provision.download(url, archive)
  if not ok then
    log.error('rift: ' .. derr)
    return nil, 'rift: ' .. derr
  end

  -- A fresh version dir every time: a half-extracted one from an earlier
  -- failure must not be mistaken for a complete install.
  local dir = versions .. '/' .. tag
  vim.fn.delete(dir, 'rf')
  vim.fn.mkdir(dir, 'p')

  local found
  if
    archive:match('%.tar%.gz$')
    or archive:match('%.tar%.xz$')
    or archive:match('%.tgz$')
    or archive:match('%.zip$')
  then
    local xok, xerr = provision.extract(archive, dir, desc.strip)
    if not xok then
      vim.fn.delete(archive)
      log.error('rift: ' .. xerr)
      return nil, 'rift: ' .. xerr
    end
    found = provision.find_file(dir, desc.bin, 2)
  elseif archive:match('%.gz$') then
    -- A bare gzipped executable rather than a tarball -- how rust-analyzer
    -- publishes its server. There is exactly one file in it and it is the
    -- binary, so it lands under the name the adapter asked for instead of
    -- the asset's long triple-suffixed one.
    found = dir .. '/' .. desc.bin
    local gok, gerr = provision.gunzip(archive, found)
    if not gok then
      vim.fn.delete(archive)
      log.error('rift: ' .. gerr)
      return nil, 'rift: ' .. gerr
    end
  else
    found = dir .. '/' .. desc.bin
    vim.uv.fs_rename(archive, found)
  end
  vim.fn.delete(archive)

  if not found or not vim.uv.fs_stat(found) then
    local msg = string.format('rift: %s did not contain a `%s` binary', url, desc.bin)
    log.error(msg)
    return nil, msg
  end

  local installed, ierr = install(ctx, found)
  if not installed then
    log.error(ierr)
    return nil, ierr
  end

  log.info(string.format('rift: installed %s %s at %s', name, tag, installed))
  return installed, nil
end

return M
