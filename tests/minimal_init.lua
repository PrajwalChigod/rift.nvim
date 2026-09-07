-- Plenary bootstrap for headless test runs.
local plenary_dir = os.getenv('PLENARY_DIR')
  or vim.fn.expand('~/.local/share/nvim/lazy/plenary.nvim')
local repo_root = vim.fn.getcwd()

vim.opt.rtp:append(plenary_dir)
vim.opt.rtp:append(repo_root)

vim.cmd('runtime plugin/plenary.vim')
