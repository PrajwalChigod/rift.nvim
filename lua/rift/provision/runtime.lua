--- rift's own arm64 glibc runtime: a loader and five libraries that let a
--- dynamically linked arm64 program run in any container on an arm64
--- engine, whatever the image's architecture or C library (RIFT-11, P2).
---
--- LLVM's arm64 clangd links the system's libstdc++, libgcc_s and zlib and
--- needs glibc 2.32 or newer. An amd64 image has no arm64 libraries at all,
--- a musl image has no glibc, and Debian bullseye's glibc is too old (native
--- clangd page, sections 6.2 and 16). Started through this runtime's loader
--- (`ld-linux-aarch64.so.1 --library-path <rt> <program>`, P4), the program
--- takes nothing from the image but the compiler and headers it reads.
---
--- **Where it comes from** (decision 2 of 2026-11-15): copied out of a
--- digest-pinned arm64 `debian:bookworm-slim` by a one-shot builder
--- container. Docker verifies the pulled image against the digest, so rift
--- needs no download or checksum code of its own. One runtime per pin, not
--- per project: `<cache>/bin/linux-arm64/rt/<digest prefix>/`, filled once
--- (a ~28 MB pull) and then found with a single stat.
---
--- Contents checked 2026-12-16 (RIFT-11, R-D2): all six files are in the
--- pinned image's `/usr/lib/aarch64-linux-gnu`, 4.9 MB, offering up to
--- GLIBC_2.36, GLIBCXX_3.4.30 and CXXABI_1.3.13 -- enough for LLVM 22's
--- clangd. A future LLVM built with GCC 13 would need GLIBCXX_3.4.31; the
--- way out is a newer pin (`trixie-slim`), which is a new directory here.
local async = require('rift.async')
local docker = require('rift.docker')
local log = require('rift.log')
local provision = require('rift.provision')
local run = require('rift.run')

local M = {}

--- The image the files are copied from, pinned to its arm64 manifest so
--- `docker run --platform linux/arm64` pulls exactly these bytes.
M.IMAGE = 'debian:bookworm-slim'
M.DIGEST = 'sha256:2c7d65beae867ab7d97e2dac88cd42dc17224fe1bc8e763c350bc2ce34962a1f'
M.PLATFORM = 'linux/arm64'

--- Where the files are in that image. `/lib` is a symlink to `usr/lib`.
M.LIBDIR = '/usr/lib/aarch64-linux-gnu'

--- The program interpreter LLVM's arm64 build names (`readelf -l`).
M.LOADER = 'ld-linux-aarch64.so.1'

--- The loader first: it is the marker a complete runtime has.
M.FILES = {
  M.LOADER,
  'libc.so.6',
  'libm.so.6',
  'libstdc++.so.6',
  'libgcc_s.so.1',
  'libz.so.1',
}

--- Copying 4.9 MB out of an image is quick; the bound is for the first
--- pull of ~28 MB on a slow network.
local BUILD_TIMEOUT_MS = 300000

--- The pinned reference docker pulls.
---@return string
function M.reference()
  return M.IMAGE .. '@' .. M.DIGEST
end

--- The host directory this pin's runtime lives in. Under `bin/linux-arm64/`
--- whatever the app image's platform: an amd64 container on an arm64 engine
--- mounts its own `/opt/rift` from `bin/linux-amd64/`, and gets this one as
--- a second mount (P4).
---@return string
function M.dir()
  local prefix = M.DIGEST:match('^sha256:(%x+)$'):sub(1, 12)
  return string.format('%s/bin/linux-arm64/rt/%s', run.cache_dir(), prefix)
end

--- The builder's argv: `cp -L` every file, following the image's symlinks
--- (`libstdc++.so.6 -> .6.0.30`), into the staging directory at `/out`.
--- Runs as the developer, like every builder, so the files are theirs.
---@param cfg table
---@param root string host project path, for the container's labels
---@param out string host staging directory
---@return string[]
function M.builder_argv(cfg, root, out)
  local args = { '-L' }
  for _, file in ipairs(M.FILES) do
    args[#args + 1] = M.LIBDIR .. '/' .. file
  end
  args[#args + 1] = '/out/'

  return run.builder_argv(cfg, {
    image = M.reference(),
    platform = M.PLATFORM,
    project = root,
    name = run.name(root, 'build-runtime'),
    kind = 'build',
    entrypoint = 'cp',
    args = args,
    mounts = { { source = out, destination = '/out' } },
  })
end

--- Which of `M.FILES` are missing from `dir`.
---@param dir string
---@return string[]
local function missing(dir)
  local gone = {}
  for _, file in ipairs(M.FILES) do
    if not vim.uv.fs_stat(dir .. '/' .. file) then
      gone[#gone + 1] = file
    end
  end
  return gone
end

--- Copy the runtime into place.
---@param cfg table
---@param root string
---@param dir string
---@return string? dir
---@return string? err
local function build(cfg, root, dir)
  local tmp = provision.stage_version(dir)
  log.progress(string.format("rift: preparing rift's arm64 runtime from %s (once)…", M.IMAGE))

  local argv = M.builder_argv(cfg, root, tmp)
  local _, code, stderr = docker.exec(argv, { timeout = BUILD_TIMEOUT_MS })
  if code ~= 0 then
    vim.fn.delete(tmp, 'rf')
    return nil,
      string.format(
        "rift: copying rift's arm64 runtime out of %s failed: %s",
        M.reference(),
        vim.trim(stderr)
      )
  end

  local gone = missing(tmp)
  if #gone > 0 then
    vim.fn.delete(tmp, 'rf')
    return nil,
      string.format(
        "rift: %s has no %s, which rift's arm64 runtime needs",
        M.reference(),
        table.concat(gone, ', ')
      )
  end

  -- Read-only for everyone, executable for the loader: a program the
  -- container runs, and nothing should write into it.
  for _, file in ipairs(M.FILES) do
    vim.uv.fs_chmod(tmp .. '/' .. file, file == M.LOADER and 365 or 292) -- 0555 / 0444
  end

  local ok, err = provision.commit_version(tmp, dir, M.LOADER)
  if not ok then
    return nil, 'rift: ' .. err
  end
  log.debug('rift: arm64 runtime ready at ' .. dir)
  return dir, nil
end

--- Make sure this pin's runtime is in the cache and return its host
--- directory. Hot path: one stat.
---@param cfg table
---@param root string host project path, for the builder's labels
---@param opts { dry_run: boolean? }?
---@return string? dir
---@return string? err
function M.ensure(cfg, root, opts)
  local dir = M.dir()
  if vim.uv.fs_stat(dir .. '/' .. M.LOADER) then
    return dir, nil
  end
  if opts and opts.dry_run then
    return nil, provision.not_installed("rift's arm64 runtime")
  end

  return async.exclusive('runtime\0' .. dir, function()
    -- Another task may have finished it while this one waited.
    if vim.uv.fs_stat(dir .. '/' .. M.LOADER) then
      return dir, nil
    end
    return build(cfg, root, dir)
  end)
end

return M
