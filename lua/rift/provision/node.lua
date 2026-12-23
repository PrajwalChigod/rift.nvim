--- A static Node for the `js_bundle` kind: downloaded once into the host
--- cache and mounted read-only at `/opt/rift/node-<libc>`.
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
--- (`versions/node/<libc>/<version>`), and each C library has a link of its
--- own (`node-gnu`, `node-musl`). One `bin/<platform>` directory serves a
--- Debian project and an Alpine project at once, and a single link would
--- hand whichever connected last's Node to the other's next server start,
--- where it cannot exec.
---
--- Which libc the image has is `provision.libc`'s answer -- docker's own
--- exit code for the musl loader -- and nothing else's. An earlier version
--- read `/etc/os-release` and tested for `ID=alpine`, which was a second,
--- weaker answer to the same question.
---
--- "The runtime arrives with the mount" had one exception: the musl build
--- links `libgcc_s` and `libstdc++` dynamically, and only the image can
--- provide them (`cannot_run`). An image without them now gets rift's glibc
--- Node through rift's own runtime (RIFT-52, `through_runtime`).

local async = require('rift.async')
local log = require('rift.log')
local provision = require('rift.provision')
local run = require('rift.run')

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

--- The link to the Node build for `libc`, relative to the mount root.
---@param libc string `gnu` or `musl`, as `provision.libc` answers
---@return string
function M.link_name(libc)
  return 'node-' .. libc
end

---@param ctx rift.provision.Ctx
---@param libc string? `gnu` or `musl`; the image's own when nil
---@return string? host_bin
---@return string? err
local function install(ctx, libc)
  libc = libc or provision.libc(ctx.cfg, ctx.app, ctx.root)
  local link = ctx.bin_dir .. '/' .. M.link_name(libc)

  -- Hot path: this C library's link, which only an install for it moves.
  if vim.fn.filereadable(link) == 1 then
    return link, nil
  end

  if ctx.dry_run then
    return nil, provision.not_installed('node')
  end

  local dir = string.format('%s/versions/node/%s/%s', ctx.bin_dir, libc, M.VERSION)
  local target = string.format('versions/node/%s/%s/bin/node', libc, M.VERSION)

  -- Unpacked already, by a rift from before the links were per C library.
  -- Downloading it again cost 6-40 s -- and failed offline -- only for
  -- `commit_version` to keep the copy on disk.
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

--- What musl's loader prints for a library the image lacks, before Node's
--- own code runs: `Error loading shared library libgcc_s.so.1: No such file
--- or directory (needed by /opt/rift/node)`. It names the first one only.
local LOADER_MISSING = 'Error loading shared library ([^:%s]+)'

--- Where the answer is saved (`run.remember`). It names the version: a
--- newer Node may link against something else.
local function runs_key()
  return 'node-runs:' .. M.VERSION
end

--- The first library rift's Node cannot find in `app`'s image, or nil when
--- it runs -- or when rift could not tell.
---
--- Asked of musl images only. Node's own Alpine images ship both
--- libraries, but `python:*-alpine`, `golang:*-alpine` and plain `alpine`
--- do not, and there every server on this Node exits 127 before any of its
--- own code runs: three restarts and a give-up that says nothing about why.
--- Every glibc base image has both (they come with the C toolchain's
--- runtime), so a glibc image costs no probe.
---
--- One probe container per image, ever: the answer is saved either way. A
--- refusal is safe to keep, because its fix is a rebuild, which changes the
--- image and so the key. Anything but the loader's own complaint -- docker
--- failing, the timeout -- is not saved and does not refuse: a broken
--- daemon is not evidence that a library is missing.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@param bin_dir string host dir mounted at `/opt/rift`, holding `node-musl`
---@return string? library
local function missing_library(cfg, app, root, bin_dir)
  if not root or provision.libc(cfg, app, root) ~= 'musl' then
    return nil
  end

  local key = runs_key()
  return async.exclusive(key .. '\0' .. tostring(app.image), function()
    local saved = run.recall(root, app, key)
    if saved then
      return saved ~= 'ok' and saved or nil
    end

    local _, _, code, stderr = run.probe(
      cfg,
      app,
      root,
      run.RIFT_BIN .. '/' .. M.link_name('musl'),
      { '--version' },
      { bin_mount = bin_dir }
    )
    local library = code == 127 and (stderr or ''):match(LOADER_MISSING) or nil
    if code == 0 or library then
      run.remember(root, app, key, library or 'ok')
    end
    log.debug(
      string.format(
        "rift: rift's Node in %s: %s",
        tostring(app.image),
        library and ('no ' .. library)
          or (code == 0 and 'runs' or ('could not tell, exit ' .. tostring(code)))
      )
    )
    return library
  end)
end

--- Why `who` cannot run on rift's Node in `app`'s image, or nil when it can.
---
--- The message names the library the loader could not find, but the advice
--- names the package: `libstdc++` brings `libgcc` with it, and the loader
--- stops at the first one missing, which is usually `libgcc_s`.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@param bin_dir string host dir mounted at `/opt/rift`, holding `node-musl`
---@param who string? the server, for the message
---@return string? message
function M.cannot_run(cfg, app, root, bin_dir, who)
  local library = missing_library(cfg, app, root, bin_dir)
  if not library then
    return nil
  end
  return table.concat({
    string.format(
      "rift: %s cannot run in container `%s`: rift's Node for musl needs "
        .. 'libgcc_s.so.1 and libstdc++.so.6 from the image, and image %s has no %s.',
      who or "rift's Node",
      (app.name or '') ~= '' and app.name or tostring(app.id):sub(1, 12),
      app.image_ref or app.image,
      library
    ),
    '  Add `RUN apk add --no-cache libstdc++` to its Dockerfile (it brings libgcc too), '
      .. 'rebuild, then run :RiftConnect.',
  }, '\n')
end

--- rift's glibc Node, run through rift's own runtime, for a musl image that
--- cannot run rift's musl Node (RIFT-52). The image's C library then stops
--- mattering, as it does for clangd on an arm64 engine.
---
--- Started as `/opt/rift-rt/node --require /opt/rift-rt/execpath.js …`:
--- the wrapper runs `node-gnu` through the loader, and the preload points
--- `process.execPath` at the wrapper so a forked child (ts_ls's tsserver)
--- goes through the loader too. R-52, 2026-12-22: pyright, basedpyright and
--- ts_ls answered on `python:3.13-alpine` and `node:22-alpine`, amd64 and
--- arm64; through the plain loader ts_ls's tsserver exits 127.
---@param ctx rift.provision.Ctx
---@return string? host_bin the glibc Node
---@return string? err
---@return table? extra the launcher: `container_bin`, `args`, `mounts`
local function through_runtime(ctx)
  local runtime = require('rift.provision.runtime')
  local host_bin, err = async.exclusive('node\0' .. ctx.bin_dir, function()
    return install(ctx, 'gnu')
  end)
  if not host_bin then
    return nil, err
  end
  local rt, rerr = runtime.ensure(ctx.cfg, ctx.root, { arch = ctx.platform.arch })
  if not rt then
    return nil, rerr
  end
  return host_bin,
    nil,
    {
      container_bin = runtime.MOUNT .. '/' .. runtime.NODE,
      args = { '--require', runtime.MOUNT .. '/' .. runtime.EXECPATH },
      mounts = { { source = rt, dst = runtime.MOUNT, readonly = true } },
      through_runtime = true,
      -- The wrapper runs `node-gnu` from inside the runtime, where the
      -- argv never names it: said here, so `:RiftCleanup` in another
      -- project knows this one runs it (RIFT-62).
      uses = { host_bin },
    }
end

--- Make sure `<bin_dir>/node-<libc>` exists for this image's platform and libc,
--- and that it runs there.
---
--- Several servers run on it and they attach side by side, so one installs
--- it and the others wait (`async.exclusive`): two installs in one Neovim
--- would share a staging directory, which is named by pid.
---
--- A musl image that lacks the libraries rift's musl Node links gets rift's
--- glibc Node through rift's runtime instead (`through_runtime`, RIFT-52).
--- Only when that cannot be had either is it refused, with the 0.1.15
--- sentence and the reason the runtime failed.
---
--- A dry run asks the image nothing: `:checkhealth rift.lsp` asks
--- `cannot_run` itself, so its advice can be the right one.
---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
---@return table? extra a launcher, when Node runs through rift's runtime
function M.ensure(ctx)
  local host_bin, err = async.exclusive('node\0' .. ctx.bin_dir, function()
    return install(ctx)
  end)
  if not host_bin or ctx.dry_run then
    return host_bin, err
  end

  local refusal =
    M.cannot_run(ctx.cfg, ctx.app, ctx.root, ctx.bin_dir, ctx.adapter and ctx.adapter.name)
  if not refusal then
    return host_bin, nil
  end

  local glibc, gerr, extra = through_runtime(ctx)
  if glibc then
    log.debug(
      "rift: the image cannot run rift's musl Node; using its glibc Node through rift's runtime"
    )
    return glibc, nil, extra
  end
  return nil, refusal .. '\n  ' .. tostring(gerr)
end

return M
