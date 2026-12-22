--- Rust.
---
--- rust-analyzer resolves the crate graph through `cargo` on the image's
--- `PATH`, so there is no path list to assemble and nothing for rift to tell
--- it about dependencies, and the preflight in `lsp.lua` is what refuses an
--- image without `cargo` -- it knows which server wanted it and why.
---
--- What this module does own: the **build directory**, and **std's
--- source** (both below). The second is the one thing it asks the image:
--- which toolchain `rustc` is, and whether it already has its source. Asked
--- once per container and toolchain file, then saved (`run.remember`), so a
--- later Neovim asks nothing.
local async = require('rift.async')
local languages = require('rift.languages')
local log = require('rift.log')
local provision = require('rift.provision')
local run = require('rift.run')
local rust_src = require('rift.provision.rust_src')
local volume = require('rift.volume')

local M = {}

M.name = 'rust'

--- Where rift's build directory is mounted inside the tooling container.
--- Deliberately not under `/opt/rift`, which is the read-only binary mount.
M.TARGET_DIR = '/opt/rift-target'

--- Whose build directory the server writes into.
---
--- rust-analyzer is not a passive reader: it runs `cargo check` for
--- diagnostics and builds proc macros and build scripts, all of which write
--- to the cargo target directory. Left alone that is `<project>/target`,
--- which under path parity is the developer's own -- so a `cargo build` on
--- the host and rift's container would overwrite each other's `debug/`
--- artifacts, each forcing the other to rebuild from scratch, and the
--- container's files would land under whatever uid the app runs as.
---
--- So rift points cargo at a directory in its **host cache** instead, keyed
--- by project and platform. That keeps the governing constraint intact --
--- nothing rift does lands in the project -- and the artifacts outlive both
--- the tooling container and a `docker compose down -v` that would wipe the
--- app container's own target directory.
---
--- An explicit `CARGO_TARGET_DIR` in the app's environment wins: the
--- developer already decided where their builds go, and rift clones their
--- runtime rather than arguing with it.
---@param app table from `container.inspect`
---@param root string host project path
---@return string? host_dir nil when the app's env already names one
local function target_dir(app, root)
  local configured = languages.env(app, 'CARGO_TARGET_DIR')
  if configured and configured ~= '' then
    return nil
  end

  -- Scoped by platform as well as project: an amd64 image under Rosetta and
  -- a native arm64 one produce artifacts for different targets, and sharing
  -- one directory between them would make every switch a full rebuild.
  return provision.project_dir('target', root, (app.platform or 'unknown'):gsub('/', '-'))
end

--- cargo's build folder on a Docker volume once one is ready (RIFT-63):
--- `/opt/rift-target` is the volume, and cargo builds in the `target/`
--- folder rift made in it, owned by the app's user. The host folder it
--- replaces is a duplicate from then on, and goes.
---@param cfg table
---@param app table
---@param root string
---@return table? env, info and mounts, nil to use the host folder
local function target_volume(cfg, app, root)
  local configured = languages.env(app, 'CARGO_TARGET_DIR')
  if configured and configured ~= '' then
    return nil
  end
  local name = volume.rust_target(cfg, app, root)
  if not name then
    return nil
  end
  local host = provision.project_path('target', root, (app.platform or 'unknown'):gsub('/', '-'))
  if vim.fn.isdirectory(host) == 1 then
    vim.fn.delete(host, 'rf')
  end
  return {
    dir = M.TARGET_DIR .. '/target',
    mounts = { { volume = name, dst = M.TARGET_DIR } },
  }
end

--- The files rustup reads to pick a project's toolchain. Which `rustc`
--- answers depends on them, so the saved answer is keyed on their content.
local TOOLCHAIN_FILES = { 'rust-toolchain.toml', 'rust-toolchain' }

--- The toolchain file rustup reads in `root`, and its content. Only the
--- project root is read; rustup also looks in its parents.
---@param root string
---@return string? name
---@return string? body
local function toolchain_file(root)
  for _, name in ipairs(TOOLCHAIN_FILES) do
    local fd = io.open(root .. '/' .. name, 'r')
    if fd then
      local body = fd:read('*a') or ''
      fd:close()
      return name, body
    end
  end
  return nil, nil
end

--- A key for the saved toolchain answer: the toolchain file's content, or
--- `none`. A toolchain file in a parent directory that changes is missed
--- until the container is recreated.
---@param root string
---@return string
local function toolchain_key(root)
  local name, body = toolchain_file(root)
  if not name then
    return 'rust-src:none'
  end
  return 'rust-src:' .. vim.fn.sha256(name .. '\0' .. body):sub(1, 16)
end

--- What rustup says when the toolchain a project names is not installed and
--- it may not install it: `error: toolchain '1.98.0-aarch64-unknown-linux-gnu'
--- is not installed`.
local NOT_INSTALLED = "toolchain '([^']+)' is not installed"

--- `rustc -vV` as a toolchain, or nil when it is not one rift can match a
--- source to: a distro build that reports `commit-hash: unknown`, say.
---@param stdout string
---@return rift.RustToolchain?
function M.parse_version(stdout)
  local fields = {}
  for line in stdout:gmatch('[^\n]+') do
    local k, v = line:match('^([%w%-]+):%s*(.-)%s*$')
    if k then
      fields[k] = v
    end
  end
  local release, commit = fields['release'], fields['commit-hash']
  if not release or not commit or not commit:match('^%x+$') or #commit < 40 then
    return nil
  end
  return { release = release, commit = commit, date = fields['commit-date'] }
end

--- What `rustc` is and whether its sysroot has std's source.
---
--- Two questions to `rustc` at once (`-vV` has the version, `--print
--- sysroot` the path; it will not print both), then one to the sysroot: a
--- probe whose entrypoint is a source file docker answers 126 for when the
--- file is there (not executable) and 127 when it is not, without anything
--- in the image running.
---
--- With rustup's auto-install off, as rust-analyzer runs cargo. Otherwise a
--- toolchain file naming a toolchain the image lacks has rustup install it
--- into the throwaway probe (14-48 s): the probe times out, and the attach
--- waits for it. Off, rustup says at once that it is not installed, which
--- is the answer -- rust-analyzer will not get further either.
---@param cfg table
---@param app table
---@param root string
---@return string? answer `image`, `rift\t<release>\t<commit>\t<date>`, or
---  `missing\t<toolchain>`; nil when the image could not be asked or rift
---  cannot help
local function ask_toolchain(cfg, app, root)
  local opts = { env = { RUSTUP_AUTO_INSTALL = '0' } }
  local version, sysroot = unpack(async.join({
    function()
      return { run.probe(cfg, app, root, 'rustc', { '-vV' }, opts) }
    end,
    function()
      return { run.probe(cfg, app, root, 'rustc', { '--print', 'sysroot' }, opts) }
    end,
  }))
  version, sysroot = version[1], sysroot[1]

  local vout, verr, vcode = version[1], version[2], version[3]
  local sout = sysroot[1]
  -- rustup exits 1 here, so the probe's error is its stderr.
  local missing = not vout and run.answered(vcode) and tostring(verr):match(NOT_INSTALLED)
  if missing then
    log.debug(string.format('rift: rustc in %s: toolchain %s is not installed', app.image, missing))
    return 'missing\t' .. missing
  end
  if not vout or not sout then
    log.debug(
      string.format(
        'rift: rustc in %s did not answer (%s): %s',
        app.image,
        tostring(vcode),
        tostring(verr)
      )
    )
    return nil
  end

  local toolchain = M.parse_version(vout)
  sout = vim.trim(sout)
  if not toolchain or sout == '' then
    log.debug('rift: rustc -vV gave no toolchain rift can match a source to: ' .. vim.trim(vout))
    return nil
  end

  local probe_file = sout .. '/lib/rustlib/src/rust/library/core/Cargo.toml'
  local _, _, code = run.probe(
    cfg,
    app,
    root,
    probe_file,
    {},
    { name = run.name(root, 'probe-rust-src') }
  )
  if code == 126 then
    return 'image'
  end
  if code ~= 127 then
    -- Docker could not answer; ask again next time rather than guess.
    return nil
  end
  return table.concat({ 'rift', toolchain.release, toolchain.commit, toolchain.date or '' }, '\t')
end

--- Where rust-analyzer's std source comes from, as `info` fields:
--- `std_source` (`image`, `rift`, `app_env`, or nil when unknown) and, for
--- `rift`, the `toolchain` to fetch it for. When the project's toolchain
--- file names a toolchain the image does not have, there is no source to
--- find, and `toolchain_missing` names it instead.
---@param cfg table
---@param app table
---@param root string
---@return table
local function std_source(cfg, app, root)
  local configured = languages.env(app, 'RUST_SRC_PATH')
  if configured and configured ~= '' then
    -- The developer pointed rust-analyzer at a source already.
    return { std_source = 'app_env' }
  end

  local key = toolchain_key(root)
  local answer = run.recall(root, app, key)
  if not answer then
    answer = ask_toolchain(cfg, app, root)
    if answer then
      run.remember(root, app, key, answer)
    end
  end

  if answer == 'image' then
    return { std_source = 'image' }
  end
  local missing = (answer or ''):match('^missing\t(.+)$')
  if missing then
    return { toolchain_missing = missing }
  end
  local release, commit, date = (answer or ''):match('^rift\t([^\t]+)\t(%x+)\t([^\t]*)$')
  if not release then
    return {}
  end
  return {
    std_source = 'rift',
    toolchain = { release = release, commit = commit, date = date ~= '' and date or nil },
  }
end

---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return table resolved partial: `env` and `info`
function M.resolve(cfg, app, root)
  local info = vim.tbl_extend(
    'force',
    { cargo_home = languages.env(app, 'CARGO_HOME') },
    std_source(cfg, app, root)
  )
  local env = {}

  local on_volume = target_volume(cfg, app, root)
  local host_target = not on_volume and target_dir(app, root)
  if on_volume then
    env.CARGO_TARGET_DIR = on_volume.dir
    info.target_dir = on_volume.dir
    info.extra_mounts = on_volume.mounts
  elseif host_target then
    env.CARGO_TARGET_DIR = M.TARGET_DIR
    info.target_dir = M.TARGET_DIR
    info.extra_mounts = { { source = host_target, dst = M.TARGET_DIR } }
  else
    info.target_dir = languages.env(app, 'CARGO_TARGET_DIR')
    info.extra_mounts = {}
  end

  return { env = env, workdir = root, info = info }
end

--- Where cargo keeps what it downloads in `app`: `CARGO_HOME`, or its
--- default for root. Nil for another user without one, whose home rift does
--- not know.
---@param app table from `container.inspect`
---@return string?
local function cargo_home(app)
  local home = languages.env(app, 'CARGO_HOME')
  if home and home ~= '' then
    return home
  end
  local user = app.user or ''
  if user == '' or user == 'root' or user:match('^0:') or user == '0' then
    return '/root/.cargo'
  end
  return nil
end

--- What cargo says, offline, when a crate the lock file needs is not in its
--- cache: the resolution fails with a note about offline mode, or a download
--- is refused.
local OFFLINE = { 'offline mode', 'attempting to make an HTTP request' }

--- Crate answers this session could not get, so a reconnect does not ask
--- again. With `languages.forget`.
local undecided = {}

--- Whether the crates `Cargo.lock` names are where every tooling container
--- finds them: `ok`, `missing`, or nil when rift cannot tell.
---
--- rust-analyzer's `cargo metadata` downloads what is missing into the
--- throwaway container, and it is gone when the container exits: 1.0-1.7 s
--- on every start for 28 crates, in proportion for a real tree, and no
--- workspace at all offline. The app pays once and keeps them in its
--- writable layer; rift's containers start from the image every time.
---
--- Cheapest first. A registry on a volume or bind (and `git`, when the lock
--- file names a git dependency) persists whatever the first start fetched:
--- nothing to ask. Otherwise one probe, `cargo metadata --frozen` for the
--- image's own target as rust-analyzer filters it -- unfiltered, cargo
--- wants every platform's crates, Windows-only ones included -- saved for
--- the image and the lock file. `--frozen` also keeps cargo from writing a
--- lock file into the project. No `Cargo.lock`, nothing to check against.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return string?
local function crates(cfg, app, root)
  local fd = io.open(root .. '/Cargo.lock', 'r')
  if not fd then
    return nil
  end
  local lock = fd:read('*a') or ''
  fd:close()

  local home = cargo_home(app)
  local git = lock:find('source = "git+', 1, true) ~= nil
  if
    home
    and languages.on_a_mount(app, home .. '/registry')
    and (not git or languages.on_a_mount(app, home .. '/git'))
  then
    return 'ok'
  end

  local key = 'crates:' .. vim.fn.sha256(lock):sub(1, 16)
  local saved = run.recall(root, app, key)
  if saved == 'ok' or saved == 'missing' then
    return saved
  end
  local memo = tostring(app.image) .. '\0' .. key
  if undecided[memo] then
    return nil
  end

  local platform = provision.platform(app)
  if not platform then
    return nil
  end
  local target =
    string.format('%s-unknown-linux-%s', platform.arch_name, provision.libc(cfg, app, root))

  local _, err, code = run.probe(
    cfg,
    app,
    root,
    'cargo',
    { 'metadata', '--frozen', '--format-version', '1', '--filter-platform', target },
    { env = { RUSTUP_AUTO_INSTALL = '0' }, name = run.name(root, 'probe-cargo-metadata') }
  )

  local answer
  if code == 0 then
    answer = 'ok'
  elseif run.answered(code) and code ~= 127 and code ~= 126 then
    for _, phrase in ipairs(OFFLINE) do
      if tostring(err):find(phrase, 1, true) then
        answer = 'missing'
      end
    end
  end

  log.debug(
    string.format('rift: crates for %s in %s: %s', target, app.image, answer or tostring(err))
  )
  if not answer then
    undecided[memo] = true
    return nil
  end
  run.remember(root, app, key, answer)
  return answer
end

--- What to tell a project whose crates are downloaded on every start. No
--- rift-managed registry: it would be more footprint, and on macOS read
--- through the file share.
---@param app table from `container.inspect`
---@return { message: string, advice: string[] }
local function crates_warning(app)
  local home = cargo_home(app) or '$CARGO_HOME'
  return {
    message = string.format(
      "rust-analyzer downloads this project's crates on every start: Cargo.lock names crates "
        .. 'image %s does not have, and %s/registry is not on a volume, so each tooling '
        .. 'container fetches them again (and cannot load the workspace offline)',
      app.image_ref or app.image,
      home
    ),
    advice = {
      string.format(
        'put %s/registry (and %s/git, for git dependencies) on a named volume in the app; '
          .. 'it survives rebuilds',
        home,
        home
      ),
      'or fetch them in the app (`cargo fetch`) and run :RiftSnapshot',
    },
  }
end

--- What to tell a project whose toolchain file names a toolchain the image
--- does not have. rust-analyzer starts and attaches, but runs cargo with
--- rustup's auto-install off, so it never loads the workspace: no
--- definitions and no diagnostics, and only `:LspLog` says why.
---
--- The server still starts: the developer may fix the image while Neovim
--- runs. Installing the toolchain is theirs to do -- rift never writes into
--- the app, and installing into each throwaway container is what costs
--- 14-48 s on every start.
---
--- And one whose crates a tooling container downloads on every start
--- (`crates`). Not asked when the toolchain is missing: cargo answers
--- nothing then.
---@param resolved rift.Resolved
---@param app table from `container.inspect`
---@param root string host project path
---@param cfg table
---@return { message: string, advice: string[] }[]
function M.warnings(resolved, app, root, cfg)
  local missing = (resolved.info or {}).toolchain_missing
  if not missing then
    return crates(cfg, app, root) == 'missing' and { crates_warning(app) } or {}
  end

  -- `rustup toolchain install` takes the channel; the host triple rustup
  -- added is the image's, and a Dockerfile may be built for another.
  local channel = missing:gsub('%-[%w_]+%-unknown%-linux%-%w+$', '')
  local rustup_home = languages.env(app, 'RUSTUP_HOME')
  return {
    {
      message = string.format(
        'rust-analyzer cannot load this workspace: %s asks for Rust toolchain %s, which image %s '
          .. 'does not have',
        toolchain_file(root) or 'the toolchain file',
        missing,
        app.image_ref or app.image
      ),
      advice = {
        string.format(
          'install it in the image (`RUN rustup toolchain install %s`); rift follows the rebuild',
          channel
        ),
        string.format(
          'or keep RUSTUP_HOME (%s) on a volume, install it in the container once, then run '
            .. ':RiftDisconnect and :RiftConnect',
          (rustup_home and rustup_home ~= '') and rustup_home or '/usr/local/rustup'
        ),
      },
    },
  }
end

--- Toolchains whose source could not be fetched this session, so a
--- reconnect does not retry a download that just failed, nor say so twice.
local unavailable = {}

--- Give rust-analyzer std's source when the image has none: the toolchain's
--- `rust-src`, fetched once into rift's cache (`provision.rust_src`),
--- mounted read-only, and named by `RUST_SRC_PATH`, which rust-analyzer
--- reads before it looks in the sysroot -- and before it would run `rustup
--- component add rust-src` in a container that forgets it on exit.
---
--- When the source cannot be fetched the server starts as before, and
--- fetches it itself if it can.
---
--- Once std's source is ready in a Docker volume (RIFT-15) the volume is
--- mounted instead, and the host copy stays: it fills the volume again,
--- serves when the volume cannot, and is what going to a definition in std
--- opens.
---@param cfg table
---@param app table
---@param root string
---@param resolved rift.Resolved
---@return rift.Resolved
function M.deliver(cfg, app, root, resolved)
  local toolchain = resolved.info.toolchain
  if resolved.info.std_source ~= 'rift' or not toolchain then
    return resolved
  end

  local key = rust_src.dir(toolchain)
  if unavailable[key] then
    return resolved
  end

  local host, err = rust_src.ensure(toolchain)
  if not host then
    unavailable[key] = true
    log.warn(
      string.format(
        'rift: could not fetch std source for Rust %s (%s); rust-analyzer will try to '
          .. 'fetch it on each start. Add `rust-src` to the image (`rustup component add '
          .. 'rust-src` in the Dockerfile) to avoid this.',
        toolchain.release,
        tostring(err)
      )
    )
    return resolved
  end

  resolved.env.RUST_SRC_PATH = rust_src.SRC_PATH
  local name = volume.rust_src(cfg, app, root, key, host, toolchain.release)
  table.insert(
    resolved.info.extra_mounts,
    name and { volume = name, host = host, dst = rust_src.MOUNT, readonly = true }
      or { source = host, dst = rust_src.MOUNT, readonly = true }
  )
  return resolved
end

--- Forget this session's failed fetches and unanswered crate questions.
--- With `languages.forget`.
function M.forget()
  unavailable = {}
  undecided = {}
  volume.forget()
end

return M
