--- LLVM's own arm64 clangd, for arm64 engines (RIFT-11, P3).
---
--- clangd/clangd publishes one Linux build, x86_64. The arm64 one is inside
--- LLVM's full release tarball, `LLVM-<tag>-Linux-ARM64.tar.xz` on
--- `llvm/llvm-project`'s `llvmorg-<tag>` release: 1.77 GB, of which clangd
--- keeps 112 MB (`bin/clangd` and `lib/clang/<major>/include`).
---
--- **Streamed, never stored.** `curl | xz -dc -T0 | tar -x <two members>`,
--- the sha256 taken from the same stream by `tee` into a FIFO. No 1.8 GB file
--- on disk. The digest is only known once the stream ends, so the members
--- land in a staging directory that is committed only if it matches and
--- deleted otherwise (native clangd page, 13 P3; RIFT-11 R-D4).
---
--- **Fast where it can be.** The tarball is 470 independent xz blocks, so a
--- multi-threaded `xz` decompresses it on every core: 38 s instead of 141 s
--- from disk, 72 s straight from GitHub (R-D4, GNU tar, 4 cores). Where no
--- `xz` is installed, `tar -xJ` does it on one thread.
---
--- **Verified against GitHub's own digest**, read from the REST API's
--- `.assets[].digest` for the exact asset name, falling back to the release
--- page `provision.parse_github_digest` reads (rate limit, 403/429). Neither
--- answering is a refusal (R-D1).
---
--- **The same version line as clangd/clangd.** clangd's tags are LLVM's
--- versions (`22.1.6`), so a pin, `:RiftUpdate` and `latest` all follow the
--- clangd/clangd tag, and only the delivery differs.
local log = require('rift.log')
local provision = require('rift.provision')
local run = require('rift.run')
local runtime = require('rift.provision.runtime')

local M = {}

M.REPO = 'llvm/llvm-project'

--- A cold download on a slow connection. Measured 5-12 minutes.
local STREAM_TIMEOUT_MS = 1800000

---@param tag string `22.1.6`
---@return string
function M.asset(tag)
  return string.format('LLVM-%s-Linux-ARM64.tar.xz', tag)
end

--- The directory every member sits under inside the tarball.
---@param tag string
---@return string
function M.top(tag)
  return string.format('LLVM-%s-Linux-ARM64', tag)
end

---@param tag string
---@return string? major `22`
function M.major(tag)
  return tag:match('^(%d+)%.')
end

--- The two members kept, by exact name: GNU tar and bsdtar both take a
--- directory member and extract what is under it, so no wildcard flag (whose
--- spelling differs between them) is needed.
---@param tag string
---@return string[]
function M.members(tag)
  return {
    M.top(tag) .. '/bin/clangd',
    string.format('%s/lib/clang/%s/include', M.top(tag), M.major(tag)),
  }
end

---@param tag string
---@return string
function M.url(tag)
  return string.format(
    'https://github.com/%s/releases/download/llvmorg-%s/%s',
    M.REPO,
    tag,
    M.asset(tag)
  )
end

--- The host directory a version lives in. Under `bin/linux-arm64/` whatever
--- the app image's platform: on an arm64 engine an amd64 container runs it
--- natively too (option D).
---@param tag string
---@return string
function M.dir(tag)
  return string.format('%s/bin/linux-arm64/versions/clangd/llvm/%s', run.cache_dir(), tag)
end

--- The sha256 the REST API records for `asset`, from its JSON answer.
---@param body string
---@param asset string
---@return string? hex
---@return string? err
function M.parse_api_digest(body, asset)
  local ok, decoded = pcall(vim.json.decode, body)
  if not ok or type(decoded) ~= 'table' or type(decoded.assets) ~= 'table' then
    return nil, 'the release API answered something that is not a release'
  end
  for _, a in ipairs(decoded.assets) do
    if a.name == asset then
      local hex = type(a.digest) == 'string' and a.digest:match('^sha256:(%x+)$')
      if hex and #hex == 64 then
        return hex:lower(), nil
      end
      return nil, string.format('the release API lists no sha256 for %s', asset)
    end
  end
  return nil, string.format('%s is not on the release', asset)
end

--- GitHub's sha256 for `tag`'s arm64 tarball: the REST API first, then the
--- release page. Refuses when neither gives one.
---@param tag string
---@return string? hex
---@return string? err
function M.digest(tag)
  local asset = M.asset(tag)
  local api = string.format('https://api.github.com/repos/%s/releases/tags/llvmorg-%s', M.REPO, tag)
  local body, aerr = provision.fetch(api)
  if body then
    local hex = M.parse_api_digest(body, asset)
    if hex then
      return hex, nil
    end
  end

  local page =
    string.format('https://github.com/%s/releases/expanded_assets/llvmorg-%s', M.REPO, tag)
  local html, ferr = provision.fetch(page)
  if not html then
    return nil, string.format('cannot verify %s: %s; %s', asset, tostring(aerr), ferr)
  end
  local hex, perr = provision.parse_github_digest(html, M.REPO, 'llvmorg-' .. tag, asset)
  if not hex then
    return nil, string.format('cannot verify %s: %s (%s)', asset, perr, page)
  end
  return hex, nil
end

--- The stream, as one `sh -c` so the three processes and the FIFO the hash
--- reads share one lifetime. Arguments are positional, never spliced into
--- the script: `$1` the URL, `$2` the staging directory, `$3` where the
--- digest is written, the members after them.
---@param tag string
---@param tmp string staging directory
---@param sumfile string
---@param tools { xz: boolean, sha: string[] } `sha` is the hash command
---  without its file argument
---@return string[]
function M.stream_argv(tag, tmp, sumfile, tools)
  local decompress = tools.xz and 'xz -dc -T0 | tar -x -f -' or 'tar -xJ -f -'
  local sha = table.concat(tools.sha, ' ')
  local script = table.concat({
    'set -eu',
    'url=$1; out=$2; sum=$3; shift 3',
    'fifo=$out/.stream.sha',
    'mkfifo "$fifo"',
    sha .. ' "$fifo" > "$sum" & hasher=$!',
    'curl -fsSL --retry 2 --speed-time 30 --speed-limit 1024 "$url" | tee "$fifo" | '
      .. decompress
      .. ' -C "$out" --strip-components=1 "$@"',
    'wait "$hasher"',
    'rm -f "$fifo"',
  }, '\n')
  local argv = { 'sh', '-c', script, 'rift-llvm-clangd', M.url(tag), tmp, sumfile }
  vim.list_extend(argv, M.members(tag))
  return argv
end

--- The hash command `stream_argv` pipes into, as `provision.verify` picks
--- it: perl's `shasum` or coreutils' `sha256sum`.
---@return string[]?
function M.sha_command()
  if vim.fn.executable('shasum') == 1 then
    return { 'shasum', '-a', '256' }
  end
  if vim.fn.executable('sha256sum') == 1 then
    return { 'sha256sum' }
  end
  return nil
end

--- Host tools the stream needs. `xz` is optional, so it is not listed.
---@return string[]
function M.host_tools()
  return { 'curl', 'tar' }
end

--- Stream `tag` into its version directory and return the directory.
---@param tag string
---@return string? dir
---@return string? err
local function install(tag)
  if not M.major(tag) then
    return nil, string.format('rift: %s is not an LLVM version', tag)
  end
  local sha = M.sha_command()
  if not sha then
    return nil, 'rift: neither shasum nor sha256sum is installed to check the LLVM download'
  end

  local want, derr = M.digest(tag)
  if not want then
    return nil, 'rift: ' .. derr
  end

  local dir = M.dir(tag)
  run.mkdir(vim.fs.dirname(dir))
  local tmp = provision.stage_version(dir)
  local sumfile = tmp .. '.sha256'

  log.progress(
    string.format(
      'rift: downloading clangd %s for linux/arm64 (LLVM release, 1.8 GB, once per version)…',
      tag
    )
  )
  local argv = M.stream_argv(tag, tmp, sumfile, { xz = vim.fn.executable('xz') == 1, sha = sha })
  local _, code, stderr = provision.exec(argv, { timeout = STREAM_TIMEOUT_MS })

  local line = vim.fn.filereadable(sumfile) == 1 and vim.fn.readfile(sumfile)[1] or ''
  local got = line:match('^(%x+)')
  vim.fn.delete(sumfile)

  local function discard(msg)
    vim.fn.delete(tmp, 'rf')
    return nil, msg
  end

  if code ~= 0 then
    local url = M.url(tag)
    return discard(
      string.format(
        'rift: downloading %s failed: %s',
        url,
        provision.unreachable(url, code, stderr) or vim.trim(stderr)
      )
    )
  end
  if not got or got:lower() ~= want then
    return discard(
      string.format(
        'rift: %s rejected: sha256 published %s, downloaded %s',
        M.asset(tag),
        want,
        got or 'nothing'
      )
    )
  end
  local include = string.format('%s/lib/clang/%s/include/stddef.h', tmp, M.major(tag))
  if not vim.uv.fs_stat(tmp .. '/bin/clangd') or not vim.uv.fs_stat(include) then
    return discard(string.format('rift: %s did not contain clangd and its headers', M.asset(tag)))
  end

  vim.uv.fs_chmod(tmp .. '/bin/clangd', 493) -- 0755
  local ok, merr = provision.commit_version(tmp, dir, 'bin/clangd')
  if not ok then
    return nil, 'rift: ' .. merr
  end
  log.debug(string.format('rift: installed LLVM clangd %s at %s', tag, dir))
  return dir, nil
end

--- Make sure LLVM's arm64 clangd `tag` is in the cache and return its host
--- directory (`bin/clangd`, `lib/clang/<major>/include`). Hot path: one stat.
---@param tag string
---@param opts { dry_run: boolean? }?
---@return string? dir
---@return string? err
function M.ensure_version(tag, opts)
  local dir = M.dir(tag)
  if vim.uv.fs_stat(dir .. '/bin/clangd') then
    return dir, nil
  end
  if opts and opts.dry_run then
    return nil, provision.not_installed('clangd ' .. tag .. ' for linux/arm64')
  end
  return require('rift.async').exclusive('llvm_clangd\0' .. dir, function()
    if vim.uv.fs_stat(dir .. '/bin/clangd') then
      return dir, nil
    end
    return install(tag)
  end)
end

--- As a delivery kind (P4): what `clangd.provision_for` hands
--- `provision.ensure` on an arm64 engine, in place of the zip's
--- `release_dir`. `repo` is the version line (`latest`, `:RiftUpdate`),
--- which is clangd/clangd's; the download itself is LLVM's.
M.DESCRIPTOR = { kind = 'llvm_clangd', repo = 'clangd/clangd', bin = 'clangd' }

--- Where the container sees this clangd and rift's runtime. Mounts of their
--- own, beside `/opt/rift`: for an amd64 image that one is `bin/linux-amd64`,
--- and these two are arm64 whatever the image is.
M.MOUNT = '/opt/rift-llvm'
M.RT_MOUNT = runtime.MOUNT

--- The shared link `latest` runs from: `bin/linux-arm64/clangd-llvm`.
---@return string
function M.link()
  return run.cache_dir() .. '/bin/linux-arm64/clangd-llvm'
end

--- The tag the shared link points at, without asking the network.
---@return string?
local function linked_tag()
  local target = vim.uv.fs_realpath(M.link())
  if target and vim.uv.fs_stat(target .. '/bin/clangd') then
    return vim.fs.basename(target)
  end
  return nil
end

--- Point the shared link at `tag`.
---@param tag string
---@return boolean ok
---@return string? err
local function link_to(tag)
  return provision.link(M.link(), 'versions/clangd/llvm/' .. tag)
end

--- How the container starts this clangd: through the runtime's loader, so
--- the image's own C library never matters to it (P4).
---
--- `--library-path` rather than `LD_LIBRARY_PATH`: it applies to clangd
--- alone, not to the compiler `--query-driver` runs. `--resource-dir`
--- because clangd looks for its builtin headers beside the running program,
--- which is now the loader. `--query-driver=/**` because on an amd64 image
--- the image's compiler is what tells clangd its target is x86_64, and the
--- glob matches whatever compiler the database names; it runs inside the
--- throwaway container, as the build does (RIFT-11 R-CI, 2026-12-22: 0
--- errors in A and D only with both flags).
---@param tag string
---@param dir string host version directory
---@param rt string host runtime directory
---@return { container_bin: string, args: string[], mounts: table[] }
function M.launch(tag, dir, rt)
  return {
    container_bin = M.RT_MOUNT .. '/' .. runtime.loader('arm64'),
    args = {
      '--library-path',
      M.RT_MOUNT,
      M.MOUNT .. '/bin/clangd',
      string.format('--resource-dir=%s/lib/clang/%s', M.MOUNT, M.major(tag)),
      '--query-driver=/**',
    },
    mounts = {
      { source = dir, dst = M.MOUNT, readonly = true },
      { source = rt, dst = M.RT_MOUNT, readonly = true },
    },
  }
end

--- The delivery kind's entry. Returns the host binary, and as `extra` the
--- launcher `provision.ensure` passes on: the in-container entrypoint (the
--- loader), the arguments before clangd's own, and the two mounts.
---@param ctx rift.provision.Ctx
---@return string? host_bin
---@return string? err
---@return table? extra
function M.ensure(ctx)
  local tag = ctx.version ~= 'latest' and ctx.version or linked_tag()
  if not tag then
    if ctx.dry_run then
      return nil, provision.not_installed('clangd for linux/arm64')
    end
    local terr
    tag, terr = provision.github_latest(ctx.descriptor.repo, ctx.downloads)
    if not tag then
      return nil, 'rift: cannot resolve the latest clangd release: ' .. terr
    end
  end

  local dir, err = M.ensure_version(tag, { dry_run = ctx.dry_run })
  if not dir then
    return nil, err
  end
  if ctx.version == 'latest' and linked_tag() ~= tag then
    local ok, lerr = link_to(tag)
    if not ok then
      return nil, 'rift: ' .. lerr
    end
  end

  local rt, rerr = runtime.ensure(ctx.cfg, ctx.root, { dry_run = ctx.dry_run, arch = 'arm64' })
  if not rt then
    return nil, rerr
  end

  return dir .. '/bin/clangd', nil, M.launch(tag, dir, rt)
end

--- Move the shared link to the newest clangd release, for `:RiftUpdate`.
---@param ctx rift.provision.Ctx
---@return rift.provision.Update?
---@return string? err
function M.update(ctx)
  local tag, terr = provision.github_latest(ctx.descriptor.repo, ctx.downloads, { force = true })
  if not tag then
    return nil, 'rift: cannot resolve the latest clangd release: ' .. terr
  end
  return provision.updated(M.link(), M.dir(tag), tag, function()
    local dir, err = M.ensure_version(tag)
    if not dir then
      return nil, err
    end
    local ok, lerr = link_to(tag)
    if not ok then
      return nil, 'rift: ' .. lerr
    end
    return dir, nil
  end)
end

return M
