if vim.g.loaded_rift then
  return
end
vim.g.loaded_rift = true

-- Commands are registered eagerly and require nothing: the module tree loads
-- on first use, so a Neovim that never touches a bound project pays for
-- six command definitions and no docker call.
--
-- Each runs in the background, one at a time (`session.enqueue`): the editor
-- stays usable while rift talks to docker, and the project is read when the
-- command is typed, not when its turn comes.

local WAITING = 'rift: waiting for the current connect to finish'

vim.api.nvim_create_user_command('RiftInit', function(opts)
  local session = require('rift.session')
  local name = opts.args ~= '' and opts.args or nil
  local root = require('rift.config').root()
  session.enqueue(nil, function()
    session.init(name, root)
  end, { waiting = WAITING })
end, {
  nargs = '?',
  complete = function(arg_lead)
    return require('rift.session').complete(arg_lead)
  end,
  desc = 'rift: bind this project to a container and connect',
})

vim.api.nvim_create_user_command('RiftConnect', function()
  local session = require('rift.session')
  local root = require('rift.config').root()
  session.enqueue('connect:' .. root, function()
    session.connect(root)
  end, { waiting = WAITING })
end, {
  desc = 'rift: connect to the bound container, restarting stale servers',
})

vim.api.nvim_create_user_command('RiftDisconnect', function()
  local session = require('rift.session')
  session.enqueue(nil, function()
    session.disconnect()
  end, { waiting = WAITING })
end, {
  desc = 'rift: stop rift servers, keeping the binding',
})

vim.api.nvim_create_user_command('RiftUpdate', function(opts)
  local session = require('rift.session')
  local name = opts.args ~= '' and opts.args or nil
  local root = require('rift.config').root()
  session.enqueue(nil, function()
    session.update(name, root)
  end, { waiting = WAITING })
end, {
  nargs = '?',
  complete = function(arg_lead)
    return require('rift.session').complete_servers(arg_lead)
  end,
  desc = 'rift: install the newest release of servers running on `latest`',
})

vim.api.nvim_create_user_command('RiftSnapshot', function()
  local session = require('rift.session')
  local root = require('rift.config').root()
  session.enqueue(nil, function()
    session.snapshot(root)
  end, { waiting = WAITING })
end, {
  desc = 'rift: let servers see packages installed into the running container',
})

vim.api.nvim_create_user_command('RiftCleanup', function()
  local root = require('rift.config').root()
  -- Asked before queueing: it deletes a file the developer may have edited
  -- by hand, and the answer should not wait behind a connect.
  local answer = vim.fn.confirm(
    'rift: stop servers and remove .rift.json and cached rift data for ' .. root .. '?',
    '&Yes\n&No',
    2
  )
  if answer ~= 1 then
    return
  end
  local session = require('rift.session')
  session.enqueue(nil, function()
    session.cleanup(root)
  end, { waiting = WAITING })
end, {
  desc = "rift: disconnect and remove .rift.json and this project's cached data",
})

-- No `VimLeavePre` autocmd for the servers, deliberately: Neovim closing each
-- client's stdin already kills its tooling container, so anything here would
-- only slow the quit down. Strays from an abnormal exit are the next
-- session's job. (The one exception is in `session.watch`: the `docker events`
-- follower is not a client, nothing closes its stdin, and killing it is
-- instant.)
