local api = vim.api
vim.opt.runtimepath:prepend("/repo")
vim.o.loadplugins = false
vim.cmd.runtime("plugin/noren.lua")
local noren = require("noren")
noren.setup({ shell = "bash", float = { width = 0.94, height = 0.75, border = "rounded" } })

vim.o.termguicolors = true
vim.cmd.colorscheme("habamax")
vim.o.laststatus = 3
vim.o.showmode = false
vim.o.showcmd = false
vim.o.ruler = false
vim.o.fillchars = "eob: "
vim.o.guicursor = "n:block,t:ver25"

-- Only observe the editor. All input comes from the tape, and all shell text
-- comes from the real terminal and its overlay.
local typed = "bash> echo hello world"
local stages = {
  {
    "Ready: open a terminal",
    function()
      return true
    end,
  },
  {
    "Terminal: Bash ready",
    function(mode, line)
      return mode == "t" and line == "bash> "
    end,
  },
  {
    "Terminal: command typed",
    function(mode, line)
      return mode == "t" and line == typed
    end,
  },
  {
    "Esc: Normal mode",
    function(mode, line)
      return mode == "nt" and line == typed
    end,
  },
  {
    "Fh: cursor on hello",
    function(mode, line, row)
      local cursor = api.nvim_win_get_cursor(0)
      return mode == "nt" and line == typed and cursor[1] == row and cursor[2] == #"bash> echo "
    end,
  },
  {
    "dw: edit in overlay",
    function(mode, line)
      return mode == "n"
        and line == typed
        and vim.bo.buftype == "nofile"
        and api.nvim_get_current_line() == "echo world"
    end,
  },
  {
    "Enter: command ran",
    function(mode, line, row, term)
      if mode ~= "t" or line ~= "bash> " or row < 3 then
        return false
      end
      local previous = api.nvim_buf_get_lines(term.buf, row - 3, row - 1, false)
      return previous[1] == "bash> echo world" and previous[2] == "world"
    end,
  },
}

local index = 1
local timer = assert(vim.uv.new_timer())
timer:start(
  0,
  40,
  vim.schedule_wrap(function()
    local stage = stages[index]
    if not stage then
      return
    end
    local term = noren.list()[1]
    local row = term and term.integrated and term.at_prompt and term.input_start and term.input_start[1]
    local line = row and api.nvim_buf_get_lines(term.buf, row - 1, row, false)[1]
    local mode = api.nvim_get_mode().mode
    if (index == 1 or line) and stage[2](mode, line, row, term) then
      vim.o.statusline = " noren.nvim  |  " .. stage[1]
      vim.cmd.redrawstatus()
      vim.fn.writefile({ stage[1] }, "/out/progress")
      index = index + 1
      if not stages[index] then
        timer:close()
      end
    end
  end)
)
