--- A static Node for the `js_bundle` kind: downloaded once into the host
--- cache and mounted read-only at `/opt/rift/node`.
---
--- Nothing is installed into the app image. A distroless or `scratch` image
--- runs a JS language server perfectly well, because the runtime arrives
--- with the mount rather than from the image.
---
--- Not an adapter and not a delivery kind of its own: `js_bundle.ensure`
--- calls this before it links a bundle, and it is the only caller.
local log = require('rift.log')
local provision = require('rift.provision')
local remote = require('rift.remote')

local M = {}

--- Node LTS. Bump deliberately -- a bundle that needs a newer runtime is a
--- reason to move this, and nothing else is.
M.VERSION = '24.21.0'

--- Node's own spelling of the architectures rift supports.
local ARCH = { amd64 = 'x64', arm64 = 'arm64' }

--- Whether the image's libc is musl, so the glibc build would not run.
---
--- Read from the app container's own `/etc/os-release`, daemon-side through
--- `remote.fetch`: no shell in the image, and one `docker cp` per image ever,
--- because `remote` caches under the image id. An image with no
--- `/etc/os-release` -- distroless, scratch -- is treated as glibc, which is
--- what those images are built against.
---@param cfg table
---@param app table
---@return boolean
function M.is_musl(cfg, app)
  local lines = remote.fetch(cfg, app, '/etc/os-release')
  if not lines then
    return false
  end

  for _, line in ipairs(lines) do
    local id = line:match('^ID=(.*)$')
    if id then
      -- The value is optionally quoted.
      id = id:gsub('^"(.*)"$', '%1')
      return id == 'alpine'
    end
  end

  return false
end

--- Where the tarball for this platform and libc lives.
---
--- nodejs.org publishes a musl build for x64 only, so both musl
--- architectures come from `unofficial-builds`, which is where the project
--- puts the ones its release process does not cover.
---@param platform rift.Platform
---@param musl boolean
---@return string? url
function M.url(platform, musl)
  local arch = ARCH[platform.arch]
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

--- Make sure `<bin_dir>/node` exists for this image's platform and libc.
---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  local link = ctx.bin_dir .. '/node'

  -- Hot path: whatever is at the link is what the container will run.
  if vim.fn.filereadable(link) == 1 then
    return link, nil
  end

  local musl = M.is_musl(ctx.cfg, ctx.app)
  local url = M.url(ctx.platform, musl)
  if not url then
    return nil, string.format('rift: no Node build for %s', ctx.platform.id)
  end

  log.info(
    string.format(
      'rift: downloading Node %s for %s (%s)…',
      M.VERSION,
      ctx.platform.id,
      musl and 'musl' or 'glibc'
    )
  )

  local archive = ctx.downloads .. '/' .. vim.fs.basename(url)
  local ok, derr = provision.download(url, archive)
  if not ok then
    return nil, 'rift: ' .. derr
  end

  -- A fresh dir every time: a half-extracted one from an earlier failure
  -- must not be mistaken for a complete install.
  local dir = ctx.bin_dir .. '/versions/node/' .. M.VERSION
  vim.fn.delete(dir, 'rf')
  vim.fn.mkdir(dir, 'p')

  -- `strip = 1` drops the `node-v<ver>-linux-<arch>/` wrapper, so the
  -- binary lands at a path that does not name the platform.
  local xok, xerr = provision.extract(archive, dir, 1)
  vim.fn.delete(archive)
  if not xok then
    return nil, 'rift: ' .. xerr
  end

  local found = dir .. '/bin/node'
  if not vim.uv.fs_stat(found) then
    return nil, string.format('rift: %s did not contain bin/node', url)
  end

  -- The container may run as a different user than the host.
  vim.uv.fs_chmod(found, 493) -- 0755

  local lok, lerr = provision.link(link, 'versions/node/' .. M.VERSION .. '/bin/node')
  if not lok then
    return nil, 'rift: ' .. lerr
  end

  log.info(string.format('rift: installed Node %s at %s', M.VERSION, link))
  return link, nil
end

return M
