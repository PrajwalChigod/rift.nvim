--- Delivery kind `js_bundle`: a published npm package plus a static Node,
--- both living under the read-only `/opt/rift` mount.
---
--- Descriptor:
---   `{ kind = 'js_bundle', npm = 'pyright',
---      entry = 'langserver.index.js', bin = 'node' }`
---
--- `bin` is `node` for every js_bundle, because the entrypoint the container
--- runs is the runtime: `provision.ensure` hands the adapter
--- `/opt/rift/node`, and the adapter passes `entry_path()` as its first
--- argument. Nothing is installed into the app image.
---
--- Layout inside the mount:
---   lib/js/<npm>            -> versions/<npm>/<version>
---   versions/<npm>/<version>/…
local log = require('rift.log')
local node = require('rift.provision.node')
local provision = require('rift.provision')

local M = {}

--- The entry script's path **inside the container**, which is what the
--- adapter passes to node. The layout lives here rather than in each
--- adapter, so a change to it is one edit.
---@param desc table the descriptor
---@return string
function M.entry_path(desc)
  return string.format('%s/lib/js/%s/%s', provision.RIFT_BIN, desc.npm, desc.entry)
end

--- The same file on the **host**, under the directory mounted at
--- `/opt/rift`. Both sides of one mount, so the layout has one home.
---@param bin_dir string host dir mounted at `/opt/rift`
---@param desc table the descriptor
---@return string
function M.host_entry(bin_dir, desc)
  return string.format('%s/lib/js/%s/%s', bin_dir, desc.npm, desc.entry)
end

--- What must be in the cache for this kind to run, for `:checkhealth`.
---
--- Both halves: `bin` is only the runtime, so a cache with `node` in it and
--- no bundle would otherwise pass and then fail at attach.
---@param bin_dir string
---@param desc table
---@return { path: string, what: string }[]
function M.host_artifacts(bin_dir, desc)
  return {
    { path = bin_dir .. '/' .. desc.bin, what = desc.bin },
    { path = M.host_entry(bin_dir, desc), what = desc.npm .. ' bundle' },
  }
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

--- The checksum `provision.download` takes for a registry answer: the hex
--- sha1 every npm tarball carries. `dist.integrity` is sha512 too, but
--- base64, and one digest the registry vouches for is enough.
---@param dist { shasum: string? }
---@return table?
function M.checksum(dist)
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
local function install(ctx, version)
  local pkg = ctx.descriptor.npm
  local link = ctx.bin_dir .. '/lib/js/' .. pkg
  -- Not a constant `../../`: a scoped package (`@vtsls/language-server`)
  -- sits one directory deeper than an unscoped one, and the target has to
  -- climb back exactly as far as the link actually is.
  return provision.link(
    link,
    provision.climb(ctx.bin_dir, link) .. 'versions/' .. pkg .. '/' .. version
  )
end

---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local pkg = desc.npm
  local versions = ctx.bin_dir .. '/versions/' .. pkg
  local entry = M.host_entry(ctx.bin_dir, desc)

  -- The runtime first: it has its own hot path, and a bundle without it is
  -- not runnable anyway.
  local node_bin, nerr = node.ensure(ctx)
  if not node_bin then
    return nil, nerr
  end

  -- Hot path. A single stat, no network.
  if ctx.version == 'latest' then
    if vim.fn.filereadable(entry) == 1 then
      return node_bin, nil
    end
  elseif vim.fn.filereadable(versions .. '/' .. ctx.version .. '/' .. desc.entry) == 1 then
    local ok, err = install(ctx, ctx.version)
    return ok and node_bin or nil, err and ('rift: ' .. err) or nil
  end

  local version, dist, rerr = M.resolve(pkg, ctx.version)
  if not version then
    return nil, 'rift: cannot resolve ' .. name .. ': ' .. rerr
  end

  log.progress(string.format('rift: downloading %s %s…', name, version))

  local archive = provision.download_path(ctx.downloads, pkg .. '-' .. version .. '.tgz')
  local ok, derr = provision.download(dist.tarball, archive, { checksum = M.checksum(dist) })
  if not ok then
    return nil, 'rift: ' .. derr
  end

  local dir = versions .. '/' .. version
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

  local lok, lerr = install(ctx, version)
  if not lok then
    return nil, 'rift: ' .. lerr
  end

  log.debug(string.format('rift: installed %s %s', name, version))
  return node_bin, nil
end

return M
