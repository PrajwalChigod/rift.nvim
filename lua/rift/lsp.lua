--- Orchestrator: turn a bound app container into attached LSP clients.
---
--- Resolve the language, find the server artifact in the host cache, ask the
--- adapter for a `vim.lsp.config()` table, register it and let Neovim's own
--- lazy, filetype-matched attach do the rest. rift contributes `cmd`,
--- `root_dir`, `filetypes` and `settings`; the user's `on_attach`, keymaps
--- and capabilities keep working because `vim.lsp.config` merges.
local adapters = require('rift.adapters.lsp')
local async = require('rift.async')
local config = require('rift.config')
local container = require('rift.container')
local docker = require('rift.docker')
local exits = require('rift.lsp.exits')
local guard = require('rift.lsp.guard')
local languages = require('rift.languages')
local log = require('rift.log')
local path = require('rift.path')
local provision = require('rift.provision')
local run = require('rift.run')
local usage = require('rift.usage')

local M = {}

--- Servers rift attached this session: name → `{ cfg, root, container, cmd,
--- mounts, fingerprint }`. `detach` needs the container name to verify it
--- actually died, and `session` (task 09) needs the list to tear everything
--- down. `cmd` is the argv rift registered: Neovim identifies clients and
--- configs by name alone, so one is rift's only if it carries exactly that
--- argv. `mounts` are the ones rift adds to the tooling container, in
--- `run.argv`'s `extra_mounts` shape: see `M.tooling_mounts`. `fingerprint`
--- is `M.fingerprint` at attach time. `exit` (`{ code, signal }`) appears
--- once this entry's client has exited; until then the server is either
--- running or not started yet.
M.attached = {}

--- A hash of everything in `.rift.json` and the bound container that a
--- server is started from, so `:RiftConnect` can tell a running server that
--- is still the one it would start now from one that is not.
---
--- Only this server's own inputs: an override for another server, or
--- another language's settings, leave it alone. The `container` block is
--- not in it -- connect rewrites that on its own -- but the container
--- itself is, through `app`.
---@param cfg table from `config.load`
---@param app table from `container.inspect`
---@param server_name string
---@return string
function M.fingerprint(cfg, app, server_name)
  local adapter = adapters.get(server_name)
  -- The language `attach` resolves, so the two agree on what counts.
  local lang = adapter and (adapter.languages or {})[1]
  return vim.fn.sha256(config.encode_sorted({
    docker = cfg.docker,
    run = cfg.run,
    overrides = adapters.overrides(cfg, server_name),
    language = lang and vim.tbl_get(cfg, 'languages', lang) or nil,
    app = { id = app.id, image = app.image },
  }))
end

--- Whether a container with exactly this name exists (running or not).
--- Docker's `name` filter is a regex, hence the anchors: without them
--- `rift-proj-ty-1` would also match `rift-proj-ty-12`.
---@param cfg table
---@param name string
---@return boolean
local function container_exists(cfg, name)
  local stdout, code = docker.run(cfg, { 'ps', '-aq', '--filter', 'name=^' .. name .. '$' })
  return code == 0 and vim.trim(stdout) ~= ''
end

--- Whether `cmd` is a rift `docker run` argv.
---
--- Neovim resolves the last explicit `vim.lsp.config` write of `cmd` over
--- rift's, so a config written after rift connected starts its own server
--- and rift's container is never created. An `lsp/<server>.lua` on the
--- runtimepath cannot do this: those rank below every explicit write. The
--- argv rift produces always starts with the configured engine and `run`,
--- `docker.args` included, so comparing that prefix is enough.
---@param cfg table
---@param cmd any as registered
---@return boolean
function M.owns_cmd(cfg, cmd)
  if type(cmd) ~= 'table' then
    return false
  end

  local prefix = docker.argv(cfg, 'run')
  for i = 1, #prefix do
    if cmd[i] ~= prefix[i] then
      return false
    end
  end
  return true
end

--- The group Neovim's `vim.lsp.enable` puts its `FileType` autocmd in, which
--- starts enabled configs on a buffer (0.12, `vim/lsp.lua`). Not documented,
--- hence the fallback in `refire`.
local ENABLE_GROUP = 'nvim.lsp.enable'

--- Run the `FileType` that starts LSP clients on `buf`, and nothing else on
--- that event.
---
--- The whole event re-runs ftplugins, syntax, treesitter and every autocmd
--- the user has on it: measured at 2 ms a buffer with a bare config, on the
--- main loop, once per server attached -- and the ftplugins set back the
--- options the user changed with `:setlocal`. Only Neovim's own group is
--- needed. Should Neovim rename it, the whole event still attaches, as it
--- always did.
---
--- No modeline either, which the event applies again by default: that too
--- sets back what `:setlocal` changed. `guard.release_all` does the same.
---@param buf integer
local function refire(buf)
  if pcall(vim.api.nvim_get_autocmds, { group = ENABLE_GROUP }) then
    vim.api.nvim_exec_autocmds('FileType', { group = ENABLE_GROUP, buffer = buf, modeline = false })
    return
  end
  log.debug(string.format('rift: no `%s` group; re-firing every FileType autocmd', ENABLE_GROUP))
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
end

--- Re-trigger attach on buffers that are already open.
---
--- `vim.lsp.enable()` does this itself, but not enough for rift: only once
--- `v:vim_did_enter` is set (not under `nvim -c`, which is how the tests
--- run), and before the stale clients below are stopped, so the client it
--- reuses for the buffer can be one of them. Without this `:RiftConnect`
--- would do nothing until the user reopened the file.
---
--- Every client of this name whose `cmd` is not the one just registered is
--- stopped first, or that `FileType` would reuse it: Neovim reuses a client
--- by name and root and never looks at `cmd`. Two kinds turn up. A client of
--- rift's own, built from an app container that has since been replaced. Or
--- a host server the user's config started before rift connected, which a
--- config that enables on `FileType` does whenever Neovim is started with a
--- file -- that `FileType` fires before rift has loaded.
---
--- The query takes clients still initializing and is not scoped to a
--- buffer. A client joins its buffers only once `initialize` returns, and a
--- host server started a moment before rift connected is usually still in
--- it: filtering by buffer is how that one survived.
---@param cfg table
---@param server_name string
---@param conf table
local function refresh_open_buffers(cfg, server_name, conf)
  -- `_uninitialized` is the filter Neovim's own enable callback uses to see
  -- starting clients. If it ever goes away this misses them again rather
  -- than erroring.
  for _, client in ipairs(vim.lsp.get_clients({ name = server_name, _uninitialized = true })) do
    if not client:is_stopped() and not vim.deep_equal(client.config.cmd, conf.cmd) then
      if M.owns_cmd(cfg, client.config.cmd) then
        log.debug('rift: stopping stale ' .. server_name .. ' client ' .. client.id)
      else
        log.debug(
          string.format(
            "rift: replacing a %s client that was not running in rift's container (cmd: %s)",
            server_name,
            docker.describe(client.config.cmd)
          )
        )
      end
      -- Replacing it is rift's doing: its exit is not a failure to report.
      exits.expect(server_name)
      client:stop()
    end
  end

  local filetypes = conf.filetypes or {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.tbl_contains(filetypes, vim.bo[buf].filetype) then
      refire(buf)
    end
  end
end

--- Drop file watchers the host cannot possibly open.
---
--- A server rooted in the container registers watchers for what it reads,
--- and only the project is on both sides: `ty` asks for the project root
--- (fine) and for `site-packages`, which exists in the image and nowhere on
--- the host. Neovim's watcher then fails with `watch.watch: ENOENT` on every
--- attach. Dependency files come out of immutable image layers, so nothing
--- is lost by not watching them.
---
--- This is the one place rift looks at a protocol payload, and it only ever
--- *removes* entries -- no message is rewritten and nothing is translated.
--- The host path a watcher is rooted at, or nil when there is not one to
--- read -- which is most of them.
---
--- A plain string `globPattern` is relative to the workspace folders, which
--- are the host project, so only a `RelativePattern` can point elsewhere.
--- Its `baseUri` is `WorkspaceFolder | URI` in the protocol, and servers
--- really do use both: biome sends the object, everything else rift has met
--- sends the string. Reading only the string form threw out of the
--- `client/registerCapability` handler and cost the server its entire
--- registration.
---
--- Anything this cannot make sense of comes back nil, which keeps the
--- watcher. The function only ever *removes* entries, so failing open leaves
--- a watcher Neovim may not be able to open -- noise in the log -- while
--- failing closed would silently drop file watching altogether.
---@param watcher table
---@return string? host path
local function watch_root(watcher)
  local pattern = watcher.globPattern
  if type(pattern) ~= 'table' then
    return nil
  end

  local base = pattern.baseUri
  if type(base) == 'table' then
    base = base.uri
  end
  if type(base) ~= 'string' then
    return nil
  end

  local ok, fname = pcall(vim.uri_to_fname, base)
  return ok and fname or nil
end

---@param registrations table[]
---@param root string host project path
---@return table[]
local function keep_watchable(registrations, root)
  local kept = {}

  for _, reg in ipairs(registrations or {}) do
    if reg.method ~= 'workspace/didChangeWatchedFiles' then
      kept[#kept + 1] = reg
    else
      local watchers = {}
      for _, w in ipairs(vim.tbl_get(reg, 'registerOptions', 'watchers') or {}) do
        local base = watch_root(w)
        if not base or path.under(base, root) then
          watchers[#watchers + 1] = w
        else
          log.debug('rift: not watching ' .. base .. ' (container-only path)')
        end
      end

      if #watchers > 0 then
        reg.registerOptions.watchers = watchers
        kept[#kept + 1] = reg
      end
    end
  end

  return kept
end

--- Who to tell when a server exits non-zero. `session` assigns itself here
--- when it loads, so this module never has to require `session` -- which
--- requires this one -- and a test can watch exits without a session.
---@type fun(name: string, code: integer, signal: integer)?
M.on_server_exit = nil

--- Whether the client exiting is one somebody asked to stop -- the user's
--- `:lsp stop`, rift's own `detach`, Neovim quitting -- rather than a server
--- that died on its own.
---
--- Read from Neovim's private `_is_stopping`, which `Client:stop()` sets
--- and nothing else does (0.12, `vim/lsp/client.lua`). The exit callbacks
--- run while the client is still registered, so it can be looked up here.
--- If the field ever goes away this answers false, and every non-zero exit
--- is treated as a crash again, which is what rift did before.
---@param client_id integer
---@return boolean
local function stop_requested(client_id)
  local client = vim.lsp.get_client_by_id(client_id)
  return client ~= nil and client._is_stopping == true
end

--- Report a server exit and hand it to `M.on_server_exit`, which decides
--- whether the container was restarted underneath us and a relaunch is
--- warranted.
---
--- The exit is also kept on the server's `M.attached` entry, so
--- `:checkhealth` can tell a server that ran and died from one that has not
--- started yet: Neovim starts a client on the first buffer of its filetype,
--- and a server enabled for files nobody opened has no client and no
--- container without anything being wrong. Only for the container this
--- client ran: a reconnect replaces the entry, and the old client's exit
--- arriving afterwards is not about the new one.
---
--- A client that was asked to stop is never a crash, **whatever its exit
--- code**. `tsc` 7.0.2 exits 1 after a correct `shutdown` and `exit` (the
--- protocol says 0), so reading the code alone had rift start `tsc` again
--- seconds after `:lsp stop tsc`, under Neovim's "quit with exit code 1"
--- warning. Such an exit is recorded as `stopped`, is not handed to
--- `on_server_exit`, and Neovim's warning for it is hidden the way it is
--- for rift's own stops (`lsp/exits.lua`) -- unless one is already expected,
--- which is rift's own stop, already counted.
---@param server_name string
---@param container_name string the tooling container this client runs
---@return fun(code: integer, signal: integer, client_id: integer)
--- `docker run`'s own status when it could not start the container, rather
--- than the server's.
local DOCKER_REFUSED = 125

--- How long a start that lost the race for its container's name waits for
--- the old container to go before starting again (RIFT-64).
---@return integer milliseconds
function M.name_wait()
  return 3000
end

--- A server Neovim started again while its old container was still exiting
--- -- `:lsp stop`, or a crash, then a file of its type opened before docker
--- has removed the container -- gets the same `--name`, which docker
--- refuses with status 125 while the old container holds it. Names stay
--- stable, because the guard, `on_exit` and the shim all know a server by
--- its container's name; instead the refused start waits for the old
--- container to go, up to `name_wait`, and starts again on the open buffers.
---
--- Neovim's warning for the 125 is hidden by the exit callback itself
--- (`on_exit`), before anything is asked: a client that never finished
--- starting is reported sooner than one that ran. A 125 with no container
--- holding the name is something else, said by rift instead and handed to
--- `on_server_exit`.
---
--- A 125 while another client of the server is still running is a second
--- start beside a live one, not this race: the name is not going to free
--- itself, and waiting would only start the server again after that client
--- is stopped on purpose. It goes to `on_server_exit` as before.
---@param server_name string
---@param entry table `M.attached[server_name]`
---@param client_id? integer the refused client
function M.restart_after_name_frees(server_name, entry, client_id)
  local function report()
    if M.attached[server_name] == entry and type(M.on_server_exit) == 'function' then
      M.on_server_exit(server_name, DOCKER_REFUSED, 0)
    end
  end
  for _, client in ipairs(vim.lsp.get_clients({ name = server_name })) do
    if client.id ~= client_id and not client:is_stopped() then
      return report()
    end
  end
  async.run(function()
    if not container_exists(entry.cfg, entry.container) then
      log.warn(
        string.format(
          'rift: docker could not start %s (exit code %d); see :LspLog',
          server_name,
          DOCKER_REFUSED
        )
      )
      return report()
    end
    log.debug(
      string.format(
        'rift: %s started while %s was still exiting; starting it again once that is gone',
        server_name,
        entry.container
      )
    )
    local gone = async.wait(M.name_wait(), function()
      return not container_exists(entry.cfg, entry.container)
    end, 100)
    if M.attached[server_name] ~= entry then
      return
    end
    if not gone then
      return report()
    end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if
        vim.api.nvim_buf_is_loaded(buf)
        and vim.tbl_contains(entry.filetypes or {}, vim.bo[buf].filetype)
      then
        refire(buf)
      end
    end
  end)
end

local function on_exit(server_name, container_name)
  return function(code, signal, client_id)
    -- Now, not in the scheduled callback: the client is unregistered soon
    -- after the exit callbacks return.
    local stopped = stop_requested(client_id)
    -- A refused start never got going, and Neovim reports it before the
    -- callback below runs: hide it now (RIFT-64).
    local held = M.attached[server_name]
    local refused = code == DOCKER_REFUSED
      and not stopped
      and held ~= nil
      and held.container == container_name
    if refused then
      exits.expect(server_name)
    end

    -- `on_exit` can run in a fast event context, where notify is not safe.
    -- Neovim's own warning comes two scheduler turns after this one, so
    -- expecting it from here is still in time.
    vim.schedule(function()
      local entry = M.attached[server_name]
      if entry and entry.container == container_name then
        entry.exit = { code = code, signal = signal, stopped = stopped or nil }
      end
      -- File only: a clean stop is routine, and a failure is reported by
      -- `on_server_exit` once it has decided what to do about it.
      log.debug(
        string.format(
          'rift: %s (client %d) exited with code %d, signal %d%s',
          server_name,
          client_id,
          code,
          signal,
          stopped and ' after it was asked to stop' or ''
        )
      )
      if code == 0 then
        return
      end
      if stopped then
        if not exits.expecting(server_name) then
          exits.expect(server_name)
        end
        return
      end
      if refused and entry == held then
        return M.restart_after_name_frees(server_name, entry, client_id)
      end
      if type(M.on_server_exit) == 'function' then
        M.on_server_exit(server_name, code, signal)
      end
    end)
  end
end

--- Preflight results for this session, keyed `<image id>\0<bin>`.
---
--- Keyed on the image rather than the container because that is what the
--- answer depends on: a restart changes the container id and nothing else,
--- and a rebuild changes the image, which retires the entry on its own. Two
--- servers requiring the same `go` share one probe.
local probed = {}

--- Drop the memoised preflight and libc results, so the next attach probes
--- again. `:RiftInit` and `:RiftDisconnect` call it alongside
--- `adapters.forget()`, with the project's root: both are the developer
--- saying "work this out again", which includes what was saved on disk for
--- later sessions. Without `root` only this session's memo goes.
---@param root string?
function M.forget(root)
  probed = {}
  require('rift.languages').forget()
  provision.forget()
  if root then
    run.forget_answers(root)
  end
end

--- Other compose services the developer could bind instead.
---
--- rift does not claim one of them *would* work -- proving that means
--- probing every image, and the developer already knows which of their
--- services is the build stage. Naming the alternatives is the useful half.
---@param cfg table
---@param app table
---@param root string
---@return string[] names
local function sibling_services(cfg, app, root)
  if not app.compose then
    return {}
  end

  local services = container.services(cfg, root)
  local others = {}
  for _, svc in ipairs(services or {}) do
    if type(svc.Service) == 'string' and svc.Service ~= app.compose.service then
      others[#others + 1] = svc.Service
    end
  end

  table.sort(others)
  return others
end

--- The message for a `requires` entry the image does not satisfy.
---@param server_name string
---@param app table
---@param entry { bin: string, why: string }
---@param reason string `missing` or `not-executable`
---@param siblings string[]
---@return string
local function requires_message(server_name, app, entry, reason, siblings)
  local lines = {
    string.format(
      'rift: cannot attach %s for container `%s`',
      server_name,
      app.name ~= '' and app.name or app.id:sub(1, 12)
    ),
  }

  if reason == 'not-executable' then
    lines[#lines + 1] = string.format(
      '  `%s` is present in image %s but is not executable.',
      entry.bin,
      app.image_ref or app.image
    )
  else
    lines[#lines + 1] = string.format(
      '  `%s` was not found in image %s. %s.',
      entry.bin,
      app.image_ref or app.image,
      entry.why
    )
    lines[#lines + 1] = '  This looks like a runtime-only build stage.'
  end

  if #siblings > 0 then
    lines[#lines + 1] =
      string.format('  Other services in this compose project: %s', table.concat(siblings, ', '))
    lines[#lines + 1] =
      string.format('  Bind the one that has the toolchain instead:  :RiftInit %s', siblings[1])
  end

  return table.concat(lines, '\n')
end

--- Why the image cannot run `bin`, or nil when it can.
---
--- Docker answers before anything in the image runs -- 127 for an entrypoint
--- that does not exist, 126 for one that is not executable -- so this needs
--- no shell and works against a distroless image. Any other outcome,
--- including a probe rift could not run at all, is treated as satisfied: a
--- broken daemon is not evidence that a toolchain is missing, and failing
--- the attach for it would turn one problem into two.
---
--- Memoised per image and bin; `:checkhealth rift.lsp` asks the same
--- question through here, so after a connect it costs no container. A bin
--- that is there is also saved on disk for this container and image
--- (`run.remember`), so a later Neovim asks nothing: the answer holds until
--- the container is recreated or rebuilt, which changes the key. A refusal
--- is never saved -- the image is asked again -- and nor is an answer docker
--- could not give (`run.answered`).
---
--- Two attaches running at once that need the same `bin` ask once: the
--- second waits for the first's answer (`async.exclusive`).
---@param cfg table
---@param app table
---@param root string
---@param bin string
---@param env table<string, string>? for the probe, from the `requires` entry
---@return string? reason `missing` or `not-executable`
function M.requirement(cfg, app, root, bin, env)
  local key = app.image .. '\0' .. bin

  async.exclusive('requires\0' .. key, function()
    if probed[key] ~= nil then
      return
    end

    local saved = 'requires:' .. bin
    if run.recall(root, app, saved) == 'present' then
      probed[key] = {}
      log.debug(string.format('rift: preflight `%s` in %s: present (saved)', bin, app.image))
      return
    end

    local _, perr, code = run.probe(cfg, app, root, bin, { 'version' }, { env = env })
    local reason = (perr == 'missing' or perr == 'not-executable') and perr or nil
    if not reason and run.answered(code) then
      run.remember(root, app, saved, 'present')
    end
    log.debug(string.format('rift: preflight `%s` in %s: %s', bin, app.image, reason or 'present'))
    probed[key] = { reason = reason }
  end)

  return probed[key].reason
end

--- Check everything `adapter.requires` says the image must already contain.
---@param cfg table
---@param app table
---@param root string
---@param adapter rift.lsp.Adapter
---@return boolean ok
---@return string? err
function M.preflight(cfg, app, root, adapter)
  for _, entry in ipairs(adapter.requires or {}) do
    local reason = M.requirement(cfg, app, root, entry.bin, entry.env)
    if reason then
      return false,
        requires_message(adapter.name, app, entry, reason, sibling_services(cfg, app, root))
    end
  end

  return true, nil
end

--- Put every question `attach` will ask `app`'s image to it at once: the
--- `requires` preflight, the language's resolve (JavaScript's TypeScript
--- probe) and the C library. Each is memoised, so the attach that follows,
--- in its usual order, finds the answers waiting.
---
--- One after another the three a Rust connect asked took 524-631 ms; at
--- once, 292-311 ms. Answers saved by an earlier Neovim cost nothing either
--- way, so this mostly helps the first connect to a container.
---
--- The preflight still decides: a refused server never provisions. All this
--- can waste is the C library question for an image that turns out to lack
--- the toolchain, which runs beside the refusing probe anyway.
---@param cfg table
---@param app table
---@param root string
---@param adapter rift.lsp.Adapter
---@param lang string
local function ask_ahead(cfg, app, root, adapter, lang)
  local asks = {}
  for _, entry in ipairs(adapter.requires or {}) do
    asks[#asks + 1] = function()
      M.requirement(cfg, app, root, entry.bin, entry.env)
    end
  end
  asks[#asks + 1] = function()
    languages.resolve(cfg, app, root, lang)
  end
  if provision.asks_libc(adapter) then
    asks[#asks + 1] = function()
      provision.libc(cfg, app, root)
    end
  end
  async.join(asks)
end

--- Every mount a server needs on top of the runtime clone, and the writable
--- directory it was given, if it asked for one.
---
--- Two independent sources, and they must arrive as one list because
--- `run.argv` takes one:
---
--- * the **language**'s, which are the same answer for every server of that
---   language -- the `node_modules` volume remounted at the project's host
---   path is the whole of it today;
--- * the **adapter**'s own scratch space, which is per server. A server that
---   sets `state = true` gets `/opt/rift-state/<name>`, writable.
---
--- The directory is created here rather than inside `inject`, so it exists
--- before the argv reaches Neovim: the client may spawn the container
--- immediately, and a daemon that finds no log directory exits instead of
--- waiting for one.
---@param resolved rift.Resolved
---@param adapter rift.lsp.Adapter
---@return table[] mounts
---@return string? state_dir in-container path, when the adapter asked
function M.mounts(resolved, adapter)
  local mounts = vim.deepcopy(vim.tbl_get(resolved, 'info', 'extra_mounts') or {})

  if not adapter.state then
    return mounts, nil
  end

  local host, mount_at = provision.state_dir(adapter.name)
  -- No `readonly`: the point of it is that the server can write.
  mounts[#mounts + 1] = { source = host, dst = mount_at }
  return mounts, mount_at
end

--- Attach `server_name` against the bound app container.
---@param cfg table from `config.load`
---@param app table from `container.inspect`
---@param root string host project path
---@param server_name string
---@return boolean ok
function M.attach(cfg, app, root, server_name)
  local adapter, aerr = adapters.get(server_name)
  if not adapter then
    log.error(aerr)
    return false
  end

  local lang = (adapter.languages or {})[1]
  if not lang then
    log.error(string.format('rift: adapter `%s` declares no language', server_name))
    return false
  end

  -- Platform first: it is a pure lookup, and an unsupported one makes every
  -- container below pointless.
  local bin_mount, merr = provision.bin_mount(app)
  if not bin_mount then
    log.error(merr)
    return false
  end

  -- The questions below, asked at once rather than in turn.
  ask_ahead(cfg, app, root, adapter, lang)

  -- Before the language probe and well before provisioning: a gopls build
  -- takes minutes, and there is no reason to spend them for an image that
  -- cannot run gopls anyway.
  local ok, rerr = M.preflight(cfg, app, root, adapter)
  if not ok then
    log.error(rerr)
    return false
  end

  local resolved, lerr = languages.resolve(cfg, app, root, lang)
  if not resolved then
    log.error(lerr)
    return false
  end

  local version = adapters.version(cfg, adapter, resolved)

  -- Cache hit on every attach but the first; a download otherwise.
  local server_bin, perr, extra =
    provision.ensure(cfg, app, adapter, { root = root, version = version })
  if not server_bin then
    log.error(perr)
    return false
  end

  -- After the server's own install, so a server that cannot be provisioned
  -- downloads nothing else either.
  resolved = languages.deliver(cfg, app, root, lang, resolved)

  local mounts, state = M.mounts(resolved, adapter)
  -- What the delivery itself needs mounted: LLVM's clangd and rift's
  -- runtime, on an arm64 engine.
  vim.list_extend(mounts, (extra or {}).mounts or {})
  -- So `:RiftCleanup` in another project knows this one still needs them.
  usage.record(root, server_name, usage.server_paths(bin_mount, server_bin, extra, mounts))

  -- A server attached again while its client is up -- connect restoring
  -- rift's config after a later `vim.lsp.config` write took it -- keeps its
  -- container's name, so the `cmd` comes out the same and
  -- `refresh_open_buffers` leaves the client alone. Any other attach is a
  -- new container, under a name no container on its way out still holds.
  local previous = M.attached[server_name]
  local name = (previous and M.is_running(server_name)) and previous.container
    or run.name(root, server_name)
  local conf = adapter.inject({
    cfg = cfg,
    app = app,
    root = root,
    resolved = resolved,
    server_bin = server_bin,
    name = name,
    bin_mount = bin_mount,
    extra_mounts = mounts,
    state_dir = state,
    entry = (extra or {}).entry,
    launch = (extra or {}).args,
  })

  -- rift never sets `cmd_env`: it would apply to the host-side `docker run`
  -- client, not to the server. The server's environment is the app
  -- container's, delivered by `run.argv` through `--env-file`.
  conf.on_exit = on_exit(server_name, name)
  conf.handlers = vim.tbl_extend('force', conf.handlers or {}, {
    ['client/registerCapability'] = function(err, result, ctx)
      result.registrations = keep_watchable(result.registrations, root)
      return vim.lsp.handlers['client/registerCapability'](err, result, ctx)
    end,
  })

  -- Through the guard rather than `vim.lsp.config` directly: a config that
  -- writes this server after rift connected would otherwise replace rift's
  -- `cmd`, and start the host server in the same breath.
  guard.apply(server_name, conf)
  guard.enable(server_name)
  M.attached[server_name] = {
    cfg = cfg,
    root = root,
    container = name,
    cmd = conf.cmd,
    filetypes = conf.filetypes,
    fingerprint = M.fingerprint(cfg, app, server_name),
    mounts = vim.list_extend(
      { { source = bin_mount, dst = run.RIFT_BIN, readonly = true } },
      mounts
    ),
  }

  refresh_open_buffers(cfg, server_name, conf)
  log.debug(string.format('rift: enabled %s (%s) for %s', server_name, lang, root))
  return true
end

--- Stop `server_name` and confirm its tooling container is gone.
---
--- Closing the client's stdin is what kills the container, so nothing here
--- removes it. A container still present afterwards means the server
--- ignored EOF or `--init` misbehaved, which is worth saying out loud.
---@param server_name string
function M.detach(server_name)
  local state = M.attached[server_name]
  M.attached[server_name] = nil
  -- A server rift no longer manages is the user's to configure again.
  guard.clear(server_name)

  guard.enable(server_name, false)
  -- Starting clients too: Neovim starts a server on the `FileType` of a file
  -- just opened, and one that has not finished `initialize` is hidden from
  -- the default query. It would outlive this detach, container and all.
  local filter = { name = server_name, _uninitialized = true }
  for _, client in ipairs(vim.lsp.get_clients(filter)) do
    -- One exit expected per client stopped, so Neovim does not report the
    -- status a deliberate stop ends with as a crash.
    exits.expect(server_name)

    -- Neovim stops a client that is still in `initialize` by terminating it,
    -- which can kill the `docker run` client before it has attached to its
    -- container. That container is then left running with nobody to close
    -- its stdin, and never sees the EOF that ends it. `initialize` takes a
    -- fraction of a second: wait for it, then shut down the usual way.
    if not client.initialized and not client:is_stopped() then
      async.wait(M.starting_timeout(), function()
        return client.initialized or client:is_stopped()
      end, 20)
    end
    client:stop()
  end

  async.wait(5000, function()
    return #vim.lsp.get_clients(filter) == 0
  end, 50)

  if not state then
    return
  end

  -- M0 measured 130 ms from stdin close to container exit; poll rather than
  -- assume, but do not wait long.
  local gone = async.wait(2000, function()
    return not container_exists(state.cfg, state.container)
  end, 250)

  if not gone then
    log.warn(
      string.format(
        'rift: tooling container %s survived %s shutdown; removing it. '
          .. 'The server did not exit on stdin EOF.',
        state.container,
        server_name
      )
    )
    docker.run(state.cfg, { 'rm', '-f', state.container })
  end
end

--- How long `detach` waits for a client that is still starting to finish
--- `initialize` before stopping it anyway. A function so tests can shorten
--- it.
---@return integer milliseconds
function M.starting_timeout()
  return 3000
end

--- Whether rift's client for `server_name` is up.
---
--- `attached` remembers what rift enabled, not what is running: a client the
--- user stopped by hand, or one that died with its container, leaves the
--- entry behind and no client. A client on its way out does not count --
--- `vim.lsp.start` will not reuse one either, so anybody who needs a server
--- for a buffer needs a new client, not that one.
---
--- Nor does a client of the same name running some other `cmd`. A host
--- server the user's config started counts for nothing here, or
--- `:RiftConnect` would skip the server and leave that client answering.
---@param server_name string
---@return boolean
function M.is_running(server_name)
  local state = M.attached[server_name]
  if not state then
    return false
  end

  for _, client in ipairs(vim.lsp.get_clients({ name = server_name })) do
    if not client:is_stopped() and vim.deep_equal(client.config.cmd, state.cmd) then
      return true
    end
  end

  return false
end

--- rift's client for `server_name`, including one still in `initialize`,
--- or nil. Like `is_running`, a client of the same name running some other
--- `cmd` is not rift's, and one on its way out does not count.
---@param server_name string
---@return vim.lsp.Client?
function M.client(server_name)
  local state = M.attached[server_name]
  if not state then
    return nil
  end

  for _, client in ipairs(vim.lsp.get_clients({ name = server_name, _uninitialized = true })) do
    if not client:is_stopped() and vim.deep_equal(client.config.cmd, state.cmd) then
      return client
    end
  end
  return nil
end

--- Whether Neovim's config for `server_name` still carries the `cmd` rift
--- registered.
---
--- A later assignment to `vim.lsp.config[name]`, or a call that passes a
--- `cmd`, replaces rift's without a word; the next buffer of that filetype
--- then starts the host server. A running rift client does not prove the
--- config is intact, so `:RiftConnect` asks this too.
---@param server_name string
---@return boolean owned
---@return any registered the `cmd` Neovim would start now
function M.owns_config(server_name)
  local state = M.attached[server_name]
  if not state or state.cmd == nil then
    return false, nil
  end

  local ok, registered = pcall(function()
    return vim.lsp.config[server_name]
  end)
  local cmd = ok and type(registered) == 'table' and registered.cmd or nil
  return vim.deep_equal(cmd, state.cmd), cmd
end

---@class rift.lsp.Foreign
---@field name string
---@field cmd any as the client was started
---@field filetypes string[] the filetypes rift serves that it is attached to
---@field alongside string[] rift's servers for those filetypes
---@field adapter rift.lsp.Adapter? rift's adapter of that name, when rift has one

--- Clients on this project's buffers that are not rift's, for a filetype
--- rift runs a server for.
---
--- rift takes over a server of the same name (`refresh_open_buffers`), but
--- never disables one it did not attach. A host `pyright` enabled beside
--- rift's `ty`, or a `pylsp` rift has no adapter for, keeps answering on the
--- buffer -- from the host, where the container's dependencies are not.
---
--- A client named like a server rift attached is left out: that one is
--- rift's to replace, and the config checks already report it. So is one
--- still initializing, which has joined no buffer yet; its `LspAttach` comes
--- later.
---@param cfg table
---@param root string host project path
---@param filter { bufnr: integer?, client_id: integer? }?
---@return rift.lsp.Foreign[] sorted by name, one entry per name
function M.foreign_clients(cfg, root, filter)
  filter = filter or {}

  -- filetype -> set of rift's servers for it
  local served = {}
  for name, entry in pairs(M.attached) do
    for _, ft in ipairs(entry.filetypes or {}) do
      served[ft] = served[ft] or {}
      served[ft][name] = true
    end
  end
  if next(served) == nil then
    return {}
  end

  local by_name = {}
  for _, client in ipairs(vim.lsp.get_clients({ id = filter.client_id, bufnr = filter.bufnr })) do
    if
      not client:is_stopped()
      and not M.attached[client.name]
      and not M.owns_cmd(cfg, client.config.cmd)
    then
      for buf in pairs(client.attached_buffers or {}) do
        local ft = vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype or nil
        local file = ft and vim.api.nvim_buf_get_name(buf) or ''
        if
          served[ft]
          and (filter.bufnr == nil or buf == filter.bufnr)
          and path.under(file, root)
        then
          local entry = by_name[client.name]
          if not entry then
            entry = { cmd = client.config.cmd, filetypes = {}, alongside = {} }
            by_name[client.name] = entry
          end
          entry.filetypes[ft] = true
          for server in pairs(served[ft]) do
            entry.alongside[server] = true
          end
        end
      end
    end
  end

  local found = {}
  for name, entry in pairs(by_name) do
    local filetypes, alongside = vim.tbl_keys(entry.filetypes), vim.tbl_keys(entry.alongside)
    table.sort(filetypes)
    table.sort(alongside)
    found[#found + 1] = {
      name = name,
      cmd = entry.cmd,
      filetypes = filetypes,
      alongside = alongside,
      adapter = (adapters.get(name)),
    }
  end
  table.sort(found, function(a, b)
    return a.name < b.name
  end)
  return found
end

--- The mounts rift adds to its tooling containers, across every server it
--- has attached: `{ volume | source, dst, readonly? }`, one per `dst`.
---
--- A server reports paths under them -- clangd's builtin headers under
--- `/opt/rift`, a declaration in a `node_modules` volume remounted at the
--- project's path -- that neither the host nor the app container has at
--- that path. `remote.lua` asks for these to open such a file.
---@return table[]
function M.tooling_mounts()
  local out, seen = {}, {}
  for _, name in ipairs(vim.fn.sort(vim.tbl_keys(M.attached))) do
    for _, mount in ipairs(M.attached[name].mounts or {}) do
      if not seen[mount.dst] then
        seen[mount.dst] = true
        out[#out + 1] = vim.deepcopy(mount)
      end
    end
  end
  return out
end

--- Every server rift has attached this session.
---@return string[]
function M.attached_servers()
  return vim.tbl_keys(M.attached)
end

return M
