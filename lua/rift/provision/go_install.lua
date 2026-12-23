--- Delivery kind `go_install`: build a Go server from source in a throwaway
--- `golang` container and keep the binary in the host cache.
---
--- Descriptor:
---   `{ kind = 'go_install', module = 'golang.org/x/tools/gopls',
---      bin = 'gopls', builder_image = 'golang:1.25-alpine' }`
---
--- gopls publishes no release binaries -- `golang/tools` tags are source
--- only -- so there is nothing for `static_binary` to download. The
--- alternative, a third-party mirror, means trusting someone else's build of
--- a binary that reads the developer's source; building it from the module
--- proxy in a container is the same amount of code and trusts only Google's
--- proxy and the module's own checksums.
---
--- Nothing about this touches the app image. The builder is a `golang` image
--- rift chooses, the output lands in the host cache, and the app container
--- only ever sees the finished binary through the read-only `/opt/rift`
--- mount -- which is the whole point: the image needs the `go` *toolchain*
--- for gopls to work (see the adapter's `requires`), never gopls itself.
local docker = require('rift.docker')
local log = require('rift.log')
local provision = require('rift.provision')
local run = require('rift.run')

local M = {}

--- A Go build downloads a module graph and compiles it. Measured at 41s
--- native and 1m50s for an amd64 target emulated on an M-series Mac, so the
--- bound is generous on purpose: the alternative to waiting is a half-built
--- binary and a confusing error. It happens once per version per platform.
local BUILD_TIMEOUT_MS = 900000

--- The Go module proxy's spelling of a module path: an upper-case letter is
--- escaped as `!` plus its lower-case form, so `RobotsAndPencils/x` becomes
--- `!robots!and!pencils/x`. gopls itself is all lower case; this is here so
--- the next `go_install` adapter does not have to discover it.
---@param module string
---@return string
function M.escape(module)
  return (module:gsub('%u', function(c)
    return '!' .. c:lower()
  end))
end

--- Resolve `version` to a concrete module version.
---
--- `latest` goes to the module proxy rather than to `go list` in a
--- container: it is one HTTP GET against the same proxy the build will use,
--- and it answers before rift has started anything.
---@param module string
---@param version string `latest` or an exact version
---@return string? version
---@return string? err
function M.resolve(module, version)
  if version ~= 'latest' then
    return version, nil
  end

  local url = string.format('https://proxy.golang.org/%s/@latest', M.escape(module))
  local stdout, code, stderr = provision.exec({ 'curl', '-fsSL', url })
  if code ~= 0 then
    return nil,
      string.format(
        'module lookup failed (%s): %s',
        url,
        provision.unreachable(url, code, stderr) or vim.trim(stderr)
      )
  end

  local ok, decoded = pcall(vim.json.decode, stdout)
  if not ok or type(decoded) ~= 'table' or type(decoded.Version) ~= 'string' then
    return nil, 'module lookup returned no version: ' .. url
  end

  return decoded.Version, nil
end

--- Environment for the build.
---
--- `GOTOOLCHAIN=auto` is the load-bearing one. The official `golang` images
--- pin `GOTOOLCHAIN=local`, so a server whose `go.mod` asks for a newer Go
--- than the builder image fails outright -- gopls v0.23 needs Go 1.26 and
--- refuses to build on 1.25. With `auto` the Go command fetches the
--- toolchain it needs, which decouples `builder_image` from every server's
--- minimum version: the pin never has to be chased.
---
--- `GOPATH`, `GOCACHE` and `HOME` point at container-local paths so the
--- module cache is discarded with the container. Keeping it would mean a
--- Go module cache inside rift's own cache directory, whose 0444 trees the
--- developer cannot simply delete.
---@return table<string, string>
local function build_env()
  return {
    GOBIN = '/out',
    CGO_ENABLED = '0',
    GOTOOLCHAIN = 'auto',
    GOPATH = '/tmp/go',
    GOCACHE = '/tmp/gocache',
    HOME = '/tmp',
  }
end

--- Host tools installing `desc` needs: the build runs in a container, so
--- only the module-proxy lookup runs on the host.
---@return string[]
function M.host_tools()
  return { 'curl' }
end

--- The shared link `latest` runs from, named as `provision.install_bin`
--- names it (`provision.link_name`).
---@param ctx rift.provision.Ctx
---@return string
local function link_of(ctx)
  return ctx.bin_dir .. '/' .. provision.link_name(ctx)
end

--- Build `version` in a throwaway container and return the binary to run:
--- the shared link for `latest`, the versioned file for a pin, which must
--- not move a link every other project reads.
---@param ctx rift.provision.Ctx
---@param version string
---@return string? host_bin
---@return string? err
local function install(ctx, version)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local dir = ctx.bin_dir .. '/versions/' .. name .. '/' .. version
  local tmp = provision.stage_version(dir)

  log.progress(
    string.format(
      'rift: building %s %s for %s (a few minutes, once per version)…',
      name,
      version,
      ctx.platform.id
    )
  )

  local argv = run.builder_argv(ctx.cfg, {
    image = desc.builder_image,
    platform = ctx.platform.id,
    -- The project, not the cache dir: the stray reaper looks for
    -- `rift.project=<root>`, so a build orphaned by a Neovim crash has to
    -- carry the same label every other container rift starts does.
    project = ctx.root,
    name = run.name(ctx.root, 'build-' .. name),
    kind = 'build',
    entrypoint = 'go',
    args = { 'install', (desc.package or desc.module) .. '@' .. version },
    env = build_env(),
    mounts = { { source = tmp, destination = '/out' } },
  })

  local _, code, stderr = docker.exec(argv, { timeout = BUILD_TIMEOUT_MS })
  if code ~= 0 then
    vim.fn.delete(tmp, 'rf')
    return nil,
      string.format(
        'rift: building %s %s failed (%s): %s',
        name,
        version,
        desc.builder_image,
        vim.trim(stderr)
      )
  end

  if not vim.uv.fs_stat(tmp .. '/' .. desc.bin) then
    vim.fn.delete(tmp, 'rf')
    return nil,
      string.format('rift: `go install %s@%s` produced no `%s`', desc.module, version, desc.bin)
  end

  local mok, merr = provision.commit_version(tmp, dir, desc.bin)
  if not mok then
    return nil, 'rift: ' .. merr
  end

  local built = dir .. '/' .. desc.bin
  if ctx.version ~= 'latest' then
    vim.uv.fs_chmod(built, 493) -- 0755
    log.debug(string.format('rift: installed %s %s at %s', name, version, built))
    return built, nil
  end

  local installed, ierr = provision.install_bin(ctx, built)
  if not installed then
    return nil, ierr
  end

  log.debug(string.format('rift: installed %s %s at %s', name, version, installed))
  return installed, nil
end

---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
function M.ensure(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name
  local versions = ctx.bin_dir .. '/versions/' .. name

  if type(desc.module) ~= 'string' or type(desc.builder_image) ~= 'string' then
    return nil, string.format('rift: adapter `%s` declares an incomplete go_install', name)
  end

  -- Hot path: a single stat, no network and no container. A pin runs from
  -- its own directory rather than relinking the one every project shares.
  if ctx.version == 'latest' then
    if vim.fn.filereadable(link_of(ctx)) == 1 then
      return link_of(ctx), nil
    end
  else
    local pinned = versions .. '/' .. ctx.version .. '/' .. desc.bin
    if vim.fn.filereadable(pinned) == 1 then
      vim.uv.fs_chmod(pinned, 493) -- 0755
      return pinned, nil
    end
  end

  if ctx.dry_run then
    return nil, provision.not_installed(desc.bin)
  end

  local version, rerr = M.resolve(desc.module, ctx.version)
  if not version then
    return nil, 'rift: cannot resolve ' .. name .. ': ' .. rerr
  end

  return install(ctx, version)
end

--- Move the shared link to the newest module version, for `:RiftUpdate`.
---
--- The module proxy caches nothing on this side, so `resolve` needs no
--- `force`: it is one GET that always answers afresh.
---@param ctx rift.provision.Ctx
---@return rift.provision.Update?
---@return string? err
function M.update(ctx)
  local desc, name = ctx.descriptor, ctx.adapter.name

  local version, rerr = M.resolve(desc.module, 'latest')
  if not version then
    return nil, 'rift: cannot resolve ' .. name .. ': ' .. rerr
  end

  local dir = ctx.bin_dir .. '/versions/' .. name .. '/' .. version
  return provision.updated(link_of(ctx), dir, version, function()
    return install(ctx, version)
  end)
end

return M
