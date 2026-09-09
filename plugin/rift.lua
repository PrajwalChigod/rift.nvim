if vim.g.loaded_rift then
  return
end
vim.g.loaded_rift = true

-- Commands are registered eagerly and require nothing: the module tree loads
-- on first use, so a Neovim that never touches a bound project pays for
-- three command definitions and no docker call.

vim.api.nvim_create_user_command('RiftInit', function(opts)
  require('rift.session').init(opts.args ~= '' and opts.args or nil)
end, {
  nargs = '?',
  complete = function(arg_lead)
    return require('rift.session').complete(arg_lead)
  end,
  desc = 'rift: bind this project to a container and connect',
})

vim.api.nvim_create_user_command('RiftConnect', function()
  require('rift.session').connect()
end, {
  desc = 'rift: connect to the bound container, restarting stale servers',
})

vim.api.nvim_create_user_command('RiftDisconnect', function(opts)
  require('rift.session').disconnect(nil, { forget = opts.bang })
end, {
  bang = true,
  desc = 'rift: stop rift servers (with ! also drop the binding)',
})

-- No `VimLeavePre` autocmd, deliberately: Neovim closing each client's stdin
-- already kills its tooling container, so anything here would only slow the
-- quit down. Strays from an abnormal exit are the next session's job.
