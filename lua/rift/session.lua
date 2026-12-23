--- The binding between this Neovim and one app container, plus the
--- lifecycle that keeps it correct while the container is restarted,
--- rebuilt, or left behind by a Neovim that was killed.
---
--- One binding per Neovim process in Phase 1: two bound roots in one Neovim
--- is out of scope, so this is a single table rather than a map keyed by
--- root. Binding a second root replaces the first.
---
--- Nothing here chooses a container. `:RiftInit` does that once, through
--- `container.discover`; every later connect only re-resolves what
--- `.rift.json` already names.
local adapters = require('rift.adapters.lsp')
local async = require('rift.async')
local config = require('rift.config')
local container = require('rift.container')
local docker = require('rift.docker')
local guard = require('rift.lsp.guard')
local languages = require('rift.languages')
local locations = require('rift.lsp.locations')
local log = require('rift.log')
local lsp = require('rift.lsp')
local provision = require('rift.provision')
local remote = require('rift.remote')
local run = require('rift.run')
local usage = require('rift.usage')
local volume = require('rift.volume')
local worktree = require('rift.worktree')

local M = {}

--- Marker files that stand in for `languages.enabled` when `.rift.json`
--- does not list any. Order is fixed so a polyglot project attaches its
--- servers in the same order every time. A language rift has no adapter for
--- yet resolves to an empty server list and costs nothing.
---
--- `weak` markers count only beside a source file of the language: plenty
--- of Python and JavaScript projects keep a `Makefile` of tasks.
local MARKERS = {
  { language = 'python', files = { 'pyproject.toml', 'setup.py', 'requirements.txt' } },
  { language = 'go', files = { 'go.mod' } },
  { language = 'javascript', files = { 'package.json' } },
  { language = 'rust', files = { 'Cargo.toml' } },
  {
    language = 'c',
    files = { 'CMakeLists.txt', 'meson.build', 'compile_commands.json' },
    weak = { 'Makefile' },
    sources = { 'c', 'h', 'cc', 'cpp', 'cxx', 'hh', 'hpp', 'hxx' },
  },
}

--- Directories below the root that hold someone else's project, not this
--- one's: a `package.json` under `node_modules/` says nothing about the
--- project. Hidden directories (`.git`, `.venv`) are skipped as well.
local MARKER_SKIP = { node_modules = true, target = true, vendor = true }

--- A server exiting non-zero usually means its app container went away, so
--- one reconnect is worth trying. A server that is simply broken would
--- otherwise be relaunched forever.
local RETRY_WINDOW_MS = 60000
local MAX_RETRIES = 3

--- `{ cfg, app, root, snapshot? }` while bound, `nil` otherwise. `snapshot` is
--- the id of the image `:RiftSnapshot` committed from the app container, while
--- the servers run from it: `app.image` is that image then, and `app.id` is
--- still the container's own.
local state = nil

--- Session operations waiting to run, and whether one is running now.
---@type { key: string?, fn: fun(), dones: fun(ok: boolean, err: string?)[] }[]
local queue = {}
local running = false

--- Take the next queued operation, if any, and run it as a background task.
local function run_next()
  local item = table.remove(queue, 1)
  if not item then
    running = false
    return
  end

  running = true
  -- Everything one operation has to say arrives as one notification.
  log.batch()
  async.run(item.fn, function(ok, err)
    if not ok and #item.dones == 0 then
      log.error('rift: ' .. tostring(err))
    end
    log.flush()
    for _, done in ipairs(item.dones) do
      done(ok, err)
    end
    run_next()
  end)
end

--- Run `fn` in the background, after any session operation already running.
---
--- Every command, the startup connect and the reconnect after a server
--- exits go through here. The docker calls inside yield to the editor, so
--- Neovim stays usable while rift connects -- which also means a second
--- operation could start halfway through the first, over the same binding.
--- Running them one at a time is what keeps `state` consistent.
---
--- `key` coalesces: an operation already waiting under the same key is not
--- queued twice, and every caller's `done` still hears how it went.
---@param key string?
---@param fn fun()
---@param opts { done: fun(ok: boolean, err: string?)?, waiting: string? }?
function M.enqueue(key, fn, opts)
  opts = opts or {}

  if key then
    for _, item in ipairs(queue) do
      if item.key == key then
        item.dones[#item.dones + 1] = opts.done
        return
      end
    end
  end

  queue[#queue + 1] = { key = key, fn = fn, dones = { opts.done } }
  if running then
    if opts.waiting then
      -- Said now, not held into the running operation's summary.
      log.progress(opts.waiting)
    end
    return
  end
  run_next()
end

--- Whether a session operation is running or waiting to.
---@return boolean
function M.busy()
  return running or #queue > 0
end

-- Assigned at the bottom of this file, once `M.on_server_exit` exists:
-- `lsp` reports exits through that hook rather than requiring this module.

local function new_retry()
  return { count = 0, first = 0, exhausted = false }
end

local retry = new_retry()
local reconnect_timer = nil

--- Debounce before reconnecting after a server exit. A restart takes several
--- clients down at once and they should cost one reconnect between them.
--- A function so tests can shorten it.
---@return integer milliseconds
function M.reconnect_delay()
  return 2000
end

--- How long `disconnect` waits for tooling containers to go away on their
--- own before forcing them. M0 measured 130 ms from stdin close to exit, so
--- this is slack, not an expectation. A function so tests can shorten it.
---@return integer milliseconds
function M.shutdown_timeout()
  return 5000
end

--- The current binding, or nil. Read by `:checkhealth` and the commands.
---@return table? `{ cfg, app, root, snapshot? }`
function M.current()
  return state
end

--- Whether `pid` is alive on this host. Only `ESRCH` proves it is gone:
--- `EPERM` means the process exists and belongs to somebody else, which is
--- not a licence to remove its container.
---@param pid integer
---@return boolean
local function pid_alive(pid)
  local ok, res, err = pcall(vim.uv.kill, pid, 0)
  if not ok then
    return false
  end
  if res == 0 then
    return true
  end
  return type(err) == 'string' and err:match('^EPERM') ~= nil
end

--- Delete the env files of every container `root` was bound to before
--- `app`. Each is a copy of that container's environment, secrets included,
--- and nothing will read it again: a container reads its env file only when
--- it starts, and every start from here on is against `app`.
---
--- Nothing here writes `app`'s own files. Each server's is written by its
--- own `run.argv` when it attaches, and a server that is already running
--- never reads its file again -- its container's environment cannot change
--- without the container id changing too.
---
--- Keeps whatever belongs to `app` and removes everything else, rather than
--- only the id `.rift.json` last recorded, so it holds however the change was
--- noticed: a restart, a `:RiftInit` to another container, or another Neovim
--- that updated the file first.
---@param root string
---@param app table
local function prune_env(root, app)
  local dir = run.env_dir(root)
  local keep = vim.fs.basename(run.env_dir(root, app.id))
  for name in vim.fs.dir(dir) do
    if name ~= keep then
      vim.fn.delete(dir .. '/' .. name, 'rf')
    end
  end
end

--- Drop the host cache of files fetched out of an image that is no longer
--- the one bound. Those files were immutable for that image ID and are dead
--- weight once it changes.
---@param image string?
local function evict_file_cache(image)
  if not image or image == '' then
    return
  end
  -- `remote` owns the layout; ask it rather than rebuilding the path here.
  local dir = remote.cache_dir({ image = image })
  if vim.fn.isdirectory(dir) == 1 then
    vim.fn.delete(dir, 'rf')
    log.debug('rift: dropped cached container files for ' .. image)
  end
end

--- Drop a reconnect that has not fired yet. Disconnecting must not leave a
--- timer behind that would attach again a moment later.
local function cancel_reconnect()
  local timer = reconnect_timer
  reconnect_timer = nil
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

--- How long to wait before starting `docker events` again after it exits.
--- A function so tests can shorten it.
---@return integer milliseconds
function M.watch_restart_delay()
  return 5000
end

--- The `docker events` process following the bound container, or nil:
--- `{ cfg, id, root, handle?, debounce?, restart?, exits }`. `handle` is nil
--- while a restart is waiting; `exits` holds when it has exited lately.
local watcher = nil

local WATCH_GROUP = 'rift.watch'

--- Whether the container is being watched for a stop or a removal.
---@return boolean
function M.watching()
  return watcher ~= nil and watcher.handle ~= nil
end

--- Stop a timer without leaving it to fire, or to leak.
---@param timer uv.uv_timer_t?
local function drop_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

--- Stop watching. The process is killed rather than left to notice: Neovim
--- does not reap its children on exit, and a `docker events` that is never
--- read again would outlive it.
function M.unwatch()
  local w = watcher
  watcher = nil
  pcall(vim.api.nvim_del_augroup_by_name, WATCH_GROUP)
  if not w then
    return
  end
  drop_timer(w.debounce)
  drop_timer(w.restart)
  if w.handle then
    pcall(w.handle.kill, w.handle, 15)
  end
end

--- One `die` or `destroy` on the bound container. A recreate says both, a
--- moment apart, and the replacement is not there yet: wait, then connect
--- once, which resolves whatever the container is by then.
---@param w table
---@param action string
local function on_container_event(w, action)
  if watcher ~= w or (action ~= 'die' and action ~= 'destroy') or w.debounce then
    return
  end
  log.debug(string.format('rift: container %s reported %s', w.id, action))
  w.debounce = vim.defer_fn(function()
    w.debounce = nil
    if watcher ~= w then
      return
    end
    M.enqueue('connect:' .. w.root, function()
      M.connect(w.root)
    end)
  end, M.reconnect_delay())
end

local start_watcher

--- The events process ended. The daemon restarting, or the CLI being
--- killed, both end up here; a few restarts are worth trying and then it is
--- not worth a loop.
---@param w table
---@param code integer?
---@param detail string
local function on_watcher_exit(w, code, detail)
  if watcher ~= w then
    return
  end
  w.handle = nil
  log.debug(string.format('rift: docker events exited (%s): %s', tostring(code), vim.trim(detail)))

  local now = vim.uv.now()
  w.exits = vim.tbl_filter(function(at)
    return now - at <= RETRY_WINDOW_MS
  end, w.exits)
  w.exits[#w.exits + 1] = now

  if #w.exits >= MAX_RETRIES then
    M.unwatch()
    log.warn('rift: not watching the container for changes; run :RiftConnect after a recreate')
    return
  end

  w.restart = vim.defer_fn(function()
    w.restart = nil
    start_watcher(w)
  end, M.watch_restart_delay())
end

---@param w table
start_watcher = function(w)
  if watcher ~= w then
    return
  end
  local handle, err = docker.events(w.cfg, w.id, function(action)
    on_container_event(w, action)
  end, function(code, stderr)
    on_watcher_exit(w, code, stderr)
  end)
  if not handle then
    on_watcher_exit(w, nil, err or '')
    return
  end
  w.handle = handle
end

--- Watch `app` for a stop or a removal, so a container that is recreated
--- under a running session is noticed at once. A server exiting is the other
--- way it is noticed, but a tooling container that joined the old container's
--- network namespace keeps that alive, and never exits.
---
--- Idempotent for the container already watched. Anything else replaces the
--- watcher, and a watcher that gave up starts again with a fresh budget.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
function M.watch(cfg, app, root)
  if watcher and watcher.id == app.id and watcher.root == root then
    watcher.cfg = cfg
    return
  end
  M.unwatch()

  watcher = { cfg = cfg, id = app.id, root = root, exits = {} }
  -- Neovim leaves its children running on exit. Killing one is instant, so
  -- unlike stopping the servers it costs the quit nothing.
  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = vim.api.nvim_create_augroup(WATCH_GROUP, { clear = true }),
    callback = function()
      M.unwatch()
    end,
  })
  start_watcher(watcher)
end

--- Servers rift is about to stop on purpose, and until when. A stopped
--- server exits 143, which is indistinguishable from a crash at the
--- `on_exit` callback; without this a `docker compose restart` would spend
--- a retry every time and a few of them would trip the cap. Entries are
--- consumed by the exit they predict and expire if it never comes.
local expected_exit = {}
local EXPECTED_EXIT_MS = 10000

--- Stop one client rift attached, on purpose. `lsp.detach` closes stdin,
--- which is what kills its tooling container.
---
--- The `expected_exit` marking and the detach belong together: a detach that
--- skips it spends a retry from the reconnect budget on an exit rift asked
--- for, and a few of those trip `MAX_RETRIES`. Both callers -- tearing a
--- session down, and dropping a server that left the desired set -- go
--- through here so there is only one place to forget it.
---@param name string
local function stop_client(name)
  expected_exit[name] = vim.uv.now() + EXPECTED_EXIT_MS
  lsp.detach(name)
end

--- Stop every client rift attached.
---@return string[] stopped
local function stop_clients()
  local names = lsp.attached_servers()
  for _, name in ipairs(names) do
    stop_client(name)
  end
  return names
end

--- The directories marker files are looked for in: the root, and each
--- directory directly below it. The root is the nearest `.rift.json`, `.git`
--- or compose file, which in a monorepo sits above `backend/pyproject.toml`.
---@param root string
---@return string[]
local function marker_dirs(root)
  local dirs = { root }
  for name, kind in vim.fs.dir(root) do
    if kind == 'directory' and not MARKER_SKIP[name] and not name:match('^%.') then
      dirs[#dirs + 1] = root .. '/' .. name
    end
  end
  return dirs
end

--- Whether `dir` holds a file with one of `extensions`.
---@param dir string
---@param extensions string[]
---@return boolean
local function has_source(dir, extensions)
  for name, kind in vim.fs.dir(dir) do
    if kind == 'file' and vim.tbl_contains(extensions, name:match('%.(%w+)$')) then
      return true
    end
  end
  return false
end

---@param marker table an entry of `MARKERS`
---@param dir string
---@return boolean
local function marker_in(marker, dir)
  for _, file in ipairs(marker.files) do
    if vim.fn.filereadable(dir .. '/' .. file) == 1 then
      return true
    end
  end
  for _, file in ipairs(marker.weak or {}) do
    if vim.fn.filereadable(dir .. '/' .. file) == 1 and has_source(dir, marker.sources) then
      return true
    end
  end
  return false
end

--- Languages to attach servers for: `languages.enabled` from `.rift.json`
--- if set, else inferred from marker files in the project root or one
--- directory below it.
---@param cfg table
---@param root string
---@return string[]
function M.languages(cfg, root)
  local enabled = vim.tbl_get(cfg, 'languages', 'enabled')
  if vim.islist(enabled) and #enabled > 0 then
    return vim.deepcopy(enabled)
  end

  local dirs = marker_dirs(root)
  local found = {}
  for _, marker in ipairs(MARKERS) do
    for _, dir in ipairs(dirs) do
      if marker_in(marker, dir) then
        found[#found + 1] = marker.language
        break
      end
    end
  end
  return found
end

--- Every server rift could attach for this project, decided without asking
--- a container or this Neovim: each language's candidates, plus any server
--- `.rift.json` names.
---
--- What the startup hold covers. It runs before the user's config has
--- enabled anything, so it must not call `adapters.detect` (memoised: it
--- would record "nothing enabled" for the session) or `adapters.select`
--- (which may run a probe container). Naming too many is safe -- connect
--- releases whatever it does not attach -- and naming too few is not.
---@param cfg table
---@param root string
---@return string[]
function M.manageable_servers(cfg, root)
  local names, seen = {}, {}
  for _, lang in ipairs(M.languages(cfg, root)) do
    local servers = vim.list_extend(adapters.candidates(lang), adapters.configured(cfg, lang) or {})
    for _, name in ipairs(servers) do
      if not seen[name] then
        seen[name] = true
        names[#names + 1] = name
      end
    end
  end
  return names
end

--- Languages whose selection has been reported this session, so a decision
--- is explained once rather than on every `:RiftConnect`. Cleared by
--- `disconnect`, which is the user asking for the whole thing again.
--- `NO_LANGUAGE` records the warning that none was detected.
local reported = {}

--- The `reported` key for "no language detected": not a language name.
local NO_LANGUAGE = false

--- Say that nothing will attach because no language was detected.
---
--- Without it a project whose markers rift does not find connects without a
--- word and attaches nothing, which looks like rift is broken; only
--- `:checkhealth rift.lsp` said so before.
---@param root string
local function report_no_language(root)
  if reported[NO_LANGUAGE] then
    return
  end
  reported[NO_LANGUAGE] = true

  log.warn(
    string.format('rift: no language detected in %s; set `languages.enabled` in .rift.json', root)
  )
end

--- Say what the one-primary rule dropped, and why it is missing.
---
--- Silently dropping a server the developer enabled is worse than attaching
--- two of them, because nothing says where it went. Reported once per
--- language per session: the message is about a config that does not change
--- while Neovim runs, and `connect` may run many times.
---@param lang string
---@param decision rift.lsp.Decision
local function report_selection(lang, decision)
  if #decision.passed_over == 0 or reported[lang] then
    return
  end
  reported[lang] = true

  log.warn(
    string.format(
      'rift: attaching %s for %s, not %s. Two type checkers on one buffer publish '
        .. 'contradictory diagnostics over each other, so rift runs the '
        .. 'highest-priority one. To run them all anyway, say so in .rift.json -- an '
        .. 'explicit list is a decision rift does not second-guess: %s',
      decision.primary,
      lang,
      table.concat(decision.passed_over, ', '),
      adapters.explicit_list(lang, decision)
    )
  )
end

--- Languages whose own warnings have been said this session. Cleared by
--- `disconnect`, like `reported`.
local reported_warnings = {}

--- Say what a language warns about for this project: today, JavaScript
--- dependencies baked into an image that does not mount the project, and a
--- Rust toolchain file naming a toolchain the image does not have.
---
--- Once per language per session, for the reason `report_selection` gives:
--- it is about the shape of the project and its container, and `connect`
--- runs again for every restart and every server that exits.
---
--- Marked only once something was said, as `report_selection` does: a
--- container recreated mid-session can take on the problem, and the connect
--- that follows must still say so. Asking again costs nothing, because the
--- resolution under it is memoised per container.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@param lang string
local function report_warnings(cfg, app, root, lang)
  if reported_warnings[lang] then
    return
  end

  local warnings = languages.warnings(cfg, app, root, lang)
  if #warnings == 0 then
    return
  end
  reported_warnings[lang] = true

  for _, w in ipairs(warnings) do
    log.warn(string.format('rift: %s. To fix: %s.', w.message, table.concat(w.advice, ', ')))
  end
end

--- Languages whose rule has explained its choice this session. Cleared by
--- `disconnect`, like `reported`.
local reported_notes = {}

--- Say what a language's own rule had to say about the servers it chose:
--- today, JavaScript explaining why a project gets `ts_ls`, or gets nothing.
---
--- Once per language per session, for the reason `report_selection` gives,
--- and marked only once something was said.
---@param lang string
---@param decision rift.lsp.Decision
local function report_note(lang, decision)
  local note = decision.note
  if not note or reported_notes[lang] then
    return
  end
  reported_notes[lang] = true

  local msg = 'rift: ' .. note.message .. '.'
  if note.advice and #note.advice > 0 then
    msg = msg .. ' To fix: ' .. table.concat(note.advice, ', ') .. '.'
  end
  if note.level == 'warn' then
    log.warn(msg)
  else
    log.info(msg)
  end
end

--- Foreign servers already warned about this session, by name. Cleared by
--- `disconnect`, like `reported`.
local reported_foreign = {}

--- The autocmd group that watches for foreign servers while bound.
local FOREIGN_GROUP = 'rift.foreign'

--- Warn about a type checker running from the host beside rift's servers.
---
--- rift never disables a server it did not attach, so a host `pyright`
--- enabled beside rift's `ty` keeps publishing diagnostics resolved against
--- the host, where the container's dependencies are not. Only a server rift
--- has a primary adapter for is warned about: a linter needs the
--- dependencies far less, and a server rift does not know (Copilot, a spell
--- checker) may need nothing at all. `:checkhealth rift.lsp` lists those.
---@param filter { bufnr: integer?, client_id: integer? }?
local function report_foreign(filter)
  if not state then
    return
  end

  for _, f in ipairs(lsp.foreign_clients(state.cfg, state.root, filter)) do
    if f.adapter and adapters.is_primary(f.adapter) and not reported_foreign[f.name] then
      reported_foreign[f.name] = true
      log.warn(
        string.format(
          'rift: %s is also attached to %s buffers in this project, running on the host (%s), '
            .. "where the container's dependencies are not, beside rift's %s. Stop enabling it "
            .. 'in this project (see :h rift-faq), or add it to adapters.lsp.servers.%s in '
            .. '.rift.json to run it in the container.',
          f.name,
          table.concat(f.filetypes, '/'),
          docker.describe(f.cmd),
          table.concat(f.alongside, ', '),
          (f.adapter.languages or {})[1] or '<language>'
        )
      )
    end
  end
end

--- The servers the enabled languages ask for, deduplicated, in language
--- order. One adapter can serve two languages (`clangd` is both C and C++),
--- so a name is attached once however many times it is asked for.
---
--- For `:RiftUpdate`, which needs the whole set. A connect chooses per
--- language instead (`ensure_servers`).
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return string[] names
---@return table<string, boolean> set
function M.desired_servers(cfg, app, root)
  local names, set = {}, {}

  for _, lang in ipairs(M.languages(cfg, root)) do
    local decision = adapters.select(cfg, lang, { app = app, root = root })
    for _, server in ipairs(decision.servers) do
      if not set[server] then
        set[server] = true
        names[#names + 1] = server
      end
    end
  end

  return names, set
end

--- Make the running set of servers match what the project asks for.
---
--- Not "attach what is missing": a server that has dropped out of the
--- desired set -- because `.rift.json` changed, or because `:RiftInit` was
--- re-run after the user enabled a different one -- has to go, or it keeps
--- answering on the buffer with a tooling container still up, and
--- `:checkhealth rift.lsp` reports it as healthy because the per-server
--- checks walk the desired set and never see it.
---
--- **Each language on its own**, in a task of its own: it chooses its
--- servers, then attaches them. A choice may ask the image -- JavaScript's
--- TypeScript probe decides between `tsc` and `ts_ls`, 300-400 ms -- and
--- when every language chose first and attached after, a Python server in
--- the same project waited for that question about TypeScript.
---
--- Detach before attach, still: a server being replaced by another for the
--- same filetype would otherwise leave two clients on the buffer for the
--- window in between. A server that no language wants any more goes as soon
--- as every enabled language it serves has chosen -- for `pyright` replaced
--- by `ty`, when Python has, before `ty` attaches. Waiting for those
--- languages and no others keeps one that serves two (`clangd`, for C and
--- C++) from being stopped by the first to drop it while the second still
--- wants it.
---
--- A server whose client is already up costs one `get_clients` call; only a
--- missing one pays for the toolchain probe and the cache stat inside
--- `lsp.attach`.
---
--- The servers a language attaches attach **side by side** too: one
--- server's probes and downloads do not wait for another's, and the startup
--- hold on each is released as soon as its own attach is done. Only that
--- first half of an attach waits on anything; the half that registers the
--- config, records it in `lsp.attached` and starts clients on open buffers
--- never yields, so no two attaches are ever in it at once. Questions two of
--- them would ask the same image, and rift's Node they would both install,
--- are asked and installed once (`async.exclusive`).
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return integer attached
---@return integer detached
local function ensure_servers(cfg, app, root)
  local langs = M.languages(cfg, root)
  if #langs == 0 then
    report_no_language(root)
  end

  local enabled, chosen, wanted = {}, {}, {}
  for _, lang in ipairs(langs) do
    enabled[lang] = true
  end

  --- Whether every enabled language `name` serves has chosen, so that none
  --- of them can still ask for it.
  local function settled(name)
    local adapter = adapters.get(name)
    for _, lang in ipairs(adapter and adapter.languages or {}) do
      if enabled[lang] and not chosen[lang] then
        return false
      end
    end
    return true
  end

  local detached = 0
  local function detach_unwanted()
    -- `attached_servers` returns a fresh list, so detaching while walking it
    -- is safe; and `lsp.detach` forgets a server before it yields, so a
    -- second language walking it meanwhile does not stop one twice.
    for _, name in ipairs(lsp.attached_servers()) do
      if not wanted[name] and settled(name) then
        -- A container vanishing from `docker ps` with nothing said about it
        -- is the kind of thing that gets reported as a crash.
        log.info(
          string.format('rift: %s is no longer configured for this project; stopping it', name)
        )
        stop_client(name)
        -- For good, unlike a restart: the user's own server takes its buffers.
        guard.hand_back({ name })
        detached = detached + 1
      end
    end
  end

  -- A running client is not enough to skip a server. Neovim knows clients
  -- and configs by name alone, so a config written after rift connected
  -- replaces rift's `cmd` without a word, and the next buffer of that
  -- filetype starts the host server instead. Attaching again puts rift's
  -- config back; `lsp.attach` then stops whichever client is not rift's.
  --
  -- Nor is it enough when the server was started from a `.rift.json` that
  -- has since changed: its settings, version, `run`/`docker` flags and
  -- language block are read once, at attach. A `settings`-only change could
  -- go out as `workspace/didChangeConfiguration` instead of a restart; not
  -- worth a second path yet.
  local function needs_attach(server)
    local owned, registered = lsp.owns_config(server)
    local up = lsp.is_running(server) and owned
    if up and (lsp.attached[server] or {}).fingerprint ~= lsp.fingerprint(cfg, app, server) then
      log.info(
        string.format('rift: restarting %s: its configuration in .rift.json changed', server)
      )
      stop_client(server)
      up = false
    end
    if not up and not owned and vim.tbl_contains(lsp.attached_servers(), server) then
      log.warn(
        string.format(
          'rift: `%s` was configured again after rift connected, so Neovim would start `%s` '
            .. "instead of rift's container; restoring rift's config",
          server,
          docker.describe(registered)
        )
      )
    end
    return not up
  end

  -- One adapter can serve two languages (`clangd` is both C and C++): the
  -- first language to ask for it attaches it, once.
  local claimed = {}

  local function language(lang)
    local decision = adapters.select(cfg, lang, { app = app, root = root })
    report_selection(lang, decision)
    report_note(lang, decision)

    local mine = {}
    for _, server in ipairs(decision.servers) do
      wanted[server] = true
      if not claimed[server] then
        claimed[server] = true
        mine[#mine + 1] = server
      end
    end
    chosen[lang] = true
    detach_unwanted()

    local attaches = {}
    for _, server in ipairs(mine) do
      if needs_attach(server) then
        attaches[#attaches + 1] = function()
          return lsp.attach(cfg, app, root, server)
        end
      end
    end

    local attached = 0
    for _, result in ipairs(async.join(attaches)) do
      if result[1] then
        attached = attached + 1
      end
    end

    -- After its own attaches: a language's warnings rest on its resolution,
    -- which may ask the image (Rust's toolchain), and its servers should not
    -- wait for that. An attach has asked it already, so this costs nothing
    -- then.
    report_warnings(cfg, app, root, lang)
    return attached
  end

  -- The servers of a language no longer enabled at all wait for nobody.
  detach_unwanted()

  local tasks = {}
  for i, lang in ipairs(langs) do
    tasks[i] = function()
      return language(lang)
    end
  end

  local attached = 0
  for _, result in ipairs(async.join(tasks)) do
    attached = attached + result[1]
  end

  return attached, detached
end

--- What rift's language servers and debug containers have mounted, for the
--- shim to find a file at a path only they have.
---@return table[]
local function tooling_mounts()
  return vim.list_extend(lsp.tooling_mounts(), require('rift.dap').tooling_mounts())
end

--- Take up a binding: install the out-of-mount shim and attach every server
--- the enabled languages ask for.
---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return integer attached
function M.bind(cfg, app, root)
  state = { cfg = cfg, app = app, root = root }
  retry = new_retry()

  remote.setup(cfg, app, root, tooling_mounts)
  require('rift.dap').setup()

  -- Which paths rift's servers answer, and from which container, so
  -- `remote` can tell a container's file from a host one at the same path,
  -- and find one only the server's container has. `state.cfg` is read on
  -- each attach: a reconnect replaces it.
  locations.setup(function(client)
    return state ~= nil and lsp.owns_cmd(state.cfg, client.config.cmd)
  end, function(file, client)
    remote.expect(file, run.name_of(client.config.cmd))
  end)

  -- A server the user's config enables after this connect decided without
  -- it -- a config that enables on the first `FileType`, say.
  guard.on_enable(M.on_user_enable)

  -- A foreign server that starts after connect -- enabled on a later
  -- `FileType`, say -- is only seen when it attaches.
  vim.api.nvim_create_autocmd('LspAttach', {
    group = vim.api.nvim_create_augroup(FOREIGN_GROUP, { clear = true }),
    callback = function(ev)
      report_foreign({ bufnr = ev.buf, client_id = ev.data and ev.data.client_id })
    end,
  })

  local attached = ensure_servers(cfg, app, root)
  M.watch(cfg, app, root)

  log.debug(string.format('rift: bound %s to %s (%d servers)', root, app.name, attached))
  return attached
end

--- The user's config enabled `names` after rift connected. If one is a
--- candidate for a language of this project that `.rift.json` does not name
--- servers for, the choice is made again, in the background.
---
--- Not `ensure_servers` straight away: the user's call is still running, and
--- several arrive together (`guard.on_enable` already folds a burst), and
--- the work goes through the queue like every other session operation.
---@param names string[]
function M.on_user_enable(names)
  if not state then
    return
  end

  local langs = M.languages(state.cfg, state.root)
  for _, name in ipairs(names) do
    local adapter = adapters.get(name)
    for _, lang in ipairs(adapter and adapter.languages or {}) do
      if vim.tbl_contains(langs, lang) and not adapters.configured(state.cfg, lang) then
        local root = state.root
        M.enqueue('redetect:' .. root, function()
          M.redetect(root)
        end)
        return
      end
    end
  end
end

--- Choose the servers again, now that the user's config has enabled one rift
--- did not see at connect, and make the running set match.
---
--- Detection is memoised for the session, so it is forgotten first; the
--- guard knows which enables were the user's, so rift's own enable of the
--- server it runs is not read back as a choice. `ensure_servers` then stops
--- what dropped out and attaches what came in, which is also what happens
--- when `.rift.json` changes.
---@param root string
function M.redetect(root)
  if not state or state.root ~= root then
    return
  end
  local cfg, app = state.cfg, state.app

  local before = lsp.attached_servers()
  adapters.forget()
  for _, lang in ipairs(M.languages(cfg, root)) do
    if not adapters.configured(cfg, lang) then
      local decision = adapters.select(cfg, lang, { app = app, root = root })
      if decision.source == 'enabled' then
        local added, dropped = {}, {}
        for _, name in ipairs(decision.servers) do
          if not vim.tbl_contains(before, name) then
            added[#added + 1] = name
          end
        end
        for _, name in ipairs(before) do
          local adapter = adapters.get(name)
          local serves = adapter and vim.tbl_contains(adapter.languages or {}, lang)
          if serves and not vim.tbl_contains(decision.servers, name) then
            dropped[#dropped + 1] = name
          end
        end

        if #added > 0 and #dropped > 0 then
          log.info(
            string.format(
              'rift: your config enabled %s after rift connected; switching %s from %s to %s',
              table.concat(added, ', '),
              lang,
              table.concat(dropped, ', '),
              table.concat(decision.servers, ', ')
            )
          )
        elseif #added > 0 then
          log.info(
            string.format(
              'rift: your config enabled %s after rift connected; '
                .. 'running it in the container for %s',
              table.concat(added, ', '),
              lang
            )
          )
        end
      end
    end
  end

  ensure_servers(cfg, app, root)
end

---@class rift.session.Container
---@field id string
---@field name string
---@field session string the `rift.session` label, verbatim
---@field pid integer? the pid at the front of that label, when there is one
---@field kind string the `rift.kind` label; `''` from an older rift
---@field host string the `rift.host` label; `''` from an older rift
---@field foreign boolean started from another host: nothing here can tell
---  whether its Neovim is alive, so it is never touched
---@field alive boolean whether that Neovim is still running
---@field mine boolean whether that Neovim is this one

--- Every tooling container running for this project, whoever started it,
--- with the Neovim session each belongs to. Found by label, so nothing else
--- on the daemon is ever considered. `opts.kind` narrows it to one
--- `rift.kind`.
---
--- `reap` removes the ones whose Neovim is gone; `:checkhealth rift` counts
--- them without touching anything. Both need the same facts, and the
--- liveness rule (see `pid_alive`) is subtle enough to have one home.
---@param cfg table
---@param root string
---@param opts { kind: string? }?
---@return rift.session.Container[]
function M.containers(cfg, root, opts)
  local filters = { 'label=rift.project=' .. root }
  if opts and opts.kind then
    filters[#filters + 1] = 'label=rift.kind=' .. opts.kind
  end
  local rows = docker.ps(cfg, {
    filters = filters,
    -- Kind and host last: a row from an older rift, without them, still
    -- reads the first three the same way.
    fields = {
      '.ID',
      '.Label "rift.session"',
      '.Names',
      '.Label "rift.kind"',
      '.Label "rift.host"',
    },
  })

  local session_label = run.session_label()
  local this_host = vim.uv.os_gethostname()
  local out = {}

  for _, row in ipairs(rows) do
    local id, label, name, kind, host = row[1], row[2], row[3], row[4], row[5]
    -- `<pid>-<nonce>`, or a bare pid from an older rift.
    local pid = tonumber(label:match('^(%d+)%-%x+$') or label:match('^(%d+)$'))
    local mine = label == session_label
    -- No host label: an older rift, which only ever ran on this host.
    local foreign = host ~= '' and host ~= this_host

    local alive
    if mine then
      alive = true
    elseif foreign then
      -- Its pid means nothing here. `foreign` is what keeps it from `reap`.
      alive = false
    elseif pid == vim.fn.getpid() and label ~= tostring(pid) then
      -- This pid under another session's nonce: the pid came round again
      -- (a reboot, another pid namespace), and the Neovim that labelled the
      -- container is not this one.
      alive = false
    else
      -- An unlabelled or unparseable session is treated as dead: rift wrote
      -- the label, so a container carrying the project label without one is
      -- not something a live session is using.
      alive = pid ~= nil and pid_alive(pid)
    end

    out[#out + 1] = {
      id = id,
      name = name,
      session = label,
      pid = pid,
      kind = kind,
      host = host,
      foreign = foreign,
      mine = mine,
      alive = alive,
    }
  end

  return out
end

--- Remove tooling containers left behind by a Neovim that died without
--- closing its pipes. Targeted by label, so nothing else on the daemon is
--- ever touched -- and never a container whose session pid is still alive:
--- that is another Neovim working on the same project. Nor one started from
--- another host sharing the daemon, whose pids this host cannot check.
---@param cfg table
---@param root string
---@return integer removed
function M.reap(cfg, root)
  local removed = 0

  for _, c in ipairs(M.containers(cfg, root)) do
    if c.foreign then
      log.debug(
        string.format('rift: leaving %s alone; it was started from host %s', c.name, c.host)
      )
    elseif c.alive then
      if not c.mine then
        log.debug(
          string.format('rift: leaving %s alone; session %s is still running', c.name, c.session)
        )
      end
    else
      docker.run(cfg, { 'rm', '-f', c.id })
      removed = removed + 1
      log.debug(
        string.format('rift: removed stray container %s from dead session %s', c.name, c.session)
      )
    end
  end

  return removed
end

--- The `docker commit --change` line that labels an image. The value is
--- quoted the way a Dockerfile reads it: a path with a space, a quote or a
--- `$` in it would otherwise end early or be expanded.
---@param key string
---@param value string
---@return string
local function label_change(key, value)
  return string.format('LABEL "%s"="%s"', key, (value:gsub('[\\"$]', '\\%0')))
end

--- `docker image ls` prints `sha256:<hex>`, and `podman` the bare hex; a
--- commit answers the same way, so compare without the prefix.
---@param id string
---@return string
local function bare_id(id)
  return (id:gsub('^sha256:', ''))
end

--- The images `:RiftSnapshot` committed for this project, by id: found by
--- label, so nothing else on the daemon is ever considered.
---@param cfg table
---@param root string
---@return string[]
function M.snapshots(cfg, root)
  local out, code = docker.run(cfg, {
    'image',
    'ls',
    '--no-trunc',
    '--filter',
    'label=rift.project=' .. root,
    '--filter',
    'label=rift.snapshot=true',
    '--format',
    '{{.ID}}',
  })
  if code ~= 0 then
    return {}
  end
  local ids = {}
  for id in vim.gsplit(vim.trim(out), '\n', { plain = true, trimempty = true }) do
    ids[#ids + 1] = vim.trim(id)
  end
  return ids
end

--- Remove this project's snapshot images, except `keep`. The servers that
--- ran from one are on their way out when this is called, and an image a
--- container was created from cannot be removed: wait for those to be gone
--- first. A removal that still fails is left for the next `:RiftSnapshot` or
--- `:RiftCleanup`.
---@param cfg table
---@param root string
---@param keep string? the snapshot in use
---@return integer removed
local function remove_snapshots(cfg, root, keep)
  local removed = 0
  for _, id in ipairs(M.snapshots(cfg, root)) do
    if not (keep and bare_id(id) == bare_id(keep)) then
      async.wait(M.shutdown_timeout(), function()
        return #docker.ps(
            cfg,
            { fields = { '.ID' }, all = true, filters = { 'ancestor=' .. id } }
          ) == 0
      end, 250)
      local _, code, stderr = docker.run(cfg, { 'image', 'rm', id })
      if code == 0 then
        removed = removed + 1
      else
        log.debug(string.format('rift: could not remove snapshot %s: %s', id, vim.trim(stderr)))
      end
    end
  end
  return removed
end

--- The everyday verb. Re-resolve the bound container, notice a restart or a
--- rebuild, put back any server that is not running, and clear away strays.
--- Idempotent: calling it twice in a row does nothing the second time.
---@param root string? defaults to the current buffer's project root
---@param opts { retry: boolean? }? `retry` marks the reconnect
---       `on_server_exit` schedules; every other caller is the user asking.
---@return boolean ok
function M.connect(root, opts)
  root = root or config.root()
  opts = opts or {}

  local cfg = config.load(root)
  if not cfg then
    return false
  end

  local stored = cfg.container or {}
  if not (stored.compose_service or stored.name or stored.id) then
    log.error('rift: not initialised; run :RiftInit')
    return false
  end

  local remote_engine = docker.remote(cfg)
  if remote_engine then
    log.error(remote_engine)
    return false
  end

  local drift = volume.drift(cfg)
  if drift and not reported_notes[drift] then
    reported_notes[drift] = true
    log.warn(drift)
  end

  local app, err = container.resolve(cfg, root)
  if not app then
    -- Leave the clients alone: a server that can no longer reach its
    -- container exits on its own and comes back through `on_server_exit`.
    log.error((err and err.message) or 'rift: could not resolve the bound container')
    return false
  end

  -- A different root means the user moved to another project. Phase 1 holds
  -- one binding, so the old one goes.
  if state and state.root ~= root then
    log.info('rift: rebinding from ' .. state.root .. ' to ' .. root)
    stop_clients()
    remote.teardown()
    locations.teardown()
    guard.on_enable(nil)
    state = nil
  end

  -- The servers run from the snapshot `:RiftSnapshot` made of this container
  -- until the container is replaced: a snapshot is that container's writable
  -- layer, and means nothing to another. `real_image` is what the container
  -- was created from, and the only image `.rift.json` ever records.
  local real_image = app.image
  local snapshot = state and state.snapshot or nil
  if snapshot and state.app.id ~= app.id then
    log.info(string.format('rift: `%s` was recreated; its snapshot no longer applies', app.name))
    snapshot = nil
  end
  if snapshot then
    app.image = snapshot
  end

  -- Compare against what the servers were started from. While bound that is
  -- the live container, not the file: `:RiftInit <other>`, or another
  -- Neovim that noticed a recreated container first, has already written
  -- the new id there, and the file would say nothing changed while every
  -- server still runs in the old container's namespaces.
  local live = state and state.app or nil
  local rebuilt = (live and live.image ~= app.image)
    or (not live and stored.image ~= nil and stored.image ~= app.image)
  local restarted = (live and live.id ~= app.id)
    or (not live and stored.id ~= nil and stored.id ~= app.id)

  if rebuilt then
    -- Those files came out of layers the bound image no longer has.
    evict_file_cache((live and live.image) or stored.image)
  end

  prune_env(root, app)

  if state and (rebuilt or restarted) then
    -- The tooling containers joined the old container's namespaces, which
    -- are gone. `bind` below puts them back against the new one; a rebuild
    -- also re-runs `provision.ensure`, a cache hit unless the platform moved.
    --
    -- The same id with another image is a snapshot taken or dropped, which
    -- `snapshot` has said already.
    if live.id == app.id then
      log.debug(string.format('rift: `%s` changed image; restarting servers', app.name))
    else
      log.info(
        string.format(
          'rift: container `%s` was %s; restarting servers',
          app.name,
          rebuilt and 'rebuilt' or 'restarted'
        )
      )
    end
    stop_clients()
    state = nil
  elseif rebuilt or restarted then
    -- Nothing attached yet, so there is nothing to restart: the change
    -- happened while this Neovim was not connected.
    log.debug(string.format('rift: container `%s` changed since the last connect', app.name))
  end

  -- A `:RiftConnect` the user typed is them saying "try again", which is what
  -- the message on exhaustion tells them to do. The reconnect rift schedules
  -- for itself must not clear the budget, or a server that fails on every
  -- launch would be relaunched for ever.
  if not opts.retry then
    retry = new_retry()
  end

  if state then
    state.cfg, state.app = cfg, app
    remote.setup(cfg, app, root, tooling_mounts)
    -- The binding stands but a client may not: the user stopped it by hand,
    -- or it died and `on_server_exit` scheduled this connect. The container
    -- has not moved, so the session is otherwise good -- put back only what
    -- is missing.
    state.snapshot = snapshot
    ensure_servers(cfg, app, root)
    -- Not needed when the id held, but a watcher that gave up is armed again
    -- by the `:RiftConnect` its message asks for.
    M.watch(cfg, app, root)
  else
    M.bind(cfg, app, root)
    state.snapshot = snapshot
  end

  -- Clients already on the project's buffers attached before the watch
  -- above existed.
  report_foreign()

  local unrecorded = cfg.volumes == nil
  if unrecorded or stored.id ~= app.id or stored.image ~= real_image or stored.name ~= app.name then
    config.update(root, function(tbl)
      tbl.container = tbl.container or {}
      tbl.container.name = app.name
      tbl.container.id = app.id
      tbl.container.image = real_image
      -- A project bound before 0.2.0 has no record of it yet.
      if tbl.volumes == nil then
        tbl.volumes = volume.enabled()
      end
    end)
  end

  M.reap(cfg, root)
  return true
end

--- Let the servers see what was installed into the running app container
--- after it started (`pip install`, `npm install`, `go get`): those land in
--- its writable layer, which a tooling container built from the image does
--- not have. `docker commit` copies that layer on the daemon in seconds, and
--- the servers restart on the copy until the next disconnect or until the
--- container is replaced.
---
--- The snapshot is never written to `.rift.json`, and images of older
--- snapshots are removed only once no server runs from them.
---@param root string?
function M.snapshot(root)
  root = root or (state and state.root) or config.root()

  if not state or state.root ~= root then
    log.error('rift: not connected; run :RiftConnect first')
    return
  end
  local cfg, app, previous = state.cfg, state.app, state.snapshot

  local tag = string.format('rift-snapshot:%s-%d', run.project_key(root), os.time())
  local out, code, stderr = docker.run(cfg, {
    'commit',
    '--pause=false',
    '--change',
    label_change('rift.project', root),
    '--change',
    label_change('rift.snapshot', 'true'),
    app.id,
    tag,
  }, { timeout = 120000 })
  -- The id is the last line: Docker 29 prints a deprecation notice for
  -- `--pause` on stdout, above it. `--no-pause`, its replacement, is unknown
  -- to older engines and to podman.
  local lines = vim.split(vim.trim(out), '\n', { plain = true })
  local id = vim.trim(lines[#lines])
  if code ~= 0 or not bare_id(id):match('^%x+$') then
    log.error('rift: snapshot failed: ' .. vim.trim(code ~= 0 and stderr or out))
    return
  end

  state.snapshot = id
  if not M.connect(root) then
    if state then
      state.snapshot = previous
    end
    return
  end
  log.info(
    string.format('rift: using a snapshot of %s until the next disconnect or rebuild', app.name)
  )
  -- Not before: the servers that ran from the older ones had to stop first.
  remove_snapshots(cfg, root, id)
end

--- Containers rift started for this project and this Neovim, still running.
--- `M.containers` already knows which are this session's.
---@param cfg table
---@param root string
---@return rift.session.Container[]
local function own_containers(cfg, root)
  return vim.tbl_filter(function(c)
    return c.mine
  end, M.containers(cfg, root))
end

--- Stop every rift client, make sure their containers are really gone and
--- drop the binding from memory. `.rift.json` is left alone, so the next
--- Neovim connects again. Not needed on a normal quit -- closing stdin does
--- the same thing without rift running any code.
---@param root string?
function M.disconnect(root)
  root = root or (state and state.root) or config.root()
  -- Prefer the bound cfg: it is the one whose `docker.bin` started the
  -- containers, and it works even if `.rift.json` has since been broken.
  local cfg = (state and state.cfg) or config.load(root)
  local bound = state ~= nil

  cancel_reconnect()
  M.unwatch()
  local stopped = stop_clients()
  -- A disconnect before the startup connect finished: whatever was held
  -- goes back to the user's config.
  guard.release_all()

  -- Only a session that bound something can have containers of its own, so
  -- an unbound `:RiftDisconnect` or `:RiftCleanup` makes no docker call at
  -- all.
  if bound and cfg then
    async.wait(M.shutdown_timeout(), function()
      return #own_containers(cfg, root) == 0
    end, 250)

    for _, c in ipairs(own_containers(cfg, root)) do
      log.warn(
        string.format(
          'rift: %s outlived its client; removing it. The server did not exit on stdin EOF.',
          c.name
        )
      )
      docker.run(cfg, { 'rm', '-f', c.id })
    end
  end

  remote.teardown()
  locations.teardown()
  guard.on_enable(nil)
  adapters.forget()
  lsp.forget(root)
  state = nil
  retry = new_retry()
  reported = {}
  reported_warnings = {}
  reported_notes = {}
  reported_foreign = {}
  pcall(vim.api.nvim_del_augroup_by_name, FOREIGN_GROUP)

  -- rift's detach disabled each server, and the user's enable went with it.
  -- Without this the buffers already open have no server until the next
  -- `FileType`, and their own host server never starts on them.
  guard.hand_back(stopped)
end

--- How `cleanup` names each kind of per-project directory it removes.
local CACHE_KINDS = {
  target = 'build artifacts',
  gocache = "gopls's caches",
  index = 'the index',
  state = 'saved state',
}

--- Disconnect, then remove what rift keeps for this project: `.rift.json`,
--- the line it added to `.git/info/exclude`, its env files, the files
--- fetched out of the bound image and every per-project directory
--- (`provision.project_dirs`: build artifacts, the index, saved state).
---
--- Then what every project shares -- a server version, rift's runtime,
--- std's source -- goes too once no other project uses it
--- (`usage.release`); the rest is kept and the message says for whom. Each
--- server's own `state/<server>` files stay. Removing fetched files another
--- project also uses costs nothing but a refetch: they are a cache.
---@param root string?
function M.cleanup(root)
  root = root or (state and state.root) or config.root()

  -- Read before `disconnect` drops the session. The live app is newer than
  -- the file when a connect noticed a rebuild the file has not caught up on.
  local file = vim.fn.filereadable(config.path(root)) == 1 and config.load(root) or nil
  local stored = (file or {}).container or {}
  local app = (state and state.root == root and state.app) or {}
  local image = app.image or stored.image
  -- The engine the snapshots were committed on: from the bound session, or
  -- the file the binding is read from. Without either there is nothing to ask.
  local cfg = (state and state.root == root and state.cfg) or file

  M.disconnect(root)

  local removed = {}
  if config.remove(root) then
    removed[#removed + 1] = '.rift.json'
  end
  local unexcluded, kept_for = config.unexclude(root)
  if unexcluded then
    removed[#removed + 1] = 'its .git/info/exclude entry'
  elseif kept_for then
    log.info('rift: kept .rift.json in .git/info/exclude, which ' .. kept_for .. ' still needs')
  end
  -- Every container's, not just the bound one's: each is a copy of an
  -- environment that may hold secrets.
  local env_dir = run.env_dir(root)
  if vim.fn.isdirectory(env_dir) == 1 and vim.fn.delete(env_dir, 'rf') == 0 then
    removed[#removed + 1] = 'the env files'
  end
  if image and image ~= '' then
    local dir = remote.cache_dir({ image = image })
    if vim.fn.isdirectory(dir) == 1 and vim.fn.delete(dir, 'rf') == 0 then
      removed[#removed + 1] = 'cached dependency files'
    end
  end
  -- After the disconnect: an image the servers were started from cannot be
  -- removed while they run.
  if cfg and remove_snapshots(cfg, root, nil) > 0 then
    removed[#removed + 1] = 'snapshot images'
  end
  -- Build artifacts can run to gigabytes. Named once per kind, however many
  -- platforms or adapters left one behind.
  local named = {}
  for _, dir in ipairs(provision.project_dirs(root)) do
    local what = CACHE_KINDS[dir:sub(#run.cache_dir() + 2):match('^[^/]+')]
    if vim.fn.delete(dir, 'rf') == 0 and what and not named[what] then
      named[what] = true
      removed[#removed + 1] = what
    end
  end

  -- cargo's build folders on volumes are this project's alone (RIFT-63).
  local engine = cfg or config.defaults()
  local volumes_gone = 0
  for _, name in ipairs(volume.targets_of(root)) do
    if volume.remove(engine, name) then
      volumes_gone = volumes_gone + 1
    end
  end
  if volumes_gone > 0 then
    removed[#removed + 1] = "cargo's build volume"
  end
  local shared = usage.release(engine, root)
  if #shared.removed > 0 then
    removed[#removed + 1] = table.concat(shared.removed, ', ') .. ', which no other project uses'
  end
  local kept = {}
  for label, other in pairs(shared.kept) do
    kept[#kept + 1] =
      string.format('%s, which %s also uses', label, vim.fn.fnamemodify(other, ':~'))
  end
  table.sort(kept)
  if shared.skipped then
    kept[#kept + 1] = 'the shared server binaries, because ' .. shared.skipped
  end

  local msg
  if #removed == 0 then
    msg = 'rift: nothing to clean up'
  else
    msg = 'rift: removed ' .. table.concat(removed, ', ')
  end
  if #kept > 0 then
    msg = msg .. '; kept ' .. table.concat(kept, '; ')
  end
  if #removed > 0 then
    msg = msg .. '; run :RiftInit to start again'
  end
  log.info(msg)
end

--- A server died. Schedule one reconnect so a container that was restarted
--- underneath us is noticed and the client relaunched.
---@param name string
---@param code integer
---@param signal integer
function M.on_server_exit(name, code, signal)
  if not state then
    return
  end

  local deadline = expected_exit[name]
  expected_exit[name] = nil
  if deadline and vim.uv.now() <= deadline then
    log.debug('rift: ' .. name .. ' exited because rift stopped it')
    return
  end

  if reconnect_timer then
    log.debug('rift: reconnect already pending, ignoring exit of ' .. name)
    return
  end

  local now = vim.uv.now()
  if retry.count > 0 and (now - retry.first) > RETRY_WINDOW_MS then
    retry = new_retry()
  end

  if retry.exhausted then
    return
  end

  if retry.count >= MAX_RETRIES then
    retry.exhausted = true
    log.error(
      string.format(
        'rift: %s exited %d times in %d seconds (last: code %d, signal %d); not restarting it '
          .. 'again. See :LspLog and %s, then :RiftConnect once it is fixed.',
        name,
        MAX_RETRIES,
        RETRY_WINDOW_MS / 1000,
        code,
        signal,
        log.path()
      )
    )
    return
  end

  if retry.count == 0 then
    retry.first = now
  end
  retry.count = retry.count + 1

  local target = state.root
  reconnect_timer = vim.defer_fn(function()
    reconnect_timer = nil
    M.enqueue('connect:' .. target, function()
      M.connect(target, { retry = true })
    end)
  end, M.reconnect_delay())
end

--- Label a discovery candidate for the picker. Candidates arrive as either
--- `docker compose ps` entries or full inspect tables, depending on which
--- discovery step produced them.
---@param c table
---@return string
local function candidate_label(c)
  local name = c.name or c.Name or c.id or c.ID or '?'
  local parts = {}
  local service = c.Service or vim.tbl_get(c, 'compose', 'service')
  local image = c.image_ref or c.Image
  for _, part in ipairs({ service, image }) do
    if type(part) == 'string' and part ~= '' then
      parts[#parts + 1] = part
    end
  end
  if #parts == 0 then
    return name
  end
  return string.format('%s (%s)', name, table.concat(parts, ', '))
end

---@param c table
---@return string?
local function candidate_ref(c)
  return c.ID or c.id or c.Name or c.name
end

--- Settle which servers this project uses, when this Neovim already says.
---
--- `:RiftInit` is the one moment the answer can be trusted: it is typed by
--- hand, so the user's config has run and `vim.lsp.is_enabled` means
--- something. Recording it here makes the choice visible in `.rift.json`
--- and stable from then on.
---
--- Only a positive detection is written, and never over an explicit entry.
--- Falling back to rift's own default has to stay dynamic: a project bound
--- today would otherwise pin `ty` for ever and never see the adapters that
--- land later.
---
--- What gets written is the **resolved** set, after the one-primary rule,
--- not the raw detection. Writing the raw list would turn "this Neovim has
--- two checkers enabled" into an explicit list in `.rift.json` -- which is
--- the one input rift honours verbatim -- and so bake the very thing the
--- rule exists to prevent into the file, permanently and silently.
---@param root string
local function adopt_servers(root)
  local cfg = config.load(root)
  if not cfg then
    return
  end

  -- Ordered, not keyed by language: `M.languages` has a fixed order and the
  -- messages below should come out in it.
  local chosen = {}
  for _, lang in ipairs(M.languages(cfg, root)) do
    if not adapters.configured(cfg, lang) then
      local enabled = adapters.detect(lang)
      if #enabled > 0 then
        local decision = adapters.select(cfg, lang)
        chosen[#chosen + 1] = {
          lang = lang,
          servers = decision.servers,
          passed_over = decision.passed_over,
        }
      end
    end
  end

  if #chosen == 0 then
    return
  end

  local written = config.update(root, function(tbl)
    local servers = tbl
    for _, key in ipairs(adapters.SERVERS_KEY) do
      servers[key] = servers[key] or {}
      servers = servers[key]
    end
    for _, c in ipairs(chosen) do
      servers[c.lang] = c.servers
    end
  end)
  if not written then
    return
  end

  for _, c in ipairs(chosen) do
    log.info(
      string.format(
        'rift: running %s for %s in the container (recorded in .rift.json)',
        table.concat(c.servers, ', '),
        c.lang
      )
    )
    if #c.passed_over > 0 then
      log.warn(
        string.format(
          'rift: %s %s enabled for %s too, but %s the primary and only one type checker '
            .. 'can answer for a buffer. Add %s to adapters.lsp.servers.%s in .rift.json to run '
            .. 'them side by side anyway.',
          table.concat(c.passed_over, ', '),
          #c.passed_over > 1 and 'were' or 'was',
          c.lang,
          #c.passed_over > 1 and 'none of them is' or 'it is not',
          #c.passed_over > 1 and 'them' or 'it',
          c.lang
        )
      )
    end
  end
end

--- Write the binding, warn about what the developer will hit next, connect.
--- Takes no `cfg`: both `config.update` and `connect` read the file back,
--- and by then it names the container this just bound.
---@param app table
---@param root string
local function adopt(app, root)
  local written = config.update(root, function(tbl)
    tbl.container = {
      name = app.name,
      id = app.id,
      image = app.image,
    }
    -- For reference: `setup()` decides (RIFT-15).
    tbl.volumes = volume.enabled()
    if app.compose then
      -- Prefer the service: `docker compose up` recreates containers, so the
      -- id changes and the name may too, while the service never does. With
      -- the project beside it, the labels find it wherever the compose file
      -- is and whatever `-f` or `-p` it was started with.
      tbl.container.compose_service = app.compose.service
      tbl.container.compose_project = app.compose.project
    end
  end)
  if not written then
    return
  end

  config.ensure_excluded(root)

  -- What `connect` will run the servers against.
  local seen = worktree.rebase(app, root)
  if seen.other_checkout then
    log.warn(
      string.format(
        'rift: container `%s` runs the code in %s, another checkout of this repository, '
          .. 'so it cannot see your edits. Language servers read this one.',
        app.name,
        seen.other_checkout
      )
    )
  elseif not container.project_mount(app, root) then
    log.warn(
      string.format(
        'rift: container `%s` has no bind mount covering %s, so it cannot see your edits. '
          .. 'Language servers still read your files.',
        app.name,
        root
      )
    )
  end

  local cfg = config.load(root)
  local share_warning = cfg and container.share_warning(cfg, root)
  if share_warning then
    log.warn(share_warning)
  end

  log.info(string.format('rift: bound this project to container `%s`', app.name))

  adopt_servers(root)
  M.connect(root)
end

--- Inspect `ref` and adopt it, reporting a failure the way discovery would.
---@param cfg table
---@param root string
---@param ref string
local function adopt_ref(cfg, root, ref)
  -- Always a fresh inspect, even for a candidate that already carries one:
  -- `:RiftInit` runs once per project and one code path is worth the call.
  local app, err = container.inspect(cfg, ref)
  if not app then
    log.error(
      docker.unreachable_message(cfg, err)
        or string.format('rift: container `%s` not found: %s', ref, tostring(err))
    )
    return
  end
  adopt(app, root)
end

--- `:RiftInit [name]`. The only command that chooses a container.
---@param name string? explicit container name or id; discovery when absent
---@param root string? defaults to the current buffer's project root
function M.init(name, root)
  root = root or config.root()
  local cfg = config.load(root)
  if not cfg then
    return
  end

  adapters.forget()
  lsp.forget(root)

  if name and name ~= '' then
    adopt_ref(cfg, root, name)
    return
  end

  local app, err = container.discover(cfg, root)
  if app then
    adopt(app, root)
    return
  end

  if err and err.kind == 'ambiguous' and err.candidates then
    local items = err.candidates
    vim.ui.select(items, {
      prompt = 'rift: bind this project to which container?',
      format_item = candidate_label,
    }, function(choice)
      if not choice then
        return
      end
      local ref = candidate_ref(choice)
      if not ref then
        log.error('rift: that candidate has no container id to bind to')
        return
      end
      -- A picker answers whenever the user does, outside the task that
      -- opened it; the inspect and connect that follow go back in the queue.
      M.enqueue(nil, function()
        adopt_ref(cfg, root, ref)
      end)
    end)
    return
  end

  log.error((err and err.message) or 'rift: no container found for this project')
end

--- Move every server the project runs on `latest` to the newest release.
---
--- What `:RiftUpdate` runs. `latest` is resolved at install time and never
--- again -- the attach path is one stat and must never reach the network --
--- so this is the one moment a machine's shared `bin/<platform>/<server>`
--- link moves, and it moves because the user asked.
---
--- A server whose version is pinned in `.rift.json` is said to be pinned and
--- left alone: the pin *is* the version, and it runs from its own directory
--- where nothing else can move it.
---
--- A server that changed is restarted, so the buffer is answered by the
--- version that was just installed rather than by the one still running.
---@param name string? one server, or every desired one
---@param root string? defaults to the current buffer's project root
---@return boolean ok
function M.update(name, root)
  root = root or config.root()

  local cfg = config.load(root)
  if not cfg then
    return false
  end

  local stored = cfg.container or {}
  if not (stored.compose_service or stored.name or stored.id) then
    log.error('rift: not initialised; run :RiftInit')
    return false
  end

  local app, err = container.resolve(cfg, root)
  if not app then
    log.error((err and err.message) or 'rift: could not resolve the bound container')
    return false
  end

  local names = name and { name } or M.desired_servers(cfg, app, root)
  if #names == 0 then
    log.info('rift: no servers to update for this project')
    return true
  end

  local changed = {}
  for _, server in ipairs(names) do
    local adapter, aerr = adapters.get(server)
    if not adapter then
      log.error(aerr)
    else
      -- The same precedence `lsp.attach` uses, so "pinned" here means
      -- exactly what runs from a versioned directory there.
      local resolved = languages.resolve(cfg, app, root, (adapter.languages or {})[1])
      local result, uerr = provision.update(cfg, app, adapter, {
        root = root,
        version = adapters.version(cfg, adapter, resolved),
      })
      if not result then
        log.error(uerr)
      elseif result.from_image then
        log.info(
          string.format(
            'rift: %s comes from the image (source = "image"), so there is nothing to update',
            server
          )
        )
      elseif result.pinned then
        -- Which source it was matters: one is a line the developer can
        -- delete, one is the project's own dependency, and one moves only
        -- with a rift release.
        local why
        if (adapter.provision or {}).pin then
          why = string.format('pinned to %s by rift; it moves with rift releases', result.tag)
        elseif adapters.overrides(cfg, server).version then
          why = string.format('pinned to %s in .rift.json', result.tag)
        else
          why = string.format('on %s, the version this project depends on', result.tag)
        end
        log.info(string.format('rift: %s is %s', server, why))
      elseif result.changed then
        log.info(string.format('rift: updated %s to %s', server, result.tag))
        changed[#changed + 1] = server
      else
        log.info(string.format('rift: %s is already %s', server, result.tag))
      end
    end
  end

  -- Only what moved, and only where a client is up: an update with nothing
  -- attached leaves the new version for the next attach to find.
  for _, server in ipairs(changed) do
    if lsp.is_running(server) then
      stop_client(server)
      lsp.attach(cfg, app, root, server)
    end
  end

  return true
end

--- Completion for `:RiftUpdate`: the servers this project would attach.
---
--- `manageable_servers` rather than `desired_servers`: completion runs while
--- the user is typing and must not start a probe container, and naming one
--- server too many is harmless -- `update` refuses what has no adapter.
---@param arg_lead string
---@return string[]
function M.complete_servers(arg_lead)
  local cfg = config.load(config.root())
  if not cfg then
    return {}
  end

  local names = vim.tbl_filter(function(name)
    return arg_lead == '' or vim.startswith(name, arg_lead)
  end, M.manageable_servers(cfg, config.root()))

  table.sort(names)
  return names
end

--- Completion for `:RiftInit`: running containers, minus rift's own tooling
--- containers, which are never something to bind to.
---@param arg_lead string
---@return string[]
function M.complete(arg_lead)
  local cfg = config.load(config.root())
  if not cfg then
    return {}
  end

  local rows = docker.ps(cfg, {
    fields = { '.Names', '.Label "rift.project"' },
    timeout = 3000,
  })

  local names = {}
  for _, row in ipairs(rows) do
    local name, rift_label = row[1], row[2]
    if rift_label == '' and (arg_lead == '' or vim.startswith(name, arg_lead)) then
      names[#names + 1] = name
    end
  end

  table.sort(names)
  return names
end

-- `lsp` requires nothing of `session`; exits reach it through this hook.
lsp.on_server_exit = M.on_server_exit

return M
