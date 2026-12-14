vim.api.nvim_create_autocmd('TextYankPost', {
  desc = 'Highlight when yanking (copying) text',
  group = vim.api.nvim_create_augroup('kickstart-highlight-yank', { clear = true }),
  callback = function()
    vim.highlight.on_yank()
  end,
})

vim.api.nvim_create_autocmd("RecordingEnter", {
  callback = function() vim.opt.cmdheight = 1 end
})

vim.api.nvim_create_autocmd("RecordingLeave", {
  callback = function() vim.opt.cmdheight = 0 end
})

vim.api.nvim_create_autocmd("BufEnter", {
  callback = function() vim.wo.signcolumn = vim.bo.modifiable and "yes:1" or "no" end
})

vim.api.nvim_create_autocmd("DirChanged", {
  callback = function() vim.cmd("redrawstatus") end
})

vim.api.nvim_create_autocmd( "FileType", {
  pattern = {"java", "xml", "bash", "lua", "sql", "markdown", "go", "python", "typescript", "hurl"},
  callback = function()
    vim.wo.signcolumn = "yes:1"
    vim.treesitter.start()
    vim.bo.indentexpr = "v:lua.require'nvim-treesitter'.indentexpr()"
  end
})

vim.api.nvim_create_autocmd("FileType", {
  pattern =  { "markdown" },
  callback = function() 
    vim.wo.wrap = true
    vim.wo.linebreak = true
  end
})

vim.api.nvim_create_autocmd( "FileType", {
  pattern = "help",
  callback = function() vim.cmd("wincmd L") end
})

vim.api.nvim_create_user_command("Packupdate", function(opts)
  vim.pack.update()
end, {})

vim.api.nvim_create_user_command("Packdel", function(opts)
  vim.pack.del(vim.iter(vim.pack.get())
  :filter(function(x) return not x.active end)
  :map(function(x) return x.spec.name end)
  :totable())
end, {})
