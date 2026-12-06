if vim.g.loaded_noren then
  return
end
vim.g.loaded_noren = true

if vim.fn.has("nvim-0.11") == 0 then
  vim.notify("noren.nvim requires Neovim 0.11 or newer", vim.log.levels.ERROR)
  return
end

vim.api.nvim_create_user_command("Noren", function(opts)
  require("noren").open(opts.bang)
end, { bang = true, desc = "Focus the terminal (or start one); ! always starts a new one" })

vim.api.nvim_create_user_command("NorenToggle", function()
  require("noren").toggle()
end, { desc = "Show or hide the terminal" })
