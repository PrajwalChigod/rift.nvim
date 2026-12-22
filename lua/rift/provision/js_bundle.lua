--- Delivery kind `js_bundle`: a published npm package plus a static Node,
--- both living under the read-only `/opt/rift` mount.
---
--- Descriptor:
---   `{ kind = 'js_bundle', npm = 'pyright',
---      entry = 'langserver.index.js', bin = 'node' }`
---
--- With `pin = { version, tarball, sha512 }` the adapter fixes exactly what
--- runs: that tarball, checked against that sha512, and no registry lookup
--- at all. `adapters.version` hands the pinned version down, so it installs
--- into its own versioned directory like any pin, and `:RiftUpdate` leaves
--- it alone. Any other version is refused rather than fetched unchecked.
---
--- `bin` is `node` for every js_bundle, because the entrypoint the container
--- runs is the runtime: `provision.ensure` hands the adapter
--- `/opt/rift/node-<libc>` and the bundle's path in `ctx.entry`, which the adapter
--- passes as node's first argument. Nothing is installed into the app image.
---
--- Layout inside the mount:
---   lib/js/<npm>            -> versions/<npm>/<version>
---   versions/<npm>/<version>/…
local log = require('rift.log')
local node = require('rift.provision.node')
local provision = require('rift.provision')

local M = {}

--- The entry script on the **host**, under the directory mounted at
--- `/opt/rift`. The layout lives here rather than in each adapter, so a
--- change to it is one edit; `ensure` maps it to the container's side,
--- because a pinned version runs a script the shared link does not name.
---@param bin_dir string host dir mounted at `/opt/rift`
---@param desc table the descriptor
---@return string
function M.host_entry(bin_dir, desc)
  return string.format('%s/lib/js/%s/%s', bin_dir, desc.npm, desc.entry)
end

--- Resolve a package version through the npm registry.
---
--- `version` may be a dist-tag (`latest`) or an exact version; the registry
--- answers the same shape for both.
---@param pkg string
---@param version string
---@return string? version resolved
---@return { tarball: string, shasum: string? }? dist where to fetch it, and
---  the sha1 the registry publishes for it
---@return string? err
function M.resolve(pkg, version)
  local url = string.format('https://registry.npmjs.org/%s/%s', pkg, version)
  local stdout, code, stderr = provision.exec({ 'curl', '-fsSL', url })
  if code ~= 0 then
    return nil,
      nil,
      string.format(
        'npm lookup failed (%s): %s',
        url,
        provision.unreachable(url, code, stderr) or vim.trim(stderr)
      )
  end

  local ok, decoded = pcall(vim.json.decode, stdout)
  if not ok or type(decoded) ~= 'table' then
    return nil, nil, 'npm lookup returned no JSON: ' .. url
  end

  local tarball = vim.tbl_get(decoded, 'dist', 'tarball')
  if type(decoded.version) ~= 'string' or type(tarball) ~= 'string' then
    return nil, nil, 'npm lookup returned no version or tarball: ' .. url
  end

  local shasum = vim.tbl_get(decoded, 'dist', 'shasum')
  return decoded.version,
    {
      tarball = tarball,
      shasum = type(shasum) == 'string' and shasum or nil,
    },
    nil
end

--- The checksum `provision.download` takes for `dist`: a pin's sha512, which
--- came from rift's own source rather than from the registry at install
--- time; otherwise the hex sha1 the registry answers with for every npm
--- tarball.
---@param dist { shasum: string?, sha512: string? }
---@return table?
function M.checksum(dist)
  if dist.sha512 then
    return { sha512 = dist.sha512 }
  end
  return dist.shasum and { sha1 = dist.shasum } or nil
end

--- Host tools installing `desc` needs, Node's included.
---@return string[]
function M.host_tools()
  return vim.list_extend({ 'curl', 'tar', 'shasum' }, node.host_tools())
end

--- Point `lib/js/<pkg>` at an extracted version, relative to the mount root.
---@param ctx rift.provision.Ctx
---@param version string
---@return boolean ok
---@return string? err
local function link(ctx, version)
  local pkg = ctx.descriptor.npm
  local path = ctx.bin_dir .. '/lib/js/' .. pkg
  -- Not a constant `../../`: a scoped package (`@scope/name`) sits one
  -- directory deeper than an unscoped one, and the target has to climb
  -- back exactly as far as the link actually is.
  return provision.link(
    path,
    provision.climb(ctx.bin_dir, path) .. 'versions/' .. pkg .. '/' .. version
  )
end

--- Where a version is unpacked, and the entry script inside it.
---@param ctx rift.provision.Ctx
---@param version string
---@return string dir
---@return string entry
local function version_paths(ctx, version)
  local dir = ctx.bin_dir .. '/versions/' .. ctx.descriptor.npm .. '/' .. version
  return dir, dir .. '/' .. ctx.descriptor.entry
end

--- Download `version` and unpack it into its own directory. Returns the
--- entry script the adapter passes to node: the shared link for `latest`,
--- the versioned file for a pin, which must not move a link every other
--- project reads.
---@param ctx rift.provision.Ctx
---@param version string
---@param dist { tarball: string, shasum: string? }
---@return string? host_entry
---@return string? err
local function install(ctx, version, dist)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local pkg = desc.npm

  log.progress(string.format('rift: downloading %s %s…', name, version))

  local archive = provision.download_path(ctx.downloads, pkg .. '-' .. version .. '.tgz')
  local ok, derr = provision.download(dist.tarball, archive, { checksum = M.checksum(dist) })
  if not ok then
    return nil, 'rift: ' .. derr
  end

  local dir, entry = version_paths(ctx, version)
  local tmp = provision.stage_version(dir)

  -- `strip = 1`: every npm tarball wraps its contents in `package/`.
  local xok, xerr = provision.extract(archive, tmp, 1)
  vim.fn.delete(archive)
  if not xok then
    vim.fn.delete(tmp, 'rf')
    return nil, 'rift: ' .. xerr
  end

  -- The one precondition worth asserting. A package whose dependencies are
  -- not bundled fails later, at require time, and rift cannot run `npm
  -- install` into a read-only mount -- but "declares dependencies" is not
  -- the signal for it: pyright declares `fsevents`, a macOS-only optional
  -- watcher, and is otherwise entirely self-contained.
  if vim.fn.filereadable(tmp .. '/' .. desc.entry) == 0 then
    vim.fn.delete(tmp, 'rf')
    return nil, string.format('rift: %s %s does not contain %s', pkg, version, desc.entry)
  end

  local mok, merr = provision.commit_version(tmp, dir, desc.entry)
  if not mok then
    return nil, 'rift: ' .. merr
  end

  log.debug(string.format('rift: installed %s %s', name, version))

  if ctx.version ~= 'latest' then
    return entry, nil
  end

  local lok, lerr = link(ctx, version)
  if not lok then
    return nil, 'rift: ' .. lerr
  end
  return M.host_entry(ctx.bin_dir, desc), nil
end

--- The runtime, and the bundle it runs.
---
--- `host_bin` is Node, which is what `provision.ensure` turns into the
--- container's entrypoint; the bundle travels beside it in `extra.entry`,
--- because a pin runs a versioned script that the shared `lib/js/<pkg>`
--- link does not point at.
---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
---@return table? extra `entry`, the bundle's in-container path, and Node's
---  launcher (`container_bin`, `args`, `mounts`) when it runs through rift's runtime
function M.ensure(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local pkg = desc.npm

  -- First, before the cache is even looked at: a pinned server runs the
  -- pinned version and nothing else, and any other version has no checksum
  -- rift vouches for. `adapters.version` never asks for another one; this
  -- is the backstop.
  local pin = desc.pin
  if pin and ctx.version ~= pin.version then
    return nil,
      string.format(
        'rift: rift pins %s to %s; %s is not a version it can install',
        name,
        pin.version,
        ctx.version
      )
  end

  -- The runtime first: it has its own hot path, and a bundle without it is
  -- not runnable anyway.
  local node_bin, nerr, launcher = node.ensure(ctx)
  if not node_bin then
    return nil, nerr
  end

  --- What `ensure` answers for the entry script at `host_entry`: plus Node's
  --- launcher when it runs through rift's runtime (RIFT-52).
  local function answer(host_entry)
    local extra = vim.deepcopy(launcher or {})
    extra.entry = provision.container_path(ctx, host_entry)
    return node_bin, nil, extra
  end

  -- Hot path. A single stat, no network. A pin runs its own version's
  -- script rather than relinking the one every project shares.
  if ctx.version == 'latest' then
    local entry = M.host_entry(ctx.bin_dir, desc)
    if vim.fn.filereadable(entry) == 1 then
      return answer(entry)
    end
  else
    local _, pinned = version_paths(ctx, ctx.version)
    if vim.fn.filereadable(pinned) == 1 then
      return answer(pinned)
    end
  end

  if ctx.dry_run then
    return nil, provision.not_installed(pkg .. ' bundle')
  end

  local version, dist
  if pin then
    version, dist = pin.version, { tarball = pin.tarball, sha512 = pin.sha512 }
  else
    local rerr
    version, dist, rerr = M.resolve(pkg, ctx.version)
    if not version then
      return nil, 'rift: cannot resolve ' .. name .. ': ' .. rerr
    end
  end

  local entry, ierr = install(ctx, version, dist)
  if not entry then
    return nil, ierr
  end
  return answer(entry)
end

--- Move the shared `lib/js/<pkg>` link to the newest published version, for
--- `:RiftUpdate`.
---
--- The registry caches nothing on this side, so the lookup needs no `force`.
--- Node is not touched: its version is rift's decision, bumped in
--- `provision/node.lua` rather than by whatever npm published today.
---@param ctx rift.provision.Ctx
---@return rift.provision.Update?
---@return string? err
function M.update(ctx)
  local pkg = ctx.descriptor.npm

  local version, dist, rerr = M.resolve(pkg, 'latest')
  if not version then
    return nil, 'rift: cannot resolve ' .. ctx.adapter.name .. ': ' .. rerr
  end

  local dir = version_paths(ctx, version)
  return provision.updated(ctx.bin_dir .. '/lib/js/' .. pkg, dir, version, function()
    return install(ctx, version, dist)
  end)
end

return M
