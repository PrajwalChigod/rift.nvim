if vim.g.loaded_rift then
  return
end
vim.g.loaded_rift = true

-- Commands are registered eagerly and require nothing: the module tree loads
-- on first use, so a Neovim that never touches a bound project pays for
-- three command definitions and no docker call.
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

vim.api.nvim_create_user_command('RiftDisconnect', function(opts)
  local session = require('rift.session')
  session.enqueue(nil, function()
    session.disconnect(nil, { forget = opts.bang })
  end, { waiting = WAITING })
end, {
  bang = true,
  desc = 'rift: stop rift servers (with ! also drop the binding)',
})

-- No `VimLeavePre` autocmd, deliberately: Neovim closing each client's stdin
-- already kills its tooling container, so anything here would only slow the
-- quit down. Strays from an abnormal exit are the next session's job.
