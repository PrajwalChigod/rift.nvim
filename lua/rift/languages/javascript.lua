--- JavaScript/TypeScript toolchain introspection.
---
--- This module carries a decision the other languages do not have to make.
--- For Python and Go, rift picks the server and the project's toolchain is
--- just context. For TypeScript the server **is** the compiler: `tsc --lsp`
--- is TypeScript 7 itself. Running 7.0 against a project pinned to 5.6 would
--- report diagnostics the project's own CI disagrees with, which is worse
--- than attaching nothing. So the project's declared TypeScript decides both
--- which server attaches and which version of it -- see `M.default_servers`.
local languages = require('rift.languages')
local log = require('rift.log')
local path = require('rift.path')
local provision = require('rift.provision')
local run = require('rift.run')

local M = {}

M.name = 'javascript'

--- The version the project depends on, read through the project's own
--- resolution rules rather than by reading a lockfile: `require.resolve`
--- answers with what would actually load, including a hoisted or pnpm-linked
--- copy that no lockfile position would reveal.
---
--- The version first, then the file it came from, so the answer can be
--- checked against that file on a later start (`saved_answer`).
local PROBE = 'const p = require.resolve("typescript/package.json");'
  .. ' console.log(require(p).version); console.log(p)'

--- The key the TypeScript answer is saved under, for `run.recall`.
local SAVED = 'typescript'

--- Lockfiles, for messages only.
local LOCKFILES = {
  { file = 'pnpm-lock.yaml', name = 'pnpm' },
  { file = 'yarn.lock', name = 'yarn' },
  { file = 'bun.lockb', name = 'bun' },
  { file = 'bun.lock', name = 'bun' },
  { file = 'package-lock.json', name = 'npm' },
}

--- Major version of a `1.2.3` / `1.2.3-beta.1` string.
---@param version string?
---@return integer?
function M.major(version)
  if type(version) ~= 'string' then
    return nil
  end
  local major = version:match('^%s*v?(%d+)%.')
  return major and tonumber(major) or nil
end

---@param root string
---@return string? name
local function package_manager(root)
  for _, lock in ipairs(LOCKFILES) do
    if vim.fn.filereadable(root .. '/' .. lock.file) == 1 then
      return lock.name
    end
  end
  return nil
end

--- Where the project's `node_modules` actually is, from both sides.
---
--- Path parity mounts the project at its host path, but `node_modules` is
--- very often a **named volume** instead of part of the bind mount -- it is
--- the standard trick for keeping a Linux `node_modules` out of the host's.
--- `--volumes-from` brings that volume into the tooling container at the
--- *app's* path (`/app/node_modules`), which is not where a server rooted at
--- the host path looks. The adapter mounts the same volume a second time at
--- the host-path location; this is what tells it to.
---
--- `project_bound` is kept beside what was found, because "nothing found"
--- means two different things. In a bind-mounted project the dependencies
--- are not installed yet. In one that is not, they are very likely an image
--- layer (`npm ci` in the Dockerfile), which nothing can mount at a second
--- path -- see `M.warnings`.
---
--- The fields at the top are the root's `node_modules`, which is what every
--- other question here is about. A monorepo -- a pnpm or npm workspace with
--- an install per package -- gives each package a `node_modules` of its own,
--- often each on its own volume; those are in `nested`, by the host path
--- they need to be mounted at (`host`), so a package's own dependencies
--- resolve as well as the root's.
---@param app table from `container.inspect`
---@param root string host project path
---@return { host: boolean, project_bound: boolean, volume: string?,
---           source: string?, destination: string?, readonly: boolean?,
---           nested: { volume: string?, source: string?, destination: string,
---                     host: string, readonly: boolean? }[] }
function M.node_modules(app, root)
  local info = { host = vim.fn.isdirectory(root .. '/node_modules') == 1, nested = {} }
  local map = path.new(app.mounts)

  -- Whether any bind mount covers the project. It decides whether the
  -- container's working directory is a trustworthy stand-in for the project
  -- root: when the project *is* bind-mounted, the mount table answers
  -- precisely and the workdir must not be allowed to override it.
  local project_bound = map:to_container(root) ~= nil
  info.project_bound = project_bound
  local workdir = app.workdir or ''

  for _, mount in ipairs(app.mounts or {}) do
    local dest = mount.destination or ''
    -- A named volume is referenced by name; a bind by its host path. Both
    -- are things `docker run -v` accepts, and a `node_modules` bind-mounted
    -- from elsewhere on the host needs the same second mount a volume does.
    local source = (mount.type == 'volume' and mount.name)
      or (mount.type == 'bind' and mount.source)
      or nil

    if source and vim.fs.basename(dest) == 'node_modules' then
      -- Only the project's own: the root's, or a package's below it. A path
      -- that merely ends in `node_modules` may belong to a sibling service,
      -- so require that its parent is where this project lives, or under
      -- it. The workdir is the fallback for the one case the mount table
      -- cannot answer: a project with no bind mount at all, where the
      -- source is baked into the image.
      local parent = vim.fs.dirname(dest)
      local belongs = map:to_host(parent) == root or (not project_bound and parent == workdir)

      -- Mirror the app's access, never exceed it. Left unset rather than
      -- false when read-write, so the mount table stays minimal.
      local readonly = mount.rw == false or nil
      local volume = mount.type == 'volume' and mount.name or nil
      local bind = mount.type == 'bind' and mount.source or nil

      if belongs then
        info.volume, info.source = volume, bind
        info.destination = dest
        info.readonly = readonly
      else
        -- A package's own, further down. Its parent's host path, as for the
        -- root's: a bind-mounted `node_modules` maps to its own source,
        -- which is not where the server looks.
        local host_parent
        if project_bound then
          host_parent = map:to_host(parent)
        elseif workdir ~= '' and workdir ~= '/' and path.under(parent, workdir) then
          host_parent = root .. parent:sub(#workdir + 1)
        end
        if host_parent and host_parent ~= root and path.under(host_parent, root) then
          table.insert(info.nested, {
            volume = volume,
            source = bind,
            destination = dest,
            host = host_parent .. '/node_modules',
            readonly = readonly,
          })
        end
      end
    end
  end

  -- Stable, so the run argv does not change with the order docker lists
  -- the mounts in.
  table.sort(info.nested, function(a, b)
    return a.host < b.host
  end)
  return info
end

--- The mounts a server needs on top of the runtime clone, as `run.argv`
--- takes them. Computed here rather than in each adapter so the probe below
--- and the servers see exactly the same `node_modules`.
---@param nm table from `M.node_modules`
---@param root string
---@return table[]
local function extra_mounts(nm, root)
  local mounts = {}
  if nm.volume or nm.source then
    mounts[1] = {
      volume = nm.volume,
      source = nm.source,
      dst = root .. '/node_modules',
      readonly = nm.readonly,
    }
  end
  for _, n in ipairs(nm.nested or {}) do
    mounts[#mounts + 1] =
      { volume = n.volume, source = n.source, dst = n.host, readonly = n.readonly }
  end
  return mounts
end

--- `size:mtime` of `p` on the host, or `"absent"`.
---@param p string
---@return string
local function stamp(p)
  local st = vim.uv.fs_stat(p)
  if not st then
    return 'absent'
  end
  return string.format('%d:%d.%d', st.size, st.mtime.sec, st.mtime.nsec)
end

--- Whether the host sees exactly the files the TypeScript probe resolves
--- against, so a change to them can be noticed with a `stat` rather than a
--- container.
---
--- Only when `node_modules` is part of the project's own bind mount. On a
--- volume -- the common Compose shape -- `npm install` inside the container
--- changes it without the host seeing anything, and the probe runs every
--- time. Not when a parent of the project is mounted too, where a hoisted
--- copy above the root could appear unseen, nor with `NODE_PATH` set,
--- which resolves from wherever it says.
---@param app table
---@param root string
---@param info table
---@return boolean
local function host_checkable(app, root, info)
  local nm = info.node_modules
  if not nm.project_bound or #info.extra_mounts > 0 then
    return false
  end
  if (languages.env(app, 'NODE_PATH') or '') ~= '' then
    return false
  end
  return path.new(app.mounts):to_container(vim.fs.dirname(root)) == nil
end

--- What the files an answer depends on look like now: the `package.json`
--- the probe resolved, or with no TypeScript found, the project's
--- `package.json` and its `node_modules`, which installing anything changes.
---@param root string
---@param resolved_from string? the in-container path the probe resolved
---@return string? nil when the answer cannot be checked from the host
local function fingerprint(root, resolved_from)
  if resolved_from then
    -- The same path on both sides, under path parity -- but only inside the
    -- project, which is all the host shares with the container.
    if not path.under(resolved_from, root) then
      return nil
    end
    return 'file=' .. stamp(resolved_from)
  end
  return 'package.json='
    .. stamp(root .. '/package.json')
    .. ' node_modules='
    .. stamp(root .. '/node_modules')
end

--- The answer an earlier session saved, if the files it came from have not
--- changed since. The answer is still the toolchain's own -- a probe made
--- it -- and the host only says whether it can be reused.
---@param app table
---@param root string
---@return table? saved `{ typescript, node, asked }`
local function saved_answer(app, root)
  local raw = run.recall(root, app, SAVED)
  if not raw then
    return nil
  end
  local ok, saved = pcall(vim.json.decode, raw)
  if not ok or type(saved) ~= 'table' or type(saved.stamp) ~= 'string' then
    return nil
  end
  if fingerprint(root, saved.from) ~= saved.stamp then
    return nil
  end
  return saved
end

---@param cfg table
---@param app table from `container.inspect`
---@param root string host project path
---@return table resolved partial: `env` and `info`
function M.resolve(cfg, app, root)
  local nm = M.node_modules(app, root)
  local info = {
    node_modules = nm,
    -- Adapters pass this straight to `run.argv`.
    extra_mounts = extra_mounts(nm, root),
    package_manager = package_manager(root),
    -- Host-side, and cheap: it decides what to do when there is no installed
    -- TypeScript at all -- a TS project without one is a broken install, a
    -- JS project without one is simply a JS project.
    tsconfig = vim.fn.filereadable(root .. '/tsconfig.json') == 1,
  }

  -- The version the *container* sees, never the host's: with `node_modules`
  -- on a volume there may be no host copy at all, and with one there is no
  -- guarantee it was installed for Linux.
  --
  -- The probe needs the same extra mount the server will get, or it asks
  -- about dependencies from a working directory where they are not: a
  -- tooling container puts the project at its host path, and a volume
  -- `node_modules` arrives at the *app's* path instead.
  --
  -- The one probe a connect still needs, so it is saved where the host can
  -- tell it still holds (`host_checkable`): ~200 ms a start.
  local checkable = host_checkable(app, root, info)
  local saved = checkable and saved_answer(app, root)
  if saved then
    info.typescript, info.node, info.asked = saved.typescript, saved.node, saved.asked
    log.debug('rift: typescript ' .. tostring(info.typescript) .. ' (saved)')
    return { env = {}, workdir = root, info = info }
  end

  local probe_opts = { extra_mounts = info.extra_mounts }
  local stdout, err, code = run.probe(cfg, app, root, 'node', { '-e', PROBE }, probe_opts)

  -- Whether `node` is in the image at all, which is a different fact from
  -- whether it found a TypeScript. Docker answers 127/126 before anything in
  -- the image runs, so this is the image's answer, not the project's.
  info.node = not (err == 'missing' or err == 'not-executable')
  -- Whether *some* node answered the question, so "no TypeScript" can be
  -- told from "could not ask". See `M.default_servers`.
  info.asked = info.node

  if not info.node then
    -- `ts_ls` runs on rift's own Node from the mount, so an image without
    -- one is no reason not to know which TypeScript the project is on: ask
    -- the same question with rift's. Only now, so a project whose image has
    -- Node never downloads rift's for this.
    local rift_node, nerr, launcher = provision.node(cfg, app, root)
    if rift_node then
      -- Through rift's runtime on a musl image without libstdc++ (RIFT-52):
      -- its arguments first, its mount beside the probe's own.
      local args = vim.list_extend(vim.deepcopy((launcher or {}).args or {}), { '-e', PROBE })
      local opts = probe_opts
      if launcher and launcher.mounts then
        opts = vim.tbl_extend('force', probe_opts, {
          extra_mounts = vim.list_extend(
            vim.deepcopy(probe_opts.extra_mounts or {}),
            launcher.mounts
          ),
        })
      end
      stdout, err, code = run.probe(cfg, app, root, rift_node, args, opts)
      info.asked = not (err == 'missing' or err == 'not-executable')
    else
      log.debug("rift: no node in the image, and none of rift's to ask with: " .. tostring(nerr))
    end
  end

  local from
  if stdout then
    local lines = vim.split(vim.trim(stdout), '\n')
    info.typescript = (lines[1] or ''):match('^%d+%.%d+%.%S*')
    from = info.typescript and lines[2] and vim.trim(lines[2]) or nil
  end
  if not info.typescript then
    log.debug('rift: typescript probe found nothing: ' .. tostring(err or stdout))
  end

  -- Saved only when some node answered -- found it, or ran and found none
  -- (`require` throws: exit 1) -- never when docker could not say.
  local stamp_now = checkable and info.asked and run.answered(code) and fingerprint(root, from)
  if stamp_now and (info.typescript == nil) == (from == nil) then
    run.remember(
      root,
      app,
      SAVED,
      vim.json.encode({
        typescript = info.typescript,
        from = from,
        node = info.node,
        asked = info.asked,
        stamp = stamp_now,
      })
    )
  end

  return { env = {}, workdir = root, info = info }
end

--- Whether the project's dependencies are out of every server's reach: the
--- container does not bind-mount the project, and no `node_modules` turned
--- up on the host, on a volume or on a bind of its own.
---@param nm table? from `M.node_modules`
---@return boolean
local function unreachable(nm)
  return nm ~= nil and nm.project_bound == false and not (nm.host or nm.volume or nm.source)
end

--- What a developer should hear about this project at connect, and see in
--- `:checkhealth rift.lsp`.
---
--- One case today: source and dependencies baked into the image, the
--- ordinary production Dockerfile. Python survives that shape, because its
--- server is pointed at the image's environment by an absolute path. A
--- JavaScript server finds packages by walking up from the file it is
--- reading, and that file is at the host path, where there is no
--- `node_modules`; the image's copy sits beside the image's copy of the
--- source instead. The server attaches, reports nothing and resolves no
--- package, which reads as a healthy project.
---@param resolved rift.Resolved
---@param app table from `container.inspect`
---@param root string host project path
---@return { message: string, advice: string[] }[]
function M.warnings(resolved, app, root)
  if not unreachable((resolved.info or {}).node_modules) then
    return {}
  end

  -- "Any" packages: rift has not looked inside the image, and this path is
  -- also taken by a package.json with no dependencies, or one this image
  -- never installs.
  local workdir = app.workdir or ''
  local where = workdir ~= ''
      and string.format(' (%s/node_modules)', workdir == '/' and '' or workdir)
    or ''

  return {
    {
      message = string.format(
        'javascript packages will not resolve: `%s` does not bind-mount this project, and '
          .. 'rift found no node_modules for it on the host or on a volume. Any packages installed '
          .. 'into the image%s are not where a server reading %s looks',
        app.name,
        where,
        root
      ),
      advice = {
        'bind-mount the project into the container, or put node_modules on a volume',
        "or install them on the host: the server reads the project through rift's own mount",
      },
    },
  }
end

--- What to tell a TypeScript project rift attaches nothing to, and why.
---
--- The advice depends on why no `typescript` turned up, and the four reasons
--- have opposite fixes: telling someone to install dependencies they have
--- installed, when rift simply could not see them, sends them to fix the
--- wrong thing.
---@param info table `resolved.info`
---@return rift.lsp.Note
local function no_typescript(info)
  local nm = info.node_modules or {}
  local advice

  if not info.asked then
    advice = {
      'the image has no `node`, and rift could not run its own to ask; see the rift log',
      'or, if the project does have `typescript` installed, name ts_ls in .rift.json: '
        .. '"adapters": { "lsp": { "servers": { "javascript": "ts_ls" } } }',
    }
  elseif unreachable(nm) then
    -- No `docker run` flag reaches an image layer, so `run.extra_args` is
    -- not advice here. `M.warnings` says the same about packages.
    advice = {
      'bind-mount the project into the container, or put node_modules on a volume',
      'or install the dependencies on the host: the server reads the project through '
        .. "rift's own mount",
    }
  elseif nm.volume or nm.source or nm.host then
    advice = { "add `typescript` to the project's devDependencies and install it" }
  else
    advice = {
      "install the project's dependencies",
      'or, if they live somewhere rift did not look, add the mount with `run.extra_args` '
        .. 'in .rift.json',
    }
  end

  return {
    level = 'warn',
    message = 'no TypeScript server for javascript: this project has a tsconfig.json, but rift '
      .. "found no `typescript` it depends on. ts_ls runs the project's own TypeScript and will "
      .. 'not start without one, and tsc would check it against TypeScript 7, so neither is '
      .. 'attached',
    advice = advice,
  }
end

--- Which servers to attach when `.rift.json` does not say and the developer
--- has enabled none, and what to say about it. This is the version rule.
---
--- Only ever a checker. A linter is something a project opts into alongside
--- one, the way `ruff` is for Python, so it is named in `.rift.json` or
--- enabled in Neovim rather than chosen here.
---
--- An empty list is a decision: a TypeScript project whose TypeScript rift
--- cannot find gets nothing rather than a server that would be wrong
--- (`tsc` 7 against an older project) or would not start (`ts_ls` without
--- a TypeScript to run).
---
--- `nil` is no decision: a plain JavaScript project says nothing about
--- which checker it needs, so the registry's static default (`tsc`) applies,
--- and is reported as rift's choice rather than the project's.
---@param resolved rift.Resolved
---@return string[]? servers nil when the project decides nothing
---@return rift.lsp.Note? note
function M.default_servers(resolved)
  local info = resolved.info or {}
  local major = M.major(info.typescript)

  if major and major >= 7 then
    return { 'tsc' }
  end

  if major then
    -- `--lsp` does not exist before TypeScript 7. `ts_ls` runs the
    -- project's own `tsserver`, so it is right for whatever version that is.
    return { 'ts_ls' }, {
      level = 'info',
      message = string.format(
        'using ts_ls for javascript: this project is on TypeScript %s, and the native '
          .. '`tsc --lsp` server arrived in 7',
        info.typescript
      ),
    }
  end

  if info.tsconfig then
    return {}, no_typescript(info)
  end

  -- Plain JavaScript: nothing pins the semantics, so the project has not
  -- chosen anything. The static default, `tsc`, needs no runtime and no
  -- TypeScript of the project's, which makes it right whether or not
  -- anything could be asked -- but it is rift's default, and `select` says
  -- so only if this rule stays out of it.
  return nil
end

return M
