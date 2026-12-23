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

--- Where `project_dir` puts a project's directory, without creating it.
---@param kind string
---@param root string
---@param scope string?
---@return string
function M.project_path(kind, root, scope)
  local parts = { run.cache_dir(), kind }
  if scope and scope ~= '' then
    parts[#parts + 1] = scope
  end
  parts[#parts + 1] = run.project_key(root)
  return table.concat(parts, '/')
end

--- A writable per-project directory in the host cache, created on demand.
---
--- For the servers that insist on writing beside the source: cargo builds
--- into `<project>/target`, clangd's background index into `.cache/clangd`
--- beside the compilation database. Under path parity those are the
--- developer's own directories, so rift points each server at one of its own
--- instead and mounts it where the server expects to write. Nothing lands in
--- the repo, a host-run `cargo build` and the container never fight over the
--- same artifacts, and the cache outlives both the tooling container and a
--- `docker compose down -v`.
---
--- Keyed by `run.project_key`, the same segment the env files use.
---@param kind string cache subdirectory, e.g. `"target"` or `"index"`
---@param root string host project path
---@param scope string? extra segment, for state that is not portable between
---  platforms -- cargo artifacts are per target triple, an index is not
---@return string host_dir
function M.project_dir(kind, root, scope)
  local dir = M.project_path(kind, root, scope)
  run.mkdir(dir)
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
  local patterns = { 'target/*/' .. key, 'gocache/*/' .. key, 'index/' .. key, 'state/*/' .. key }
  for _, pattern in ipairs(patterns) do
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
  run.mkdir(host)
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

--- Drop the memoised C library answers. `lsp.forget` calls it.
function M.forget()
  libc_cache = {}
end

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
--- glibc is the fallback for "could not tell" -- docker failing, or the
--- probe timing out (`run.answered`): it is what every mainstream base image
--- ships, and an image with no libc at all has no toolchain either, which
--- the adapter's `requires` preflight has already refused.
---
--- A real answer is also saved on disk for this container and image
--- (`run.remember`), so a later Neovim asks nothing. "Could not tell" is not
--- saved.
---
--- Asked once however many servers attach at the same time: the others
--- wait for the first's answer (`async.exclusive`).
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path, for the probe container
---@return string libc `"musl"` or `"gnu"`
function M.libc(cfg, app, root)
  local key = tostring(app.image)

  async.exclusive('libc\0' .. key, function()
    if libc_cache[key] then
      return
    end

    local saved = run.recall(root, app, 'libc')
    if saved == 'musl' or saved == 'gnu' then
      log.debug(string.format('rift: image %s provides %s libc (saved)', key, saved))
      libc_cache[key] = saved
      return
    end

    local platform = M.platform(app)
    local loader = platform and MUSL_LOADER[platform.arch]

    local answer = 'gnu'
    if loader then
      local _, _, code = run.probe(cfg, app, root, loader, { '--version' })
      if run.answered(code) then
        answer = code == 127 and 'gnu' or 'musl'
        run.remember(root, app, 'libc', answer)
      end
    end

    log.debug(string.format('rift: image %s provides %s libc', key, answer))
    libc_cache[key] = answer
  end)

  return libc_cache[key]
end

--- Whether provisioning `adapter` asks which C library the image has: a
--- libc-sensitive artifact (rust-analyzer, clangd), or a server on rift's
--- Node, which is one. `lsp.attach` uses it to ask ahead, beside the other
--- questions the attach puts to the image.
---@param adapter rift.lsp.Adapter
---@return boolean
function M.asks_libc(adapter)
  local desc = adapter.provision
  if type(desc) ~= 'table' then
    return false
  end
  return desc.libc_sensitive == true or desc.kind == 'js_bundle'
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

--- curl exit codes that mean no answer came back at all: the proxy or host
--- name did not resolve (5, 6), the connection was refused (7), TLS failed
--- to start (35), or it dropped before a reply (52, 55, 56). 28 is a
--- timeout, or `download`'s stall limit.
local NO_ANSWER =
  { [5] = true, [6] = true, [7] = true, [35] = true, [52] = true, [55] = true, [56] = true }
local TIMED_OUT = 28

--- A sentence for a curl that got no answer from `url`'s host, or nil when
--- the host answered -- an HTTP error keeps the caller's own message, and so
--- does a curl that could not start (1, from `exec`).
---
--- An HTTP error is recognised by what curl says, not only by its code:
--- `-f` exits 22 over HTTP/1.1 but 56 over HTTP/2 (curl 8, a real 404 from
--- github.com), and 56 is otherwise a dropped connection.
---
--- For every network step rift takes, so an offline developer reads the
--- same thing whichever server they installed, instead of `curl: (6)` in
--- the middle of a URL.
---@param url string
---@param code integer curl's exit code
---@param stderr string
---@return string?
function M.unreachable(url, code, stderr)
  if stderr:find('returned error: %d%d%d') then
    return nil
  end
  local host = url:match('^%a+://([^/]+)') or url
  local said = vim.trim(stderr) ~= '' and vim.trim(stderr) or ('curl exited ' .. code)
  local what
  if NO_ANSWER[code] then
    what = 'could not reach ' .. host
  elseif code == TIMED_OUT then
    what = 'the connection to ' .. host .. ' stalled or timed out'
  else
    return nil
  end
  return string.format(
    '%s (%s); check the network connection, proxy or VPN, then run :RiftConnect',
    what,
    said
  )
end

--- The body at `url`: the small text answers rift reads, such as a
--- published checksum.
---@param url string
---@return string? body
---@return string? err
function M.fetch(url)
  local stdout, code, stderr = M.exec({ 'curl', '-fsSL', '--retry', '2', url })
  if code ~= 0 then
    return nil,
      string.format(
        'fetching %s failed: %s',
        url,
        M.unreachable(url, code, stderr) or vim.trim(stderr)
      )
  end
  return stdout, nil
end

--- The whole-download cap. Not what catches a dead link -- the stall limit
--- below does that in half a minute -- but the bound on a slow one that is
--- still moving: Node is ~30 MB and clangd's zip larger, and the 120 s every
--- other host command gets killed both on a hotel connection.
local DOWNLOAD_TIMEOUT_MS = 900000

--- Give up when fewer than `STALL_BYTES` a second arrive for `STALL_SECONDS`.
local STALL_SECONDS, STALL_BYTES = '30', '1024'

--- Where this process downloads `name` under `downloads`.
---
--- The pid is in the name because the archive is deleted once it is
--- unpacked: two Neovims on a cold cache sharing one name would write one
--- download over the other, and the first to finish would delete the file
--- the second is about to unpack. Prefixed, so the suffix `extract` goes by
--- is untouched; beside a scoped package's own directory, so nothing is left
--- behind once the file is gone.
---@param downloads string
---@param name string asset or tarball name, may contain `/`
---@return string
function M.download_path(downloads, name)
  local path = downloads .. '/' .. name
  return string.format('%s/%d-%s', vim.fs.dirname(path), vim.fn.getpid(), vim.fs.basename(path))
end

--- `shasum -a <bits>`, or coreutils' `sha<bits>sum` where perl's `shasum`
--- is not installed. Either prints the hex digest first.
local SHA_BITS = { sha1 = '1', sha256 = '256', sha512 = '512' }

---@param bits string
---@param path string
---@return string[]?
local function hash_argv(bits, path)
  if vim.fn.executable('shasum') == 1 then
    return { 'shasum', '-a', bits, path }
  end
  local coreutils = 'sha' .. bits .. 'sum'
  if vim.fn.executable(coreutils) == 1 then
    return { coreutils, path }
  end
  return nil
end

--- Check `path` against every digest in `sums`, all hex.
---@param path string
---@param sums { sha1: string?, sha256: string?, sha512: string? }?
---@return boolean ok
---@return string? err
function M.verify(path, sums)
  for algo, want in pairs(sums or {}) do
    local bits = SHA_BITS[algo]
    if not bits then
      return false, 'unknown checksum algorithm ' .. tostring(algo)
    end
    local argv = hash_argv(bits, path)
    if not argv then
      return false, string.format('neither shasum nor sha%ssum is installed to check it', bits)
    end
    local stdout, code, stderr = M.exec(argv)
    local got = code == 0 and stdout:match('^(%x+)') or nil
    if not got then
      return false, string.format('checking it failed: %s', vim.trim(stderr))
    end
    if got:lower() ~= want:lower() then
      return false, string.format('%s mismatch: published %s, downloaded %s', algo, want, got)
    end
  end
  return true, nil
end

--- Download `url` to `dest`. Fails on HTTP errors (`-f`), on a transfer that
--- stalls, on an empty file, which is what a redirect to an error page looks
--- like, and on a file that does not match `opts.checksum`. Whatever fails
--- is deleted: nothing unverified is left for a caller to unpack.
---@param url string
---@param dest string a `download_path`, so no other process writes it
---@param opts { checksum: table? }?
---@return boolean ok
---@return string? err
function M.download(url, dest, opts)
  opts = opts or {}
  run.mkdir(vim.fs.dirname(dest))
  local _, code, stderr = M.exec({
    'curl',
    '-fsSL',
    '--retry',
    '2',
    '--speed-time',
    STALL_SECONDS,
    '--speed-limit',
    STALL_BYTES,
    '-o',
    dest,
    url,
  }, { timeout = DOWNLOAD_TIMEOUT_MS })
  if code ~= 0 then
    vim.fn.delete(dest)
    return false,
      string.format(
        'download failed (%s): %s',
        url,
        M.unreachable(url, code, stderr) or vim.trim(stderr)
      )
  end
  local stat = vim.uv.fs_stat(dest)
  if not stat or stat.size == 0 then
    vim.fn.delete(dest)
    return false, 'download was empty: ' .. url
  end
  if opts.checksum then
    local ok, err = M.verify(dest, opts.checksum)
    if not ok then
      vim.fn.delete(dest)
      return false, string.format('download rejected (%s): %s', url, err)
    end
  end
  return true, nil
end

--- The sha256 GitHub lists for `asset` on a release's asset page, from the
--- page's HTML.
---
--- Each asset on the page is a download link followed by its digest
--- (`sha256:<hex>`, recorded by GitHub when the file was uploaded). Only the
--- stretch from this asset's own link to the next asset's link is read, so a
--- neighbour's digest is never taken for this one; the closing quote keeps
--- `x.tar.xz` from matching `x.tar.xz.sig`. Anything but exactly one digest
--- there is an error: a page GitHub has reshaped must refuse the download,
--- not skip the check.
---@param html string
---@param repo string `owner/name`
---@param tag string
---@param asset string
---@return string? hex
---@return string? err
function M.parse_github_digest(html, repo, tag, asset)
  local prefix = string.format('href="/%s/releases/download/%s/', repo, tag)
  local _, start = html:find(prefix .. asset .. '"', 1, true)
  if not start then
    return nil, string.format('%s is not on the release page', asset)
  end
  local stop = html:find(prefix, start + 1, true) or #html + 1
  local found = {}
  for hex in html:sub(start + 1, stop - 1):gmatch('sha256:(%x+)') do
    if #hex == 64 then
      found[hex:lower()] = true
    end
  end
  local hexes = vim.tbl_keys(found)
  if #hexes == 0 then
    -- GitHub started recording digests in June 2025 and did not backfill
    -- them: for clangd, 20.1.8 is the first release that has one.
    return nil,
      string.format(
        'the release page lists no sha256 for %s. GitHub records one only for assets '
          .. 'uploaded since June 2025, so an older release cannot be verified: '
          .. 'pin a newer version',
        asset
      )
  end
  if #hexes > 1 then
    return nil, string.format('the release page lists more than one sha256 for %s', asset)
  end
  return hexes[1], nil
end

--- The checksum a GitHub release publishes for `url`, as `download` takes
--- it, or nil when the descriptor declares none.
---
--- `checksum = 'sha256_file'`: a `<asset>.sha256` beside each asset holding
--- `<hex>  <asset>`, as cargo-dist writes them (ty, ruff).
---
--- `checksum = 'github_digest'`: the sha256 GitHub records for every release
--- asset, for a project that publishes no checksum file of its own (clangd).
--- Read from the release's asset page
--- (`github.com/<repo>/releases/expanded_assets/<tag>`), a web page like the
--- `releases/latest` redirect `github_latest` reads, not the REST API with
--- its 60-requests-an-hour budget. Same trust as a `.sha256`: both are
--- served by GitHub beside the asset.
---
--- A descriptor that declares a checksum and a checksum that cannot be had
--- is a refusal, not an unverified install.
---@param desc table the descriptor
---@param url string the asset's download URL
---@return table? sums
---@return string? err
function M.release_checksum(desc, url)
  if desc.checksum == nil then
    return nil, nil
  end

  -- Checksums pinned in the descriptor, for an adapter rift ships at a
  -- version it was tested with.
  if type(desc.checksum) == 'table' then
    local asset = vim.fs.basename(url)
    local hex = desc.checksum[asset]
    if not hex then
      return nil, 'rift pins no sha256 for ' .. asset
    end
    return { sha256 = hex }, nil
  end

  if desc.checksum == 'github_digest' then
    local repo, tag, asset =
      url:match('^https://github%.com/([^/]+/[^/]+)/releases/download/([^/]+)/([^/]+)$')
    if not repo then
      return nil, 'not a GitHub release asset: ' .. url
    end
    local page = string.format('https://github.com/%s/releases/expanded_assets/%s', repo, tag)
    local html, ferr = M.fetch(page)
    if not html then
      return nil, ferr
    end
    local hex, perr = M.parse_github_digest(html, repo, tag, asset)
    if not hex then
      return nil, string.format('cannot verify %s: %s (%s)', asset, perr, page)
    end
    return { sha256 = hex }, nil
  end

  if desc.checksum ~= 'sha256_file' then
    return nil, string.format('unknown checksum `%s`', tostring(desc.checksum))
  end

  local body, err = M.fetch(url .. '.sha256')
  if not body then
    return nil, err
  end
  local hex = body:match('^%s*(%x+)')
  if not hex or #hex ~= 64 then
    return nil, 'no sha256 in ' .. url .. '.sha256'
  end
  return { sha256 = hex }, nil
end

local LATEST_TTL = 24 * 60 * 60

--- The tag of `repo`'s latest GitHub release, cached for a day under
--- `downloads/<repo>.latest`.
---
--- Read from the redirect `github.com/<repo>/releases/latest` answers --
--- `302` to `…/releases/tag/<tag>` -- rather than from the REST API, which
--- allows 60 unauthenticated requests an hour per address. Everyone behind
--- one address shares that budget: an office network, a CI runner, every
--- other tool on the machine that asks GitHub anything. The web redirect has
--- no such budget and needs no token.
---
--- A HEAD request that does not follow the redirect: the tag is in the
--- `Location` it answers with, and the page it leads to is not needed.
---@param repo string `owner/name`
---@param downloads string dir
---@param opts { force: boolean? }? `force` skips the cache file, for
---  `:RiftUpdate`, whose whole point is to ask again
---@return string? tag
---@return string? err
function M.github_latest(repo, downloads, opts)
  local cache = downloads .. '/' .. repo .. '.latest'
  local stat = not (opts and opts.force) and vim.uv.fs_stat(cache) or nil
  if stat and os.time() - stat.mtime.sec < LATEST_TTL then
    local tag = vim.trim(table.concat(vim.fn.readfile(cache), ''))
    if tag ~= '' then
      return tag, nil
    end
  end

  local url = string.format('https://github.com/%s/releases/latest', repo)
  local stdout, code, stderr = M.exec({
    'curl',
    '-sS',
    '-I',
    '--retry',
    '2',
    '-o',
    '/dev/null',
    '-w',
    '%{http_code} %{redirect_url}',
    url,
  })

  -- Without `-f` an HTTP error is an answer, handled below; a non-zero exit
  -- is curl's own failure, almost always no answer at all.
  if code ~= 0 then
    return nil,
      M.unreachable(url, code, stderr) or string.format(
        'release lookup failed (%s): %s',
        url,
        vim.trim(stderr)
      )
  end

  local status, location = vim.trim(stdout):match('^(%d+)%s*(.*)$')
  if status == '404' then
    return nil, string.format('github.com/%s not found', repo)
  end
  if status ~= '301' and status ~= '302' then
    return nil, string.format('github.com answered %s for %s', tostring(status), url)
  end

  -- Everything after `/releases/tag/`: biome's tags contain slashes
  -- (`@biomejs/biome@2.5.14`). A repository with no release is sent to
  -- `/releases` instead.
  local raw = (location or ''):match('/releases/tag/(.+)$')
  if not raw then
    return nil, string.format('github.com/%s has no published release', repo)
  end
  local tag = raw:gsub('%%(%x%x)', function(hex)
    return string.char(tonumber(hex, 16))
  end)

  run.mkdir(vim.fs.dirname(cache))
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
    or path:match('%.vsix$') ~= nil
end

--- Host tools `extract` or `gunzip` needs for an asset called `name`.
---@param name string
---@return string[]
function M.archive_tools(name)
  if name:match('%.tar%.xz$') then
    return { 'tar', 'xz' }
  elseif name:match('%.tar%.gz$') or name:match('%.tgz$') then
    return { 'tar' }
  elseif name:match('%.zip$') or name:match('%.vsix$') then
    return { 'unzip' }
  elseif name:match('%.gz$') then
    return { 'gzip' }
  end
  return {}
end

--- The order `host_tools` reports in; a tool not listed goes last.
local TOOL_ORDER = { 'curl', 'tar', 'xz', 'unzip', 'gzip', 'shasum' }

--- Needed on Linux only: GNU tar hands a `.tar.xz` to an `xz` binary, the
--- bsdtar macOS ships decompresses it itself.
local LINUX_ONLY = { xz = true }

--- What `verify` uses where `shasum` is missing.
local ALTERNATIVES = { shasum = { 'sha256sum' } }

---@class rift.provision.HostTool
---@field bin string
---@field servers string[] sorted adapter names that need it
---@field linux_only boolean?
---@field alternatives string[]? any of these will do instead

--- Every host tool installing `adapters` needs, and which of them needs it.
---
--- Asked of each delivery kind (`kind.host_tools(desc)`), which answers from
--- the descriptor -- its asset's suffix, whether it checks a checksum -- so a
--- new adapter is reported without this list being edited. The caller
--- supplies the adapters: this module knows nothing about the registry.
---@param adapters rift.lsp.Adapter[]
---@return rift.provision.HostTool[]
function M.host_tools(adapters)
  local needed = {}
  for _, adapter in ipairs(adapters) do
    local desc = adapter.provision
    local ok, kind =
      pcall(require, 'rift.provision.' .. tostring(type(desc) == 'table' and desc.kind))
    if ok and type(kind) == 'table' and type(kind.host_tools) == 'function' then
      for _, bin in ipairs(kind.host_tools(desc)) do
        needed[bin] = needed[bin] or {}
        needed[bin][adapter.name] = true
      end
    end
  end

  local rank = {}
  for i, bin in ipairs(TOOL_ORDER) do
    rank[bin] = i
  end
  local bins = vim.tbl_keys(needed)
  table.sort(bins, function(a, b)
    local ra, rb = rank[a] or math.huge, rank[b] or math.huge
    if ra ~= rb then
      return ra < rb
    end
    return a < b
  end)

  local out = {}
  for _, bin in ipairs(bins) do
    local servers = vim.tbl_keys(needed[bin])
    table.sort(servers)
    out[#out + 1] = {
      bin = bin,
      servers = servers,
      linux_only = LINUX_ONLY[bin],
      alternatives = ALTERNATIVES[bin],
    }
  end
  return out
end

--- Unpack `archive` into `dir`. One `vim.system` per step, never `sh -c`.
---@param archive string
---@param dir string
---@param strip integer? leading path components to drop (tar only)
---@return boolean ok
---@return string? err
function M.extract(archive, dir, strip)
  run.mkdir(dir)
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
  elseif archive:match('%.zip$') or archive:match('%.vsix$') or archive:match('%.whl$') then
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
  run.mkdir(vim.fs.dirname(dest))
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
  run.mkdir(vim.fs.dirname(link))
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

--- The name of the shared link `latest` of a one-binary kind runs from,
--- under the mount root: the descriptor's `bin`, or `<bin>-<libc>` for a
--- libc-sensitive build.
---
--- Neither of rust-analyzer's builds runs on the other's image. With one
--- link, a connect to a project on the other C library moved it, and a
--- server of this project that started again afterwards could not exec. So
--- each C library has a link of its own, as Node has (`provision/node.lua`),
--- and a connect only ever moves its own.
---@param ctx rift.provision.Ctx
---@return string
function M.link_name(ctx)
  local desc = ctx.descriptor
  if desc.libc_sensitive then
    return desc.bin .. '-' .. M.libc(ctx.cfg, ctx.app, ctx.root)
  end
  return desc.bin
end

--- Link `bin/<platform>/<link_name>` at `found`, an executable somewhere
--- under the mount, and make it executable for whatever user the container
--- runs as. The last step of every kind that delivers one binary at the
--- mount root (`static_binary`, `go_install`).
---@param ctx rift.provision.Ctx
---@param found string absolute path inside `ctx.bin_dir`
---@return string? link
---@return string? err
function M.install_bin(ctx, found)
  local link = ctx.bin_dir .. '/' .. M.link_name(ctx)
  local relative = found:sub(#ctx.bin_dir + 2)
  vim.uv.fs_chmod(found, 493) -- 0755
  local ok, err = M.link(link, relative)
  if not ok then
    return nil, 'rift: ' .. err
  end
  return link, nil
end

--- The in-container path of `host_path`, which must be under `ctx.bin_dir`.
---
--- The host cache directory is mounted at `/opt/rift`, so the two sides of
--- the mount differ only in their prefix. Used for the artifacts a pin runs
--- from their own versioned directory instead of from the shared link.
---@param ctx rift.provision.Ctx
---@param host_path string
---@return string
function M.container_path(ctx, host_path)
  return M.RIFT_BIN .. host_path:sub(#ctx.bin_dir + 1)
end

--- Whether the symlink `link` resolves to `dir` or to something inside it.
---
--- How every kind answers "is the shared link already on this version": the
--- target is relative and its shape differs per kind -- `versions/ty/<tag>/…`
--- for one binary, `versions/clangd/<libc>/<tag>/<pkg>` for a package
--- directory -- so it is resolved rather than parsed.
---@param link string
---@param dir string
---@return boolean
function M.links_into(link, dir)
  local target = vim.uv.fs_readlink(link)
  if not target then
    return false
  end
  local resolved = vim.fs.normalize(vim.fs.dirname(link) .. '/' .. target)
  dir = vim.fs.normalize(dir)
  return resolved == dir or resolved:sub(1, #dir + 1) == dir .. '/'
end

--- The second half of every kind's `update`: nothing to do when the shared
--- link already resolves into `dir`, otherwise `install` it and say so.
---
--- The comparison is the link rather than a stored version, because the link
--- is the only record of what `latest` currently means on this machine.
---@param link string the shared link for this kind
---@param dir string where `tag` is unpacked
---@param tag string
---@param install fun(): string?, string?
---@return rift.provision.Update?
---@return string? err
function M.updated(link, dir, tag, install)
  if M.links_into(link, dir) then
    return { changed = false, tag = tag }, nil
  end
  local ok, err = install()
  if not ok then
    return nil, err
  end
  return { changed = true, tag = tag }, nil
end

--- `../` repeated once per directory between `base` and `link`'s parent.
---
--- The prefix a relative symlink target needs to climb back to `base`. It
--- cannot be a constant: `lib/js/pyright` is two levels down and
--- a scoped `lib/js/@scope/name` is three, and a wrong count produces a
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

--- A directory of this process's own beside `dir`, to unpack a version into
--- before `commit_version` moves it into place.
---
--- A version directory is only ever complete: it appears by one rename. A
--- second Neovim installing the same version at the same time unpacks into
--- its own, and neither deletes a directory the other may be filling.
---@param dir string a `version_dir`
---@return string
function M.stage_version(dir)
  local tmp = string.format('%s/.%s.%d', vim.fs.dirname(dir), vim.fs.basename(dir), vim.fn.getpid())
  vim.fn.delete(tmp, 'rf')
  run.mkdir(tmp)
  return tmp
end

--- Move the staged `tmp` into place as `dir`, or keep what is already there.
---
--- A `dir` holding `marker` is another process's finished install of the
--- same version, so it is kept and ours deleted. A `dir` without it is what
--- an earlier failure left, from before versions were staged, and is set
--- aside for ours: nothing can be running from a version missing its
--- binary.
---@param tmp string from `stage_version`
---@param dir string
---@param marker string path under `dir` a complete install has
---@return boolean ok
---@return string? err
function M.commit_version(tmp, dir, marker)
  local function complete()
    return vim.uv.fs_stat(dir .. '/' .. marker) ~= nil
  end

  -- rename(2) replaces an empty directory and refuses a non-empty one.
  if vim.uv.fs_rename(tmp, dir) then
    return true, nil
  end
  if not complete() then
    local stale = tmp .. '.stale'
    if vim.uv.fs_rename(dir, stale) then
      vim.fn.delete(stale, 'rf')
    end
    if vim.uv.fs_rename(tmp, dir) then
      return true, nil
    end
  end

  vim.fn.delete(tmp, 'rf')
  if complete() then
    return true, nil
  end
  return false, 'could not move ' .. tmp .. ' into place at ' .. dir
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
---@return boolean
function M.wrong_libc(ctx, link)
  local sensitive = ctx.descriptor and ctx.descriptor.libc_sensitive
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
---@field dry_run boolean? answer from the cache and never install

---@class rift.provision.Update
---@field changed boolean whether anything was downloaded and relinked
---@field tag string the version now installed, or the one asked for
---@field pinned boolean? the caller named a version, so nothing was looked
---  up; where that version came from is the caller's to say

--- What a kind's `ensure` returns for a `dry_run` miss. Never an error the
--- developer sees raw: `:checkhealth rift.lsp` turns it into a report with
--- the advice attached.
---@param what string the artifact's name
---@return string
function M.not_installed(what)
  return string.format('no %s in the cache', what)
end

--- Everything a kind's `ensure` and `update` need, from an adapter and the
--- bound container. Shared by both so a pin and an update read the same
--- descriptor, platform and cache layout.
---@param cfg table
---@param app table
---@param adapter rift.lsp.Adapter
---@param opts { version: string?, root: string?, dry_run: boolean? }
---@return rift.provision.Ctx? ctx
---@return string? err
---@return table? kind the delivery kind's module
local function build_ctx(cfg, app, adapter, opts)
  local desc = adapter.provision
  -- An adapter whose delivery depends on the engine (clangd on an arm64
  -- engine, RIFT-11) chooses its descriptor here; nil keeps the static one.
  if type(adapter.provision_for) == 'function' then
    desc = adapter.provision_for(cfg, app) or desc
  end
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

  return {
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
    -- The caller has already settled the precedence (a `.rift.json` pin,
    -- then what the adapter derives from the project); this module only
    -- knows "this version or the latest".
    version = opts.version or 'latest',
    downloads = run.cache_dir() .. '/downloads',
    dry_run = opts.dry_run,
  },
    nil,
    kind
end

--- The shared link `bin/<platform>/…` this kind installs `latest` at.
---
--- Every project on the machine runs whatever it points at, which is why
--- only `latest` may move it. A kind whose entrypoint is not at the mount
--- root says where it is (`npm_binary`, `release_dir`); the rest put it
--- there under `link_name`.
---@param ctx rift.provision.Ctx
---@param kind table
---@return string
local function link_for(ctx, kind)
  if type(kind.host_bin) == 'function' then
    return kind.host_bin(ctx.bin_dir, ctx.descriptor)
  end
  return ctx.bin_dir .. '/' .. M.link_name(ctx)
end

--- Make sure `adapter`'s artifact is in the cache for `app`'s platform and
--- return its **in-container** path.
---
--- `/opt/rift/<bin>` for `latest`, which runs from the link every project
--- shares; `/opt/rift/versions/…` for a pinned or project-derived version,
--- which runs from its own directory and never moves that link. Two
--- projects on different versions of one server therefore do not swap each
--- other's server out from under them.
---
--- Called on every attach, so the hit path is a single `stat` and no
--- network. Dispatches on `adapter.provision.kind` to `provision/<kind>.lua`.
---@param cfg table
---@param app table
---@param adapter rift.lsp.Adapter
---@param opts { version: string?, root: string?, dry_run: boolean? }?
---@return string? server_bin
---@return string? err
---@return table? extra what the adapter needs beyond the entrypoint --
---  `entry`, the versioned bundle a `js_bundle` runs
function M.ensure(cfg, app, adapter, opts)
  local ctx, cerr, kind = build_ctx(cfg, app, adapter, opts or {})
  if not ctx then
    return nil, cerr
  end

  -- One install of a server at a time in this Neovim. Staging directories
  -- and downloads are named by pid (`stage_version`, `download_path`), which
  -- keeps two Neovims apart but not two tasks in one.
  local host_bin, err, extra = async.exclusive(
    'ensure\0' .. ctx.bin_dir .. '\0' .. adapter.name,
    function()
      return kind.ensure(ctx)
    end
  )
  if not host_bin then
    return nil, err
  end

  -- A kind that starts its server some other way than from `/opt/rift`
  -- (LLVM's clangd, through rift's runtime loader on its own mounts) names
  -- the in-container entrypoint itself.
  if extra and extra.container_bin then
    return extra.container_bin, nil, extra
  end

  -- Not the shared link: a pin, running from its own versioned directory,
  -- or `js_bundle`'s Node, a runtime with a link per C library.
  if vim.fs.normalize(host_bin) ~= vim.fs.normalize(link_for(ctx, kind)) then
    return M.container_path(ctx, host_bin), nil, extra
  end

  -- Most kinds put the entrypoint at the mount root. A kind whose layout
  -- differs -- `npm_binary` keeps the binary inside its package directory,
  -- because it reads data files from beside itself -- says so itself rather
  -- than having the exception encoded here.
  if type(kind.server_bin) == 'function' then
    return kind.server_bin(ctx.descriptor), nil, extra
  end

  return M.RIFT_BIN .. '/' .. M.link_name(ctx), nil, extra
end

--- rift's own Node for `app`'s platform and C library, by its in-container
--- path, installed into the cache first if it is not there yet.
---
--- For a language probe in an image that has no `node` of its own: the
--- JavaScript one asks which TypeScript the project is on, and `ts_ls` runs
--- on this same Node anyway. A server gets its Node through `js_bundle`,
--- never through here, so no adapter is needed to name one.
---@param cfg table
---@param app table
---@param root string host project path, for the libc probe's name
---@return string? bin `/opt/rift/node-<libc>`
---@return string? err
function M.node(cfg, app, root)
  local platform, perr = M.platform(app)
  if not platform then
    return nil, perr
  end

  local ctx = {
    cfg = cfg,
    app = app,
    platform = platform,
    bin_dir = run.bin_mount(app),
    root = root,
    version = 'latest',
    downloads = run.cache_dir() .. '/downloads',
  }
  local host_bin, err, extra = require('rift.provision.node').ensure(ctx)
  if not host_bin then
    return nil, err
  end
  if extra and extra.container_bin then
    return extra.container_bin, nil, extra
  end
  return M.container_path(ctx, host_bin), nil
end

--- Move `latest` on: resolve the newest version, ignoring the cached answer,
--- and install it if the shared link is not already on it.
---
--- What `:RiftUpdate` runs. Deliberately not a time-to-live on `ensure`: the
--- attach path stays a single stat, and no attach ever reaches the network
--- because a day has passed.
---
--- Only `github_latest` caches an answer, so only it is asked to `force`;
--- the npm registry and the Go module proxy are asked afresh every time.
---
--- A server whose version the caller named is left alone -- the same rule as
--- `ensure`'s, seen from the other side: that version *is* what it runs, and
--- there is nothing to move.
---@param cfg table
---@param app table
---@param adapter rift.lsp.Adapter
---@param opts { version: string?, root: string? }? `version` is the pin or
---  the project-derived version, if the caller found one
---@return rift.provision.Update?
---@return string? err
function M.update(cfg, app, adapter, opts)
  local ctx, cerr, kind = build_ctx(cfg, app, adapter, opts or {})
  if not ctx then
    return nil, cerr
  end

  if ctx.version ~= 'latest' then
    return { changed = false, pinned = true, tag = ctx.version }, nil
  end

  if type(kind.update) ~= 'function' then
    return nil, string.format('rift: %s cannot be updated in place', adapter.name)
  end

  return kind.update(ctx)
end

return M
