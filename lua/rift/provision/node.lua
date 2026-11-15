--- A static Node for the `js_bundle` kind: downloaded once into the host
--- cache and mounted read-only at `/opt/rift/node`.
---
--- Nothing is installed into the app image. A distroless or `scratch` image
--- runs a JS language server perfectly well, because the runtime arrives
--- with the mount rather than from the image.
---
--- Not an adapter and not a delivery kind of its own: `js_bundle.ensure`
--- calls this before it links a bundle, and it is the only caller.
---
--- Node is dynamically linked, so it is **libc-sensitive** like
--- rust-analyzer and clangd: the C library is part of the cache path
--- (`versions/node/<libc>/<version>`), and the hot path refuses a cached
--- build installed for the other one. Without that, one `bin/<platform>`
--- directory serving a Debian project and an Alpine project hands the
--- second whichever Node arrived first, and it cannot exec.
---
--- Which libc the image has is `provision.libc`'s answer -- docker's own
--- exit code for the musl loader -- and nothing else's. An earlier version
--- read `/etc/os-release` and tested for `ID=alpine`, which was a second,
--- weaker answer to the same question.

local async = require('rift.async')
local log = require('rift.log')
local provision = require('rift.provision')

local M = {}

--- Node LTS. Bump deliberately -- a bundle that needs a newer runtime is a
--- reason to move this, and nothing else is.
M.VERSION = '24.21.0'

--- Where the tarball for this platform and libc lives.
---
--- nodejs.org publishes a musl build for x64 only, so both musl
--- architectures come from `unofficial-builds`, which is where the project
--- puts the ones its release process does not cover.
---@param platform rift.Platform
---@param musl boolean
---@return string? url
function M.url(platform, musl)
  -- Node spells architectures the way npm does; `provision` carries it.
  local arch = platform.arch_npm
  if not arch then
    return nil
  end

  if musl then
    return string.format(
      'https://unofficial-builds.nodejs.org/download/release/v%s/node-v%s-linux-%s-musl.tar.xz',
      M.VERSION,
      M.VERSION,
      arch
    )
  end

  return string.format(
    'https://nodejs.org/dist/v%s/node-v%s-linux-%s.tar.xz',
    M.VERSION,
    M.VERSION,
    arch
  )
end

--- The sha256 the release publishes for the tarball at `url`, from the
--- `SHASUMS256.txt` beside it -- nodejs.org and unofficial-builds both keep
--- one per release, a line of `<hex>  <file>` per artifact.
---@param url string
---@return table? sums
---@return string? err
function M.checksum(url)
  local base, name = url:match('^(.*)/([^/]+)$')
  local sums_url = base .. '/SHASUMS256.txt'
  local body, err = provision.fetch(sums_url)
  if not body then
    return nil, err
  end
  for line in vim.gsplit(body, '\n', { plain = true }) do
    local hex, file = line:match('^(%x+)%s+%*?(%S+)%s*$')
    if file == name and #hex == 64 then
      return { sha256 = hex }, nil
    end
  end
  return nil, string.format('%s does not list %s', sums_url, name)
end

--- Host tools installing Node needs. `xz` is `provision.host_tools`' to
--- drop off Linux.
---@return string[]
function M.host_tools()
  return { 'curl', 'tar', 'xz', 'shasum' }
end

---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
local function install(ctx)
  local link = ctx.bin_dir .. '/node'

  -- Hot path: whatever is at the link is what the container will run --
  -- unless it was installed for a C library this image does not have.
  if
    vim.fn.filereadable(link) == 1
    and not provision.wrong_libc(ctx, link, { libc_sensitive = true })
  then
    return link, nil
  end

  if ctx.dry_run then
    return nil, provision.not_installed('node')
  end

  local libc = provision.libc(ctx.cfg, ctx.app, ctx.root)
  local dir = string.format('%s/versions/node/%s/%s', ctx.bin_dir, libc, M.VERSION)
  local target = string.format('versions/node/%s/%s/bin/node', libc, M.VERSION)

  -- Unpacked already, for this C library: a project on the other one moved
  -- the link since. Downloading it again cost 6-40 s on every switch -- and
  -- failed offline -- only for `commit_version` to keep the copy on disk.
  if vim.uv.fs_stat(dir .. '/bin/node') then
    local lok, lerr = provision.link(link, target)
    if not lok then
      return nil, 'rift: ' .. lerr
    end
    log.debug(string.format('rift: linked Node %s (%s) at %s', M.VERSION, libc, link))
    return link, nil
  end

  local musl = libc == 'musl'
  local url = M.url(ctx.platform, musl)
  if not url then
    return nil, string.format('rift: no Node build for %s', ctx.platform.id)
  end

  log.progress(
    string.format(
      'rift: downloading Node %s for %s (%s)…',
      M.VERSION,
      ctx.platform.id,
      musl and 'musl' or 'glibc'
    )
  )

  local sums, cerr = M.checksum(url)
  if not sums then
    return nil, 'rift: ' .. cerr
  end

  local archive = provision.download_path(ctx.downloads, vim.fs.basename(url))
  local ok, derr = provision.download(url, archive, { checksum = sums })
  if not ok then
    return nil, 'rift: ' .. derr
  end

  local tmp = provision.stage_version(dir)

  -- `strip = 1` drops the `node-v<ver>-linux-<arch>/` wrapper, so the
  -- binary lands at a path that does not name the platform.
  local xok, xerr = provision.extract(archive, tmp, 1)
  vim.fn.delete(archive)
  if not xok then
    vim.fn.delete(tmp, 'rf')
    return nil, 'rift: ' .. xerr
  end

  if not vim.uv.fs_stat(tmp .. '/bin/node') then
    vim.fn.delete(tmp, 'rf')
    return nil, string.format('rift: %s did not contain bin/node', url)
  end

  local mok, merr = provision.commit_version(tmp, dir, 'bin/node')
  if not mok then
    return nil, 'rift: ' .. merr
  end

  -- The container may run as a different user than the host.
  vim.uv.fs_chmod(dir .. '/bin/node', 493) -- 0755

  local lok, lerr = provision.link(link, target)
  if not lok then
    return nil, 'rift: ' .. lerr
  end

  log.debug(string.format('rift: installed Node %s at %s', M.VERSION, link))
  return link, nil
end

--- Make sure `<bin_dir>/node` exists for this image's platform and libc.
---
--- Several servers run on it and they attach side by side, so one installs
--- it and the others wait (`async.exclusive`): two installs in one Neovim
--- would share a staging directory, which is named by pid.
---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  return async.exclusive('node\0' .. ctx.bin_dir, function()
    return install(ctx)
  end)
end

return M
