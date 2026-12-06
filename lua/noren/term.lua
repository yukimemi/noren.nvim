local api = vim.api

---@class noren.Term
---@field buf integer
---@field chan integer?
---@field config table
---@field at_prompt boolean shell is waiting for input (between OSC 133 B and C)
---@field input_start integer[]? row (1-indexed) and screen cell (0-indexed) where the command line starts (OSC 133 B)
---@field term_cursor integer[]? terminal cursor when Terminal mode was last left
---@field cwd string? last directory reported with OSC 7
local Term = {}
Term.__index = Term

local LEFT, RIGHT, HOME, END = "\27[D", "\27[C", "\27[H", "\27[F"

--- Parse an OSC 7 `file://host/path` URI into a local path.
---@param uri string
---@return string?
function Term.parse_osc7(uri)
  local host, path = uri:match("^file://([^/]*)(/.*)$")
  if not path then
    return nil
  end
  path = path:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end)
  if vim.fn.has("win32") == 1 then
    if path:match("^/%a:") then
      path = path:sub(2)
    elseif host ~= "" and host:lower() ~= "localhost" then
      path = "//" .. host .. path
    end
  end
  return path
end

---@param config table
---@return noren.Term
function Term.new(config)
  local self = setmetatable({ config = config, at_prompt = false }, Term)
  self.buf = api.nvim_create_buf(false, false)
  vim.bo[self.buf].bufhidden = "hide"
  return self
end

---@return integer[]
function Term:wins()
  return vim.tbl_filter(function(win)
    return api.nvim_win_get_buf(win) == self.buf
  end, api.nvim_tabpage_list_wins(0))
end

---@return boolean
function Term:alive()
  return api.nvim_buf_is_valid(self.buf)
end

function Term:open_win()
  local layout = self.config.layout
  if layout == "float" then
    local f = self.config.float
    local width = math.max(1, math.floor(vim.o.columns * f.width))
    local height = math.max(1, math.floor((vim.o.lines - vim.o.cmdheight) * f.height))
    api.nvim_open_win(self.buf, true, {
      relative = "editor",
      width = width,
      height = height,
      row = math.floor((vim.o.lines - vim.o.cmdheight - height) / 2) - 1,
      col = math.floor((vim.o.columns - width) / 2),
      border = f.border,
      style = "minimal",
    })
  else
    vim.cmd(layout)
    api.nvim_win_set_buf(0, self.buf)
  end
end

--- Show the terminal in a new window and focus it, starting the shell on first use.
function Term:show()
  self:open_win()
  if not self.chan then
    self:start()
  end
  if self.config.start_insert then
    vim.cmd.startinsert()
  end
end

--- Close every window showing the terminal in the current tabpage; the shell keeps running.
function Term:hide()
  for _, win in ipairs(self:wins()) do
    if #api.nvim_tabpage_list_wins(0) == 1 then
      local alt = vim.fn.bufnr("#")
      if alt > 0 and alt ~= self.buf and vim.bo[alt].buflisted then
        api.nvim_win_set_buf(win, alt)
      else
        api.nvim_win_call(win, function()
          vim.cmd.enew()
        end)
      end
    else
      api.nvim_win_close(win, false)
    end
  end
end

function Term:focus()
  local win = self:wins()[1]
  if win then
    api.nvim_set_current_win(win)
  else
    self:open_win()
  end
  if self.config.start_insert then
    vim.cmd.startinsert()
  end
end

function Term:start()
  local argv = require("noren.shell").command(self.config.shell, self.config.shell_integration)
  self.chan = vim.fn.jobstart(argv, {
    term = true,
    env = { NOREN = "1" },
    on_exit = function(_, code)
      if code == 0 and self.config.close_on_exit then
        vim.schedule(function()
          if self:alive() then
            api.nvim_buf_delete(self.buf, { force = true })
          end
        end)
      end
    end,
  })
  if self.chan <= 0 then
    local chan = self.chan
    self.chan = nil
    error(("noren: could not start %s (jobstart returned %d)"):format(argv[1], chan))
  end
  vim.bo[self.buf].filetype = "noren"
  self:attach()
end

function Term:attach()
  local buf = self.buf
  api.nvim_create_autocmd("TermRequest", {
    buffer = buf,
    callback = function(ev)
      self:on_request(ev.data.sequence, ev.data.cursor)
    end,
  })
  api.nvim_create_autocmd("TermLeave", {
    buffer = buf,
    callback = function()
      if self.captured then
        self.captured = false
        return
      end
      -- Leaving Terminal mode moves the cursor one character left, as leaving Insert mode does.
      local cursor = api.nvim_win_get_cursor(0)
      local line = api.nvim_buf_get_lines(buf, cursor[1] - 1, cursor[1], false)[1] or ""
      if cursor[2] < #line then
        cursor[2] = cursor[2] + #vim.fn.strcharpart(line:sub(cursor[2] + 1), 0, 1)
      end
      self.term_cursor = cursor
    end,
  })
  api.nvim_create_autocmd("BufWinEnter", {
    buffer = buf,
    callback = function()
      self:sync_cwd()
    end,
  })
  if not self.config.keymaps then
    return
  end
  vim.keymap.set("t", "<Esc>", function()
    if not self.at_prompt then
      return "<Esc>"
    end
    -- Still in Terminal mode: the cursor is exactly the shell's.
    self.term_cursor = api.nvim_win_get_cursor(0)
    self.captured = true
    return "<C-\\><C-n>"
  end, { buffer = buf, expr = true, desc = "noren: Normal mode at the prompt, Esc to a running program" })
  for _, key in ipairs({ "i", "a", "I", "A" }) do
    vim.keymap.set("n", key, function()
      self:insert(key)
    end, { buffer = buf, desc = "noren: Terminal mode with the shell cursor moved like `" .. key .. "`" })
  end
end

---@param seq string
---@param cursor integer[]
function Term:on_request(seq, cursor)
  local mark = seq:match("^\27%]133;(%a)")
  if mark == "B" then
    self.at_prompt = true
    self.input_start = { cursor[1], cursor[2] }
  elseif mark == "A" or mark == "C" then
    self.at_prompt = false
    self.input_start = nil
  end
  local uri = seq:match("^\27%]7;(.*)$")
  if uri then
    local dir = Term.parse_osc7(uri)
    if dir and vim.fn.isdirectory(dir) == 1 then
      self.cwd = dir
      vim.b[self.buf].noren_cwd = dir
      self:sync_cwd()
    end
  end
end

function Term:sync_cwd()
  if not (self.cwd and self.config.cwd_sync) then
    return
  end
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    api.nvim_win_call(win, function()
      vim.cmd.lcd(vim.fn.fnameescape(self.cwd))
    end)
  end
end

--- Byte column of screen cell `cells` in `line` (TermRequest reports cursors in cells).
---@param line string
---@param cells integer
---@return integer
local function cell_to_byte(line, cells)
  local width, byte = 0, 0
  while byte < #line and width < cells do
    local char = vim.fn.strcharpart(line:sub(byte + 1), 0, 1)
    width = width + vim.fn.strdisplaywidth(char)
    byte = byte + #char
  end
  return byte + math.max(0, cells - width)
end

--- Last row of the command line starting on row `first`: every row it soft-wraps onto
--- is full; a shorter row ends it.
---@param first integer
---@return integer
function Term:last_input_row(first)
  local width = api.nvim_win_get_width(0) - vim.fn.getwininfo(api.nvim_get_current_win())[1].textoff
  local lines = api.nvim_buf_get_lines(self.buf, first - 1, -1, false)
  local last = first
  while lines[last - first + 2] and vim.fn.strdisplaywidth(lines[last - first + 1]) >= width - 1 do
    last = last + 1
  end
  return last
end

--- Number of characters from the start of row `first` to `pos`, across soft-wrapped rows.
---@param first integer
---@param pos integer[] (1,0)-indexed
---@return integer
function Term:char_index(first, pos)
  local lines = api.nvim_buf_get_lines(self.buf, first - 1, pos[1], false)
  local line = lines[#lines]
  local n = vim.fn.strcharlen(line:sub(1, pos[2])) + math.max(0, pos[2] - #line)
  for i = 1, #lines - 1 do
    n = n + vim.fn.strcharlen(lines[i])
  end
  return n
end

--- Keys that move the shell cursor for `key`: `I`/`A` to the line start/end, `i`/`a` to
--- before/after the character under the Neovim cursor.
---@param key "i"|"a"|"I"|"A"
---@return string
function Term:motion(key)
  if not (self.at_prompt and self.input_start) then
    return ""
  end
  if key == "I" then
    return HOME
  elseif key == "A" then
    return END
  end
  local first = self.input_start[1]
  local last = self:last_input_row(first)
  local from = self.term_cursor
  local target = api.nvim_win_get_cursor(0)
  if not from or from[1] < first or from[1] > last or target[1] < first or target[1] > last then
    return ""
  end
  local line = api.nvim_buf_get_lines(self.buf, target[1] - 1, target[1], false)[1]
  if key == "a" and target[2] < #line then
    target[2] = target[2] + #vim.fn.strcharpart(line:sub(target[2] + 1), 0, 1)
  end
  if target[1] == first then
    target[2] = math.max(target[2], cell_to_byte(line, self.input_start[2]))
  end
  local delta = self:char_index(first, target) - self:char_index(first, from)
  return (delta > 0 and RIGHT or LEFT):rep(math.abs(delta))
end

--- Enter Terminal mode, first moving the shell cursor to where the Neovim cursor is.
---@param key "i"|"a"|"I"|"A"
function Term:insert(key)
  local keys = self:motion(key)
  if keys ~= "" then
    api.nvim_chan_send(self.chan, keys)
  end
  vim.cmd.startinsert()
end

return Term
