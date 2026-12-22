--- Delivery kind `image_bin`: the server the image already has, found on its
--- `PATH`, and nothing downloaded (RIFT-11 P5, option B).
---
--- Descriptor:
---   `{ kind = 'image_bin', bin = 'clangd' }`
---
--- Opt-in, per decision 3 of 2026-11-15: `adapters.lsp.overrides.clangd.source
--- = "image"`. A distro installs `clangd` as `/usr/bin/clangd`, but a
--- Dockerfile that pins a version (`apt-get install clangd-18`) gets only
--- `clangd-18`, so the probe takes `clangd` first and otherwise the highest
--- `clangd-<n>` on the image's `PATH` (native clangd page, section 7).
---
--- The answer is saved per image with `run.remember`, so only the first
--- attach after the image changes pays for the probe container.
local log = require('rift.log')
local run = require('rift.run')

local M = {}

--- `command -v <bin>`, else the highest `<bin>-<n>` in any `PATH` directory.
--- POSIX sh only: the image is the developer's, not rift's. Exit 3 when
--- there is neither.
local PROBE = [[
bin=$1
command -v "$bin" && exit 0
best=; bestn=-1
IFS=:
for d in $PATH; do
  for f in "$d/$bin"-[0-9]*; do
    [ -x "$f" ] || continue
    n=${f##*"$bin"-}
    case $n in ''|*[!0-9]*) continue ;; esac
    if [ "$n" -gt "$bestn" ]; then best=$f; bestn=$n; fi
  done
done
[ -n "$best" ] && echo "$best" && exit 0
exit 3
]]

---@param bin string
---@return string key the `run.remember` key
local function key_of(bin)
  return 'image_bin:' .. bin
end

--- Where the image keeps `bin`, probed once per image.
---@param ctx rift.provision.Ctx
---@return string? path in-container path
---@return string? err
local function find(ctx)
  local bin = ctx.descriptor.bin
  local known = run.recall(ctx.root, ctx.app, key_of(bin))
  if known then
    return known, nil
  end
  if ctx.dry_run then
    return nil, string.format("the image's %s has not been looked for yet", bin)
  end

  local stdout, err, code =
    run.probe(ctx.cfg, ctx.app, ctx.root, 'sh', { '-c', PROBE, 'rift', bin })
  local found = stdout and vim.trim(stdout):match('^(/%S+)$')
  if not found then
    if code == 3 then
      return nil,
        string.format(
          'rift: `source = "image"` is set for %s, but the image has no `%s` or `%s-<n>` '
            .. 'on its PATH. Install it in the image, or remove `source` to have rift '
            .. 'download one.',
          ctx.adapter.name,
          bin,
          bin
        )
    end
    return nil, string.format("rift: looking for the image's %s failed: %s", bin, tostring(err))
  end

  run.remember(ctx.root, ctx.app, key_of(bin), found)
  log.debug(string.format("rift: using the image's own %s at %s", bin, found))
  return found, nil
end

---@param ctx rift.provision.Ctx
---@return string? host_bin the in-container path: there is no host copy
---@return string? err
---@return table? extra `container_bin`, so `provision.ensure` returns it as is
function M.ensure(ctx)
  local path, err = find(ctx)
  if not path then
    return nil, err
  end
  return path, nil, { container_bin = path, from_image = true }
end

--- Nothing to update: the image owns the version.
---@param ctx rift.provision.Ctx
---@return rift.provision.Update
function M.update(ctx)
  return { changed = false, from_image = true, tag = ctx.descriptor.bin }
end

--- No host tools: the probe runs in the app's own image.
---@return string[]
function M.host_tools()
  return {}
end

return M
