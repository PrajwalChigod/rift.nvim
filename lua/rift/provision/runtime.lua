--- rift's own glibc runtime: a loader and the libraries that let a
--- dynamically linked glibc program run in any container, whatever the
--- image's C library: LLVM's arm64 clangd on an arm64 engine (RIFT-11, P2),
--- and rift's glibc Node in a musl image without libstdc++ (RIFT-52).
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

--- The image the files are copied from, pinned to its multi-architecture
--- index: `docker run --platform linux/<arch>` then pulls the manifest that
--- index names for the architecture, so every byte is still content
--- addressed. The arm64 manifest under it (`sha256:2c7d65be…62a1f`) is the
--- one R-D2 checked.
M.IMAGE = 'debian:bookworm-slim'
M.DIGEST = 'sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e'

--- Per architecture: where the files are in that image (`/lib` is a symlink
--- to `usr/lib`) and the program interpreter its binaries name.
M.ARCH = {
  arm64 = { libdir = '/usr/lib/aarch64-linux-gnu', loader = 'ld-linux-aarch64.so.1' },
  amd64 = { libdir = '/usr/lib/x86_64-linux-gnu', loader = 'ld-linux-x86-64.so.2' },
}

--- What clangd (RIFT-11) and Node (RIFT-52) need, beside the loader:
--- `libz` is clangd's, `libdl` and `libpthread` (stubs in glibc 2.34+) are
--- named by Node's `NEEDED` list.
M.LIBS = {
  'libc.so.6',
  'libm.so.6',
  'libstdc++.so.6',
  'libgcc_s.so.1',
  'libz.so.1',
  'libdl.so.2',
  'libpthread.so.0',
}

--- Where the container sees the runtime, read-only.
M.MOUNT = '/opt/rift-rt'

--- The two files rift writes beside the libraries for Node (RIFT-52), and
--- the marker a complete runtime has: written last.
---
--- `node` is the entrypoint: rift's glibc Node started through the loader.
--- `execpath.js`, preloaded with `--require`, points `process.execPath` at
--- that wrapper, because through the loader `process.execPath` is the loader
--- itself and `child_process.fork` (ts_ls starting tsserver) would run the
--- loader with a script for a program (R-52: exit 127). `fork` passes
--- `execArgv` on, so every child does the same.
M.NODE = 'node'
M.EXECPATH = 'execpath.js'
M.MARKER = M.EXECPATH

--- The glibc Node every runtime wrapper runs: `node-gnu` at the root of the
--- image's own `/opt/rift` (`provision/node.lua`).
local NODE_GNU = '/opt/rift/node-gnu'

---@param arch string `amd64` or `arm64`
---@return string
function M.loader(arch)
  return M.ARCH[arch].loader
end

--- Everything copied out of the image for `arch`, the loader first.
---@param arch string
---@return string[]
function M.files(arch)
  return vim.list_extend({ M.loader(arch) }, M.LIBS)
end

--- Copying 4.9 MB out of an image is quick; the bound is for the first
--- pull of ~28 MB on a slow network.
local BUILD_TIMEOUT_MS = 300000

--- The pinned reference docker pulls.
---@return string
function M.reference()
  return M.IMAGE .. '@' .. M.DIGEST
end

--- The host directory this pin's runtime for `arch` lives in. For clangd it
--- is always arm64's, whatever the image: an amd64 container on an arm64
--- engine mounts its own `/opt/rift` from `bin/linux-amd64/` and this one as
--- a second mount (RIFT-11 P4). For Node it is the image's own architecture.
---@param arch string? default `arm64`
---@return string
function M.dir(arch)
  local prefix = M.DIGEST:match('^sha256:(%x+)$'):sub(1, 12)
  return string.format('%s/bin/linux-%s/rt/%s', run.cache_dir(), arch or 'arm64', prefix)
end

--- The builder's argv: `cp -L` every file, following the image's symlinks
--- (`libstdc++.so.6 -> .6.0.30`), into the staging directory at `/out`.
--- Runs as the developer, like every builder, so the files are theirs.
---@param cfg table
---@param root string host project path, for the container's labels
---@param out string host staging directory
---@param arch string? default `arm64`
---@return string[]
function M.builder_argv(cfg, root, out, arch)
  arch = arch or 'arm64'
  local args = { '-L' }
  for _, file in ipairs(M.files(arch)) do
    args[#args + 1] = M.ARCH[arch].libdir .. '/' .. file
  end
  args[#args + 1] = '/out/'

  return run.builder_argv(cfg, {
    image = M.reference(),
    platform = 'linux/' .. arch,
    project = root,
    name = run.name(root, 'build-runtime'),
    kind = 'build',
    entrypoint = 'cp',
    args = args,
    mounts = { { source = out, destination = '/out' } },
  })
end

--- Which of `arch`'s files are missing from `dir`.
---@param dir string
---@param arch string
---@return string[]
local function missing(dir, arch)
  local gone = {}
  for _, file in ipairs(M.files(arch)) do
    if not vim.uv.fs_stat(dir .. '/' .. file) then
      gone[#gone + 1] = file
    end
  end
  return gone
end

--- The Node wrapper for `arch`: rift's glibc Node through the loader.
---@param arch string
---@return string[]
function M.node_wrapper(arch)
  return {
    '#!/bin/sh',
    string.format(
      'exec %s/%s --library-path %s %s "$@"',
      M.MOUNT,
      M.loader(arch),
      M.MOUNT,
      NODE_GNU
    ),
  }
end

--- Copy the runtime into place.
---@param cfg table
---@param root string
---@param dir string
---@param arch string
---@return string? dir
---@return string? err
local function build(cfg, root, dir, arch)
  local tmp = provision.stage_version(dir)
  log.progress(string.format("rift: preparing rift's %s runtime from %s (once)…", arch, M.IMAGE))

  local argv = M.builder_argv(cfg, root, tmp, arch)
  local _, code, stderr = docker.exec(argv, { timeout = BUILD_TIMEOUT_MS })
  if code ~= 0 then
    vim.fn.delete(tmp, 'rf')
    return nil,
      string.format(
        "rift: copying rift's %s runtime out of %s failed: %s",
        arch,
        M.reference(),
        vim.trim(stderr)
      )
  end

  local gone = missing(tmp, arch)
  if #gone > 0 then
    vim.fn.delete(tmp, 'rf')
    return nil,
      string.format(
        "rift: %s has no %s, which rift's %s runtime needs",
        M.reference(),
        table.concat(gone, ', '),
        arch
      )
  end

  -- Read-only for everyone, executable for the loader: a program the
  -- container runs, and nothing should write into it.
  for _, file in ipairs(M.files(arch)) do
    vim.uv.fs_chmod(tmp .. '/' .. file, file == M.loader(arch) and 365 or 292) -- 0555 / 0444
  end
  vim.fn.writefile(M.node_wrapper(arch), tmp .. '/' .. M.NODE)
  vim.uv.fs_chmod(tmp .. '/' .. M.NODE, 365) -- 0555
  vim.fn.writefile(
    { string.format("process.execPath = '%s/%s';", M.MOUNT, M.NODE) },
    tmp .. '/' .. M.EXECPATH
  )
  vim.uv.fs_chmod(tmp .. '/' .. M.EXECPATH, 292) -- 0444

  local ok, err = provision.commit_version(tmp, dir, M.MARKER)
  if not ok then
    return nil, 'rift: ' .. err
  end
  log.debug(string.format('rift: %s runtime ready at %s', arch, dir))
  return dir, nil
end

--- Make sure this pin's runtime for `opts.arch` (default arm64) is in the
--- cache and return its host directory. Hot path: one stat.
---@param cfg table
---@param root string host project path, for the builder's labels
---@param opts { dry_run: boolean?, arch: string? }?
---@return string? dir
---@return string? err
function M.ensure(cfg, root, opts)
  opts = opts or {}
  local arch = opts.arch or 'arm64'
  if not M.ARCH[arch] then
    return nil, string.format('rift: no runtime for %s', tostring(arch))
  end
  local dir = M.dir(arch)
  if vim.uv.fs_stat(dir .. '/' .. M.MARKER) then
    return dir, nil
  end
  if opts.dry_run then
    return nil, provision.not_installed(string.format("rift's %s runtime", arch))
  end

  return async.exclusive('runtime\0' .. dir, function()
    -- Another task may have finished it while this one waited.
    if vim.uv.fs_stat(dir .. '/' .. M.MARKER) then
      return dir, nil
    end
    return build(cfg, root, dir, arch)
  end)
end

return M
