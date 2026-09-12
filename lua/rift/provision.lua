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
--- plus `downloads/` (transient) beside `bin/`.
local adapters = require('rift.adapters.lsp')
local log = require('rift.log')
local run = require('rift.run')

local M = {}

--- Where the host cache is mounted inside every tooling container.
M.RIFT_BIN = '/opt/rift'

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
  local ok, result = pcall(function()
    return vim
      .system(argv, { text = true, timeout = opts.timeout or 120000, cwd = opts.cwd })
      :wait()
  end)
  if not ok then
    return '', 1, tostring(result)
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

  -- Precedence: what the developer pinned in `.rift.json`, then what the
  -- caller derived (for `tsc`, the project's own TypeScript version), then
  -- the latest release. An explicit pin is a decision and always wins.
  local version = adapters.overrides(cfg, adapter.name).version or opts.version or 'latest'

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
