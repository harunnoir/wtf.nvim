-- Wtf.nvim: educational AI conversations anchored to your code.
-- Commands are defined eagerly; configuration and keymaps are installed by
-- require("wtf").setup(). Commands still work without calling setup() and
-- lazily apply the defaults on first use.

if vim.g.loaded_wtf_nvim == 1 then
  return
end
vim.g.loaded_wtf_nvim = 1

require("wtf")._define_commands()
