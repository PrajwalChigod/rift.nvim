--- Delivery kind `npm_binary`: a native binary distributed through npm,
--- delivered together with the data files it sits beside.
---
--- Descriptor:
---   `{ kind = 'npm_binary',
---      npm = '@typescript/typescript-linux-%s',  -- %s is the npm arch
---      version_from = 'typescript',              -- wrapper package, for `latest`
---      dir = 'ts',                               -- link name under the mount
---      subdir = 'lib',                           -- package dir holding the binary
---      bin = 'tsc' }`
---
--- Two things separate this from the kinds that already exist.
---
--- **npm, not GitHub releases.** TypeScript 7's compiler is a Go binary, but
--- it ships as per-platform npm packages (`@typescript/typescript-linux-x64`
--- and `-linux-arm64` -- exactly the platforms rift supports) rather than as
--- release assets, so `static_binary` cannot fetch it.
---
--- **A directory, not a file.** The binary resolves its bundled `lib.d.ts`
--- relative to itself and refuses to start without it:
---
---     panic: bundled: /opt/rift/lib.d.ts does not exist;
---            this executable may be misplaced
---
--- so the package directory is what gets linked into the mount, and the
--- entrypoint is `/opt/rift/<dir>/<bin>` rather than `/opt/rift/<bin>`.
--- Nothing is installed into the app image; as with every other kind, the
--- container only ever sees a read-only mount.
local js_bundle = require('rift.provision.js_bundle')
local log = require('rift.log')
local provision = require('rift.provision')

local M = {}

--- The npm package for this platform.
---@param desc table the descriptor
---@param platform rift.Platform
---@return string
function M.package_name(desc, platform)
  return string.format(desc.npm, platform.arch_npm)
end

--- Host tools installing `desc` needs.
---@return string[]
function M.host_tools()
  return { 'curl', 'tar', 'shasum' }
end

--- The binary's path **inside the container**. The layout lives here rather
--- than in the adapter, so a change to it is one edit.
---@param desc table the descriptor
---@return string
function M.server_bin(desc)
  return string.format('%s/%s/%s', provision.RIFT_BIN, desc.dir, desc.bin)
end

--- The same file on the **host**, under the directory mounted at `/opt/rift`.
---@param bin_dir string
---@param desc table
---@return string
function M.host_bin(bin_dir, desc)
  return string.format('%s/%s/%s', bin_dir, desc.dir, desc.bin)
end

--- Point `<bin_dir>/<dir>` at the extracted package's `<subdir>`, relative to
--- the mount root. The link is read inside the container, where the host
--- cache path does not exist, so the target must stay relative.
---@param ctx rift.provision.Ctx
---@param version string
---@return boolean ok
---@return string? err
local function link(ctx, version)
  local desc = ctx.descriptor
  local target = string.format('versions/%s/%s/%s', ctx.adapter.name, version, desc.subdir)
  return provision.link(ctx.bin_dir .. '/' .. desc.dir, target)
end

--- Resolve the version to install.
---
--- `version_from` exists because the platform packages are not what anyone
--- pins: a project depends on `typescript`, and the native binary for its
--- platform is an optional dependency published in lockstep. So `latest` is
--- asked of the wrapper package and the answer is used verbatim for the
--- platform package.
---@param ctx rift.provision.Ctx
---@return string? version
---@return string? err
local function resolve_version(ctx)
  local desc = ctx.descriptor
  if ctx.version ~= 'latest' then
    return ctx.version, nil
  end

  local version, _, err = js_bundle.resolve(desc.version_from or desc.npm, 'latest')
  if not version then
    return nil, err
  end
  return version, nil
end

--- Where a version is unpacked, and the binary inside it.
---@param ctx rift.provision.Ctx
---@param version string
---@return string dir
---@return string bin
local function version_paths(ctx, version)
  local dir = ctx.bin_dir .. '/versions/' .. ctx.adapter.name .. '/' .. version
  return dir, string.format('%s/%s/%s', dir, ctx.descriptor.subdir, ctx.descriptor.bin)
end

--- Download `version`, unpack it into its own directory and return the
--- binary to run: the shared link for `latest`, the versioned file for a
--- pin, which must not move a link every other project reads.
---@param ctx rift.provision.Ctx
---@param version string
---@return string? host_bin
---@return string? err
local function install(ctx, version)
  local desc, name = ctx.descriptor, ctx.adapter.name

  local pkg = M.package_name(desc, ctx.platform)
  local _, dist, rerr = js_bundle.resolve(pkg, version)
  if not dist then
    return nil, 'rift: cannot resolve ' .. pkg .. ': ' .. rerr
  end

  log.progress(string.format('rift: downloading %s %s for %s…', name, version, ctx.platform.id))

  local archive = provision.download_path(ctx.downloads, name .. '-' .. version .. '.tgz')
  local ok, derr =
    provision.download(dist.tarball, archive, { checksum = js_bundle.checksum(dist) })
  if not ok then
    return nil, 'rift: ' .. derr
  end

  local dir, bin = version_paths(ctx, version)
  local tmp = provision.stage_version(dir)

  -- `strip = 1`: every npm tarball wraps its contents in `package/`.
  local xok, xerr = provision.extract(archive, tmp, 1)
  vim.fn.delete(archive)
  if not xok then
    vim.fn.delete(tmp, 'rf')
    return nil, 'rift: ' .. xerr
  end

  local relative = desc.subdir .. '/' .. desc.bin
  if not vim.uv.fs_stat(tmp .. '/' .. relative) then
    vim.fn.delete(tmp, 'rf')
    return nil, string.format('rift: %s %s does not contain %s', pkg, version, relative)
  end

  local mok, merr = provision.commit_version(tmp, dir, relative)
  if not mok then
    return nil, 'rift: ' .. merr
  end

  -- The container may run as a different user than the host.
  vim.uv.fs_chmod(bin, 493) -- 0755

  if ctx.version ~= 'latest' then
    log.debug(string.format('rift: installed %s %s at %s', name, version, bin))
    return bin, nil
  end

  local lok, lerr = link(ctx, version)
  if not lok then
    return nil, 'rift: ' .. lerr
  end

  local link_bin = M.host_bin(ctx.bin_dir, desc)
  log.debug(string.format('rift: installed %s %s at %s', name, version, link_bin))
  return link_bin, nil
end

---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local link_bin = M.host_bin(ctx.bin_dir, desc)

  for _, field in ipairs({ 'npm', 'dir', 'subdir', 'bin' }) do
    if type(desc[field]) ~= 'string' then
      return nil, string.format('rift: adapter `%s` declares an incomplete npm_binary', name)
    end
  end

  -- Hot path: a single stat, no network. A pin runs from its own package
  -- directory rather than relinking the one every project shares.
  if ctx.version == 'latest' then
    if vim.fn.filereadable(link_bin) == 1 then
      return link_bin, nil
    end
  else
    local _, pinned = version_paths(ctx, ctx.version)
    if vim.fn.filereadable(pinned) == 1 then
      vim.uv.fs_chmod(pinned, 493) -- 0755
      return pinned, nil
    end
  end

  if ctx.dry_run then
    return nil, provision.not_installed(desc.bin)
  end

  local version, verr = resolve_version(ctx)
  if not version then
    return nil, 'rift: cannot resolve ' .. name .. ': ' .. verr
  end

  return install(ctx, version)
end

--- Move the shared link to the newest published version, for `:RiftUpdate`.
---
--- The registry caches nothing on this side, so the lookup needs no `force`.
---@param ctx rift.provision.Ctx
---@return rift.provision.Update?
---@return string? err
function M.update(ctx)
  local version, verr = resolve_version(ctx)
  if not version then
    return nil, 'rift: cannot resolve ' .. ctx.adapter.name .. ': ' .. verr
  end

  local dir = version_paths(ctx, version)
  return provision.updated(ctx.bin_dir .. '/' .. ctx.descriptor.dir, dir, version, function()
    return install(ctx, version)
  end)
end

return M
