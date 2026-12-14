local api = vim.api
vim.opt.runtimepath:prepend(assert(vim.env.NOREN_DEMO_REPO))
vim.o.loadplugins = false
vim.cmd.runtime("plugin/noren.lua")
local noren = require("noren")
noren.setup({ shell = "bash", float = { width = 0.94, height = 0.75, border = "rounded" } })

vim.o.termguicolors = true
vim.cmd.colorscheme("habamax")
api.nvim_set_hl(0, "Normal", { fg = "#cdd6f4", bg = "#1e1e2e" })
api.nvim_set_hl(0, "NormalFloat", { fg = "#cdd6f4", bg = "#24273a" })
api.nvim_set_hl(0, "FloatBorder", { fg = "#89b4fa", bg = "#24273a" })
api.nvim_set_hl(0, "StatusLine", { fg = "#181825", bg = "#89b4fa", bold = true })
api.nvim_set_hl(0, "StatusLineNC", { link = "StatusLine" })
vim.o.laststatus = 3
vim.o.showmode = false
vim.o.showcmd = false
vim.o.ruler = false
vim.o.fillchars = "eob: "
vim.o.guicursor = "n:block,t:ver25"

-- Only observe the editor. All input comes from the tape, and all shell text
-- comes from the real terminal and its overlay.
local prompt = "bash> "
local typed = "echo hello world"
local edited = "echo world"
local hello_col = #"echo "
local prompt_row
local progress = vim.fn.getcwd() .. "/progress"

local function cell_to_byte(line, cells)
  local width, byte = 0, 0
  while byte < #line and width < cells do
    local char = vim.fn.strcharpart(line:sub(byte + 1), 0, 1)
    width = width + vim.fn.strdisplaywidth(char)
    byte = byte + #char
  end
  return byte + math.max(0, cells - width)
end

local function in_terminal(term, mode)
  return api.nvim_get_current_buf() == term.buf and api.nvim_get_mode().mode == mode
end

local function cursor_col(row)
  local cursor = api.nvim_win_get_cursor(0)
  return cursor[1] == row and cursor[2] or nil
end

local stages = {
  {
    "Ready: open a terminal",
  },
  {
    "Terminal: Bash ready",
    function(term, row, input)
      if in_terminal(term, "t") and input == "" then
        prompt_row = row
        return true
      end
    end,
  },
  {
    "Terminal: command typed",
    function(term, row, input)
      return in_terminal(term, "t") and row == prompt_row and input == typed
    end,
  },
  {
    "Esc: Normal mode",
    function(term, row, input, start)
      local col = cursor_col(row)
      return in_terminal(term, "nt") and row == prompt_row and input == typed and col and col > start + hello_col
    end,
  },
  {
    "Fh: cursor on hello",
    function(term, row, input, start)
      return in_terminal(term, "nt") and row == prompt_row and input == typed and cursor_col(row) == start + hello_col
    end,
  },
  {
    "dw: edit in overlay",
    function(term, row, input)
      if api.nvim_get_mode().mode ~= "n" or row ~= prompt_row or input ~= typed then
        return false
      end
      local cfg = api.nvim_win_get_config(0)
      if cfg.relative ~= "win" or not vim.tbl_contains(term:wins(), cfg.win) then
        return false
      end
      -- The overlay starts at the prompt's screen column on the terminal row.
      return cfg.bufpos
        and cfg.bufpos[1] == row - 1
        and cfg.bufpos[2] == 0
        and cfg.row == 0
        and cfg.col == term.input_start[2]
        and api.nvim_get_current_buf() ~= term.buf
        and api.nvim_buf_line_count(0) == 1
        and api.nvim_get_current_line() == edited
        and cursor_col(1) == hello_col
    end,
  },
  {
    "Enter: command ran",
    function(term, row, input)
      if not in_terminal(term, "t") or input ~= "" or row ~= prompt_row + 2 then
        return false
      end
      local previous = api.nvim_buf_get_lines(term.buf, prompt_row - 1, row - 1, false)
      return previous[1] == prompt .. edited and previous[2] == "world"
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
    local pos = term and term:alive() and term.integrated and term.at_prompt and term.input_start
    local line = pos and api.nvim_buf_get_lines(term.buf, pos[1] - 1, pos[1], false)[1]
    local start = line and cell_to_byte(line, pos[2])
    if
      index == 1
      or (start and line:sub(1, start) == prompt and stage[2](term, pos[1], line:sub(start + 1), start))
    then
      vim.o.statusline = " noren.nvim  |  " .. stage[1]
      vim.cmd.redrawstatus()
      vim.fn.writefile({ stage[1] }, progress)
      index = index + 1
      if not stages[index] then
        timer:close()
      end
    end
  end)
)
