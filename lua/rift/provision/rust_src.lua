--- std's source for rust-analyzer: the `rust-src` component of the image's
--- own toolchain, downloaded once per toolchain into the host cache.
---
--- Not a delivery kind -- no adapter names it in `provision.kind` -- but a
--- toolchain component delivered beside the servers, composed of the same
--- verified-download steps.
---
--- Why rift delivers it at all: rust-analyzer needs std's source to resolve
--- anything in std, and when the sysroot has none it runs `rustup component
--- add rust-src` itself. The `rust:*-slim` images ship without it, and a
--- tooling container is thrown away with Neovim, so that was a 9 MB download
--- and a 78 MB unpack on **every start** -- ~2.5 s of the first workspace
--- load on the axum template (2026-11-05), a std that never resolves
--- offline or behind a proxy, and a write into the throwaway container's
--- layer that nothing ever kept.
---
--- Layout: `<cache>/rust-src/<release>-<commit>/`, the tarball unpacked with
--- its top directory stripped, so the source is at
--- `rust-src/lib/rustlib/src/rust/library`. Shared by every project on the
--- toolchain, like the server binaries, so `:RiftCleanup` removes it only
--- once no other project uses it (`usage.release`).
local async = require('rift.async')
local log = require('rift.log')
local provision = require('rift.provision')
local run = require('rift.run')

local M = {}

--- Where the source is mounted inside the tooling container, read-only.
--- rift's own path rather than the image's sysroot: a mount under the
--- sysroot would make docker create the mount point there, and the sysroot
--- may be on a volume the app container owns.
M.MOUNT = '/opt/rift-rust-src'

--- What `RUST_SRC_PATH` names: the directory holding `core`, `alloc`, `std`.
M.SRC_PATH = M.MOUNT .. '/library'

local DIST = 'https://static.rust-lang.org/dist'

--- The part of an install under the version directory that is mounted.
local SOURCE = 'rust-src/lib/rustlib/src/rust'

--- What a complete install has; `commit_version` keys on it.
local MARKER = SOURCE .. '/library/core/Cargo.toml'

---@class rift.RustToolchain
---@field release string `1.98.1`, `1.100.0-nightly`, `1.99.0-beta.3`
---@field commit string full commit hash, from `rustc -vV`
---@field date string? commit date, `YYYY-MM-DD`

--- The directory a toolchain's source is installed at.
---@param toolchain rift.RustToolchain
---@return string
function M.dir(toolchain)
  return string.format(
    '%s/rust-src/%s-%s',
    run.cache_dir(),
    toolchain.release,
    toolchain.commit:sub(1, 9)
  )
end

--- The host directory to mount at `MOUNT`, when the source is installed.
---@param toolchain rift.RustToolchain
---@return string?
function M.installed(toolchain)
  local dir = M.dir(toolchain)
  if vim.uv.fs_stat(dir .. '/' .. MARKER) then
    return dir .. '/' .. SOURCE
  end
  return nil
end

--- `date` plus `days`, as `YYYY-MM-DD`.
---@param date string
---@param days integer
---@return string?
local function shift(date, days)
  local y, m, d = date:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)$')
  if not y then
    return nil
  end
  -- Noon, so a daylight-saving change cannot move the result a day.
  local t =
    os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d) + days, hour = 12 })
  return os.date('%Y-%m-%d', t) --[[@as string]]
end

--- The tarballs that may hold `toolchain`'s source, most likely first.
---
--- A stable release is published under its version. A nightly or beta is
--- published under the date it was built, usually the day after its
--- commit, and under its channel's name rather than its version -- so
--- those are guesses, and `install` takes only the one whose commit
--- matches.
---@param toolchain rift.RustToolchain
---@return string[] urls
function M.candidates(toolchain)
  local release = toolchain.release
  if release:match('^%d+%.%d+%.%d+$') then
    return { string.format('%s/rust-src-%s.tar.gz', DIST, release) }
  end

  local channel = release:match('%-(nightly)$') or release:match('%-(beta)')
  if not channel or not toolchain.date then
    return {}
  end
  local urls = {}
  for _, days in ipairs({ 1, 0 }) do
    local date = shift(toolchain.date, days)
    if date then
      urls[#urls + 1] = string.format('%s/%s/rust-src-%s.tar.gz', DIST, date, channel)
    end
  end
  return urls
end

--- The commit an unpacked tarball was built from.
---@param dir string
---@return string?
local function built_from(dir)
  local fd = io.open(dir .. '/git-commit-hash', 'r')
  if not fd then
    return nil
  end
  local hash = vim.trim(fd:read('*a') or '')
  fd:close()
  return hash ~= '' and hash or nil
end

--- Download, check and unpack one candidate. `nil, err` for a candidate
--- that is not this toolchain's, or that failed.
---@param toolchain rift.RustToolchain
---@param url string
---@return boolean ok
---@return string? err
local function install(toolchain, url)
  local body, ferr = provision.fetch(url .. '.sha256')
  local hex = body and body:match('^%s*(%x+)')
  if not hex or #hex ~= 64 then
    return false, ferr or ('no checksum published for ' .. url)
  end

  local downloads = run.cache_dir() .. '/downloads'
  local archive = provision.download_path(downloads, vim.fs.basename(url))
  local ok, derr = provision.download(url, archive, { checksum = { sha256 = hex } })
  if not ok then
    return false, derr
  end

  local dir = M.dir(toolchain)
  run.mkdir(vim.fs.dirname(dir))
  local tmp = provision.stage_version(dir)
  local xok, xerr = provision.extract(archive, tmp, 1)
  vim.fn.delete(archive)
  if not xok then
    vim.fn.delete(tmp, 'rf')
    return false, xerr
  end

  -- The checksum says the file is the one published; this says it is the
  -- source of the compiler in the image. A nightly guessed from a date can
  -- be the next day's, and a mismatched std resolves to the wrong code.
  local commit = built_from(tmp)
  if commit ~= toolchain.commit then
    vim.fn.delete(tmp, 'rf')
    return false,
      string.format(
        '%s is built from %s, not %s',
        url,
        tostring(commit),
        toolchain.commit:sub(1, 9)
      )
  end
  if not vim.uv.fs_stat(tmp .. '/' .. MARKER) then
    vim.fn.delete(tmp, 'rf')
    return false, url .. ' did not contain std'
  end

  return provision.commit_version(tmp, dir, MARKER)
end

--- std's source for `toolchain`, downloading it on first use: the host
--- directory to mount at `MOUNT`.
---
--- Two attaches -- or two projects on one toolchain -- download it once
--- (`async.exclusive`); two Neovims each stage their own copy, and the
--- second keeps the first's.
---@param toolchain rift.RustToolchain
---@return string? host_dir
---@return string? err
function M.ensure(toolchain)
  local have = M.installed(toolchain)
  if have then
    return have, nil
  end

  local urls = M.candidates(toolchain)
  if #urls == 0 then
    return nil, string.format('no published rust-src for Rust %s', toolchain.release)
  end

  local errs = {}
  async.exclusive('rust-src\0' .. M.dir(toolchain), function()
    if M.installed(toolchain) then
      return
    end
    log.progress(
      string.format(
        'rift: downloading std source for Rust %s (once per toolchain)…',
        toolchain.release
      )
    )
    for _, url in ipairs(urls) do
      local ok, err = install(toolchain, url)
      if ok then
        log.debug(
          string.format('rift: installed rust-src %s at %s', toolchain.release, M.dir(toolchain))
        )
        return
      end
      errs[#errs + 1] = err
    end
  end)

  have = M.installed(toolchain)
  if have then
    return have, nil
  end
  return nil, table.concat(errs, '; ')
end

return M
