-- Plenary bootstrap for headless test runs.
--
-- The runtimepath is replaced rather than appended to. `-u <file>` skips the
-- user's `init.lua` but still leaves `~/.config/nvim` on the runtimepath and
-- still sources its `plugin/` scripts, so a developer whose own config
-- enables a server rift also manages ends up with two clients for it -- and
-- the integration suite then asserts against whichever attached first. CI
-- has no user config and would never show it. Start from `$VIMRUNTIME` and
-- add only what the tests need.
local plenary_dir = os.getenv('PLENARY_DIR')
  or vim.fn.expand('~/.local/share/nvim/lazy/plenary.nvim')
local repo_root = vim.fn.getcwd()

vim.opt.runtimepath = vim.env.VIMRUNTIME
vim.opt.runtimepath:append(plenary_dir)
vim.opt.runtimepath:append(repo_root)
-- Only the debugging suite needs it, and skips itself without it.
if os.getenv('NVIM_DAP_DIR') then
  vim.opt.runtimepath:append(os.getenv('NVIM_DAP_DIR'))
end
vim.opt.packpath = vim.env.VIMRUNTIME

-- Plenary runs spec files as parallel Neovims sharing one HOME. On a fresh
-- machine (every CI runner) the swap directory does not exist yet, and two
-- specs that `:edit` a file at the same moment race to create it: the loser
-- gets E303 and its `:edit` throws.
vim.opt.swapfile = false

-- `require('tests.helpers')` from any spec, whatever the cwd.
package.path = repo_root .. '/?.lua;' .. package.path

vim.cmd('runtime plugin/plenary.vim')
