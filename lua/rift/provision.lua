--- Server artifacts: download once into the host cache, mount forever.
---
--- Tooling containers see `/opt/rift`, a read-only bind mount of
--- `<cache>/bin/<os>-<arch>/`. Nothing is ever copied into a container and
--- a rebuilt app container changes nothing here. This module owns the cache
--- layout, the platform decision and the shared steps (fetch, extract,
--- link); each delivery *kind* under `provision/` composes them.
---
--- Layout, per platform, all of it inside the mount:
---   bin/<os>-<arch>/<name>              -> versions/<name>/<tag>/…/<name>
---   bin/<os>-<arch>/versions/<name>/<tag>/
--- plus `downloads/` (transient) and `state/<server>/` beside `bin/`.
local async = require('rift.async')
local log = require('rift.log')
local run = require('rift.run')

local M = {}

--- Where the host cache is mounted inside every tooling container. Defined
--- by `run`, which builds the mount; re-exported for the delivery kinds.
M.RIFT_BIN = run.RIFT_BIN

--- Where a server's writable scratch directory is mounted.
---
--- A second mount, separate from `/opt/rift`, because that one is read-only
--- on purpose and must stay that way: it is what makes "rift never writes
--- into a container" true of the binaries too.
M.RIFT_STATE = '/opt/rift-state'

--- Platforms rift can deliver binaries for. Keyed by what `docker image
--- inspect` reports. `arch_name` is the spelling most release assets use.
--- Three spellings of the same architecture, because the ecosystems do not
--- agree: docker says `arm64`, release tarballs usually say `aarch64`, and
--- npm (and Node's own `process.arch`) say `arm64`/`x64`.
local PLATFORMS = {
  ['linux/arm64'] = { os = 'linux', arch = 'arm64', arch_name = 'aarch64', arch_npm = 'arm64' },
  ['linux/amd64'] = { os = 'linux', arch = 'amd64', arch_name = 'x86_64', arch_npm = 'x64' },
}

---@class rift.Platform
---@field id string `linux/arm64`
---@field os string
---@field arch string docker spelling: `arm64`, `amd64`
---@field arch_name string release-asset spelling: `aarch64`, `x86_64`
---@field arch_npm string npm spelling: `arm64`, `x64`

--- The app **image's** platform, never the host's: an amd64 image under
--- Rosetta on an M-series Mac needs x86_64 binaries.
---@param app table from `container.inspect`
---@return rift.Platform? platform
---@return string? err
function M.platform(app)
  local id = app.platform
  if not id or id == '' then
    return nil, 'rift: the platform of image ' .. tostring(app.image) .. ' could not be read'
  end
  local p = PLATFORMS[id]
  if not p then
    return nil,
      string.format(
        'rift: no server binaries are available for platform %s '
          .. '(supported: linux/arm64, linux/amd64)',
        id
      )
  end
  return vim.tbl_extend('force', { id = id }, p), nil
end

--- The `bin/<os>-<arch>` dir mounted at `/opt/rift` for this app.
---@param app table
---@return string? dir
---@return string? err
function M.bin_mount(app)
  local _, err = M.platform(app)
  if err then
    return nil, err
  end
  return run.bin_mount(app), nil
end

--- A writable per-project directory in the host cache, created on demand.
---
--- For the servers that insist on writing beside the source: cargo builds
--- into `<project>/target`, clangd's background index into
--- `<project>/.cache/clangd`. Under path parity those are the developer's
--- own directories, so rift points each server at one of its own instead and
--- mounts it where the server expects to write. Nothing lands in the repo,
--- a host-run `cargo build` and the container never fight over the same
--- artifacts, and the cache outlives both the tooling container and a
--- `docker compose down -v`.
---
--- Keyed by `run.project_key`, the same segment the env files use.
---@param kind string cache subdirectory, e.g. `"target"` or `"index"`
---@param root string host project path
---@param scope string? extra segment, for state that is not portable between
---  platforms -- cargo artifacts are per target triple, an index is not
---@return string host_dir
function M.project_dir(kind, root, scope)
  local key = run.project_key(root)

  local parts = { run.cache_dir(), kind }
  if scope and scope ~= '' then
    parts[#parts + 1] = scope
  end
  parts[#parts + 1] = key

  local dir = table.concat(parts, '/')
  vim.fn.mkdir(dir, 'p')
  -- The container runs as the app's user, whose uid need not be the host
  -- user's, and the server must be able to write here. rift's own cache
  -- directory, so the permission stays scoped to it.
  vim.uv.fs_chmod(dir, 511) -- 0777
  return dir
end

--- Every per-project directory that exists for `root`: what `project_dir`
--- made under any kind and scope, plus `state/<adapter>/<key>`, where the
--- debug and test adapters keep a project's state. For `:RiftCleanup`,
--- which then needs to know nothing about the layout.
---@param root string host project path
---@return string[] host_dirs
function M.project_dirs(root)
  local key = run.project_key(root)
  local found = {}
  for _, pattern in ipairs({ 'target/*/' .. key, 'index/' .. key, 'state/*/' .. key }) do
    for _, dir in ipairs(vim.fn.glob(run.cache_dir() .. '/' .. pattern, true, true)) do
      if vim.fn.isdirectory(dir) == 1 then
        found[#found + 1] = dir
      end
    end
  end
  return found
end

--- How long a scratch file is kept. A week is long enough to still have the
--- log for a server that misbehaved yesterday, and short enough that the
--- directory cannot grow without bound.
local STATE_TTL = 7 * 24 * 60 * 60

--- Delete scratch files older than `STATE_TTL`.
---
--- Nothing that writes here cleans up after itself -- verified 2026-09-12
--- against biome 2.5.13, which keeps one log file per hour of use and prunes
--- none of them, however old. Left alone the directory grows for as long as
--- the developer uses rift.
---
--- By modification time rather than by name, so this stays true for whatever
--- the next server that needs scratch space decides to call its files. Only
--- regular files at the top level: a directory is structure a server made
--- for itself, and removing it is not rift's call.
---
--- Best effort throughout. This runs on the attach path and a file that
--- cannot be read or removed is not a reason to fail an attach -- at worst
--- it is removed on the next connect.
---@param dir string
local function prune_state(dir)
  local cutoff = os.time() - STATE_TTL

  local ok, entries = pcall(vim.fs.dir, dir)
  if not ok then
    return
  end

  for name, kind in entries do
    if kind == 'file' then
      local path = dir .. '/' .. name
      local stat = vim.uv.fs_stat(path)
      -- Unlinking a file a daemon still holds open is safe on Unix, and an
      -- untouched-for-a-week file is not one anybody is writing to anyway.
      if stat and stat.mtime.sec < cutoff then
        log.debug('rift: pruning stale scratch file ' .. path)
        vim.fn.delete(path)
      end
    end
  end
end

--- The writable directory `server` gets at `/opt/rift-state/<server>`,
--- created on demand.
---
--- Some servers are not a lone process reading stdio. `biome lsp-proxy`
--- starts a daemon that opens a log directory before it will answer
--- `initialize`, and it does not create one -- it exits with "Error reading
--- the log directory/files". A tooling container is cloned from the app
--- image, which may be distroless, so `sh -c 'mkdir -p …'` is not available
--- to make one. A bind mount is: docker creates the destination itself, and
--- it is writable.
---
--- Per server rather than shared, because two daemons writing one log
--- directory is a debugging problem nobody wants.
---@param server string adapter name
---@return string host_dir
---@return string container_dir
function M.state_dir(server)
  local host = run.cache_dir() .. '/state/' .. server
  vim.fn.mkdir(host, 'p')
  -- The container runs as the app's user, whose uid need not be the host
  -- user's, and the daemon must be able to write here or it never starts.
  -- rift's own cache directory, so the permission stays scoped to it.
  vim.uv.fs_chmod(host, 511) -- 0777
  prune_state(host)
  return host, M.RIFT_STATE .. '/' .. server
end

--- musl's dynamic loader, by docker architecture. Its presence is what
--- separates an Alpine-style image from a glibc one.
local MUSL_LOADER = {
  arm64 = '/lib/ld-musl-aarch64.so.1',
  amd64 = '/lib/ld-musl-x86_64.so.1',
}

--- Which C library the image provides, keyed by image id.
local libc_cache = {}

--- `"musl"` or `"gnu"`: which C library `app`'s image provides.
---
--- Asked because "prefer the musl asset, it is static" is not true of every
--- project. rust-analyzer publishes *dynamically* linked musl **and** glibc
--- builds and no static one, so the wrong choice fails to exec at all --
--- exit 127, before any of the server's own code runs, which looks exactly
--- like a missing binary and says nothing about why.
---
--- Decided by docker's own contract rather than by what the loader prints:
--- **127** is the entrypoint not existing, **125** is docker failing to run
--- anything, and every other code means the loader was there and ran. musl's
--- loader exits **1** on `--version`, so success is the wrong signal.
---
--- glibc is the fallback for "could not tell": it is what every mainstream
--- base image ships, and an image with no libc at all has no toolchain
--- either, which the adapter's `requires` preflight has already refused.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path, for the probe container
---@return string libc `"musl"` or `"gnu"`
function M.libc(cfg, app, root)
  local key = tostring(app.image)
  if libc_cache[key] then
    return libc_cache[key]
  end

  local platform = M.platform(app)
  local loader = platform and MUSL_LOADER[platform.arch]

  local answer = 'gnu'
  if loader then
    local _, _, code = run.probe(cfg, app, root, loader, { '--version' })
    if code ~= nil and code ~= 127 and code ~= 125 then
      answer = 'musl'
    end
  end

  log.debug(string.format('rift: image %s provides %s libc', key, answer))
  libc_cache[key] = answer
  return answer
end

--- Run a host tool (`curl`, `tar`, `unzip`). Never throws: a missing tool
--- comes back as a non-zero code with the spawn error in `stderr`.
---@param argv string[]
---@param opts { timeout: integer?, cwd: string? }?
---@return string stdout
---@return integer code
---@return string stderr
function M.exec(argv, opts)
  opts = opts or {}
  log.debug('rift.provision: ' .. table.concat(argv, ' '))
  local result, err =
    async.system(argv, { text = true, timeout = opts.timeout or 120000, cwd = opts.cwd })
  if not result then
    return '', 1, tostring(err)
  end
  return result.stdout or '', result.code, result.stderr or ''
end

--- Download `url` to `dest`. Fails on HTTP errors (`-f`) and on an empty
--- file, which is what a redirect to an error page looks like.
---@param url string
---@param dest string
---@return boolean ok
---@return string? err
function M.download(url, dest)
  vim.fn.mkdir(vim.fs.dirname(dest), 'p')
  local _, code, stderr = M.exec({ 'curl', '-fsSL', '--retry', '2', '-o', dest, url })
  if code ~= 0 then
    vim.fn.delete(dest)
    return false, string.format('download failed (%s): %s', url, vim.trim(stderr))
  end
  local stat = vim.uv.fs_stat(dest)
  if not stat or stat.size == 0 then
    vim.fn.delete(dest)
    return false, 'download was empty: ' .. url
  end
  return true, nil
end

local LATEST_TTL = 24 * 60 * 60

--- The tag of `repo`'s latest GitHub release, cached for a day under
--- `downloads/<repo>.latest` so an unauthenticated API budget lasts.
---@param repo string `owner/name`
---@param downloads string dir
---@return string? tag
---@return string? err
function M.github_latest(repo, downloads)
  local cache = downloads .. '/' .. repo .. '.latest'
  local stat = vim.uv.fs_stat(cache)
  if stat and os.time() - stat.mtime.sec < LATEST_TTL then
    local tag = vim.trim(table.concat(vim.fn.readfile(cache), ''))
    if tag ~= '' then
      return tag, nil
    end
  end

  local url = string.format('https://api.github.com/repos/%s/releases/latest', repo)
  local stdout, code, stderr =
    M.exec({ 'curl', '-fsSL', '-H', 'Accept: application/vnd.github+json', url })
  if code ~= 0 then
    return nil, string.format('release lookup failed (%s): %s', url, vim.trim(stderr))
  end

  local ok, decoded = pcall(vim.json.decode, stdout)
  local tag = ok and type(decoded) == 'table' and decoded.tag_name or nil
  if type(tag) ~= 'string' or tag == '' then
    return nil, 'release lookup returned no tag_name: ' .. url
  end

  vim.fn.mkdir(vim.fs.dirname(cache), 'p')
  vim.fn.writefile({ tag }, cache)
  return tag, nil
end

--- Whether `path` is an archive `M.extract` can unpack, as opposed to a bare
--- gzipped executable (`.gz`) or a raw binary.
---@param path string
---@return boolean
function M.is_archive(path)
  return path:match('%.tar%.gz$') ~= nil
    or path:match('%.tgz$') ~= nil
    or path:match('%.tar%.xz$') ~= nil
    or path:match('%.zip$') ~= nil
end

--- Unpack `archive` into `dir`. One `vim.system` per step, never `sh -c`.
---@param archive string
---@param dir string
---@param strip integer? leading path components to drop (tar only)
---@return boolean ok
---@return string? err
function M.extract(archive, dir, strip)
  vim.fn.mkdir(dir, 'p')
  local argv
  if archive:match('%.tar%.gz$') or archive:match('%.tgz$') then
    argv = { 'tar', '-xzf', archive, '-C', dir }
    if strip and strip > 0 then
      argv[#argv + 1] = '--strip-components=' .. strip
    end
  elseif archive:match('%.tar%.xz$') then
    -- `-xf`, not `-xJf`: both GNU tar and the bsdtar on macOS detect xz from
    -- the stream, and GNU tar still needs the `xz` binary either way.
    argv = { 'tar', '-xf', archive, '-C', dir }
    if strip and strip > 0 then
      argv[#argv + 1] = '--strip-components=' .. strip
    end
  elseif archive:match('%.zip$') then
    argv = { 'unzip', '-q', '-o', archive, '-d', dir }
  else
    return false, 'not an archive: ' .. archive
  end
  local _, code, stderr = M.exec(argv)
  if code ~= 0 then
    return false, string.format('extracting %s failed: %s', archive, vim.trim(stderr))
  end
  return true, nil
end

--- Decompress a plain `.gz` -- one compressed file, not a tarball -- to
--- `dest`.
---
--- `gzip -d` derives its output name from its input and writes it beside it,
--- and there is no shell here to redirect a stream, so the input is staged
--- at `<dest>.gz` and the suffix is what gets dropped. rust-analyzer
--- publishes its server this way.
---@param archive string
---@param dest string
---@return boolean ok
---@return string? err
function M.gunzip(archive, dest)
  vim.fn.mkdir(vim.fs.dirname(dest), 'p')
  local staged = dest .. '.gz'
  vim.fn.delete(dest)
  vim.fn.delete(staged)

  -- Same cache tree in the normal case, so a rename; a copy only if the
  -- downloads dir turns out to be on another filesystem.
  if not vim.uv.fs_rename(archive, staged) then
    if not vim.uv.fs_copyfile(archive, staged) then
      return false, 'could not stage ' .. archive .. ' for decompression'
    end
    vim.fn.delete(archive)
  end

  local _, code, stderr = M.exec({ 'gzip', '-d', '-f', staged })
  if code ~= 0 then
    vim.fn.delete(staged)
    return false, string.format('decompressing %s failed: %s', archive, vim.trim(stderr))
  end

  if not vim.uv.fs_stat(dest) then
    return false, 'gzip produced no ' .. dest
  end
  return true, nil
end

--- Find a regular file called `name` at most `depth` levels under `dir`.
--- Release tarballs put the binary either at the top or in one
--- `<name>-<platform>/` directory; deeper than that is a different asset.
---@param dir string
---@param name string
---@param depth integer
---@return string? path
function M.find_file(dir, name, depth)
  for entry, kind in vim.fs.dir(dir, { depth = depth }) do
    if kind == 'file' and vim.fs.basename(entry) == name then
      return dir .. '/' .. entry
    end
  end
  return nil
end

--- Point the symlink `link` at `target` atomically: a temp link is created
--- beside it and renamed over, so a concurrent attach sees either the old
--- binary or the new one, never a missing file.
---
--- `target` must be **relative** to the link's directory. The link is read
--- inside the container, where the host cache path does not exist.
---@param link string
---@param target string relative
---@return boolean ok
---@return string? err
function M.link(link, target)
  -- A scoped npm package puts the link one directory deeper than an
  -- unscoped one (`lib/js/@scope/name`), so the parent may not exist yet.
  vim.fn.mkdir(vim.fs.dirname(link), 'p')
  local tmp =
    string.format('%s/.%s.tmp.%d', vim.fs.dirname(link), vim.fs.basename(link), vim.fn.getpid())
  vim.fn.delete(tmp)
  local ok, err = vim.uv.fs_symlink(target, tmp)
  if not ok then
    return false, 'symlink failed: ' .. tostring(err)
  end
  local rok, rerr = vim.uv.fs_rename(tmp, link)
  if not rok then
    vim.fn.delete(tmp)
    return false, 'symlink swap failed: ' .. tostring(rerr)
  end
  return true, nil
end

--- Link `bin/<platform>/<bin>` at `found`, an executable somewhere under
--- the mount, and make it executable for whatever user the container runs
--- as. The last step of every kind that delivers one binary at the mount
--- root (`static_binary`, `go_install`).
---@param ctx rift.provision.Ctx
---@param found string absolute path inside `ctx.bin_dir`
---@return string? link
---@return string? err
function M.install_bin(ctx, found)
  local link = ctx.bin_dir .. '/' .. ctx.descriptor.bin
  local relative = found:sub(#ctx.bin_dir + 2)
  vim.uv.fs_chmod(found, 493) -- 0755
  local ok, err = M.link(link, relative)
  if not ok then
    return nil, 'rift: ' .. err
  end
  return link, nil
end

--- `../` repeated once per directory between `base` and `link`'s parent.
---
--- The prefix a relative symlink target needs to climb back to `base`. It
--- cannot be a constant: `lib/js/pyright` is two levels down and
--- `lib/js/@vtsls/language-server` is three, and a wrong count produces a
--- link that resolves nowhere inside the container.
---@param base string
---@param link string a path under `base`
---@return string
function M.climb(base, link)
  local rest = link:sub(#base + 2)
  local _, depth = rest:gsub('/', '')
  return string.rep('../', depth)
end

--- `ctx.platform` plus the image's C library, for choosing an asset.
---
--- Only ever called on the download path: it costs a container, and every
--- kind's cache hit has to stay a single stat. An asset spelled as a plain
--- pattern never reads `libc`, so nothing but a libc-aware adapter pays.
---@param ctx rift.provision.Ctx
---@return rift.Platform
function M.platform_for(ctx)
  return vim.tbl_extend('force', ctx.platform, {
    libc = M.libc(ctx.cfg, ctx.app, ctx.root),
  })
end

--- Where a version is unpacked, under the mount.
---
--- For a **libc-sensitive** server the C library is part of the path, not
--- just of the asset name. The cache is keyed by platform, so one
--- `bin/linux-amd64` directory serves a Debian project and an Alpine one on
--- the same machine -- and without this the first install would win and the
--- second would silently get a binary that cannot exec.
---@param ctx rift.provision.Ctx
---@param tag string
---@return string
function M.version_dir(ctx, tag)
  local base = ctx.bin_dir .. '/versions/' .. ctx.adapter.name
  if not ctx.descriptor.libc_sensitive then
    return base .. '/' .. tag
  end
  return string.format('%s/%s/%s', base, M.libc(ctx.cfg, ctx.app, ctx.root), tag)
end

--- Whether what is linked at `link` was installed for a different C library
--- than this image provides.
---
--- The hot path is a stat on that link, so without this check a cached
--- artifact is reused for any image of the same platform. Only asked for a
--- libc-sensitive server, and `libc` is memoised per image, so it costs one
--- container on the first attach of a session -- the same price the
--- `requires` preflight already pays.
---
--- A link rift did not write -- a binary the developer placed by hand -- is
--- left alone: they know what they installed.
---@param ctx rift.provision.Ctx
---@param link string
---@param opts { libc_sensitive: boolean? }? overrides the descriptor's flag,
---  for an artifact that has no descriptor of its own (`node`)
---@return boolean
function M.wrong_libc(ctx, link, opts)
  local sensitive = ctx.descriptor and ctx.descriptor.libc_sensitive
  if opts and opts.libc_sensitive ~= nil then
    sensitive = opts.libc_sensitive
  end
  if not sensitive then
    return false
  end

  local target = vim.uv.fs_readlink(link)
  if not target then
    return false
  end

  local want = '/' .. M.libc(ctx.cfg, ctx.app, ctx.root) .. '/'
  return not target:find(want, 1, true)
end

---@class rift.provision.Ctx
---@field cfg table
---@field app table
---@field adapter rift.lsp.Adapter
---@field descriptor table `adapter.provision`
---@field platform rift.Platform
---@field bin_dir string host dir mounted at `/opt/rift`
---@field root string host project path, for labelling a builder container
---@field version string `"latest"` or a pinned tag
---@field downloads string transient dir

--- Make sure `adapter`'s artifact is in the cache for `app`'s platform and
--- return its **in-container** path, `/opt/rift/<bin>`.
---
--- Called on every attach, so the hit path is a single `stat` and no
--- network. Dispatches on `adapter.provision.kind` to `provision/<kind>.lua`.
---@param cfg table
---@param app table
---@param adapter rift.lsp.Adapter
---@param opts { version: string?, root: string? }?
---@return string? server_bin
---@return string? err
function M.ensure(cfg, app, adapter, opts)
  opts = opts or {}
  local desc = adapter.provision
  if type(desc) ~= 'table' or not desc.kind or not desc.bin then
    return nil, string.format('rift: adapter `%s` declares no provision', adapter.name)
  end

  local platform, perr = M.platform(app)
  if not platform then
    return nil, perr
  end

  local ok, kind = pcall(require, 'rift.provision.' .. desc.kind)
  if not ok or type(kind) ~= 'table' or type(kind.ensure) ~= 'function' then
    return nil, string.format('rift: unknown provision kind `%s` for `%s`', desc.kind, adapter.name)
  end

  -- The caller has already settled the precedence (a `.rift.json` pin, then
  -- what the adapter derives from the project); this module only knows
  -- "this version or the latest".
  local version = opts.version or 'latest'

  local ctx = {
    cfg = cfg,
    app = app,
    adapter = adapter,
    descriptor = desc,
    platform = platform,
    bin_dir = run.bin_mount(app),
    -- Only `go_install` uses it, to label the container it starts for the
    -- project that asked for the build. Falls back to the cache dir so a
    -- kind that needs it is never handed nil.
    root = opts.root or run.cache_dir(),
    version = version,
    downloads = run.cache_dir() .. '/downloads',
  }

  local host_bin, err = kind.ensure(ctx)
  if not host_bin then
    return nil, err
  end

  -- Most kinds put the entrypoint at the mount root. A kind whose layout
  -- differs -- `npm_binary` keeps the binary inside its package directory,
  -- because it reads data files from beside itself -- says so itself rather
  -- than having the exception encoded here.
  if type(kind.server_bin) == 'function' then
    return kind.server_bin(desc), nil
  end

  return M.RIFT_BIN .. '/' .. desc.bin, nil
end

return M
