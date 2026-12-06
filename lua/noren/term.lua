local api = vim.api

---@class noren.Term
---@field buf integer
---@field chan integer?
---@field config table
---@field io string directory of queued requests for the shell
---@field request_id integer number of requests queued in `io`
---@field integrated boolean noren's shell integration is loaded (OSC 1337;noren-ready)
---@field unit "utf-8"|"utf-16"|"utf-32" what the shell's cursor positions count (bytes, UTF-16 units, characters)
---@field at_prompt boolean shell is waiting for input (between OSC 133 B and C)
---@field input_start integer[]? row (1-indexed) and screen cell (0-indexed) where the command line starts (OSC 133 B)
---@field pending_query string? ID of the query currently awaiting an answer
---@field state { line: string, cursor: integer }? the matching answer
---@field cwd string? last directory reported with OSC 7
local Term = {}
Term.__index = Term

-- Bound by noren's shell integrations (shell/): Ctrl+Shift+F11 reports the command line,
-- Ctrl+Shift+F12 replaces it.
local QUERY, APPLY = "\27[23;6~", "\27[24;6~"

-- Normal-mode keys that edit the command line in the overlay.
Term.edit_keys = { "c", "d", "x", "X", "s", "S", "C", "D", "r", "p", "P", "~", "<Del>" }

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
  local self = setmetatable({
    config = config,
    at_prompt = false,
    integrated = false,
    io = vim.fn.tempname(),
    request_id = 0,
  }, Term)
  vim.fn.mkdir(self.io, "p")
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
  local argv, env = require("noren.shell").command(self.config.shell, self.config.shell_integration)
  self.chan = vim.fn.jobstart(argv, {
    term = true,
    env = vim.tbl_extend("force", env, { NOREN = "1", NOREN_IO = self.io }),
    on_exit = function(_, code)
      vim.fn.delete(self.io, "rf")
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
  api.nvim_create_autocmd("BufWinEnter", {
    buffer = buf,
    callback = function()
      self:sync_cwd()
    end,
  })
  api.nvim_buf_attach(buf, false, {
    on_lines = function()
      if self.pin then
        vim.schedule(function()
          self:apply_pin()
        end)
      end
    end,
  })
  if not self.config.keymaps then
    return
  end
  vim.keymap.set("t", "<Esc>", function()
    return self.at_prompt and "<C-\\><C-n>" or "<Esc>"
  end, { buffer = buf, expr = true, desc = "noren: Normal mode at the prompt, Esc to a running program" })
  for _, key in ipairs({ "i", "a", "I", "A" }) do
    vim.keymap.set("n", key, function()
      self:insert(key)
    end, { buffer = buf, desc = "noren: Terminal mode with the shell cursor moved like `" .. key .. "`" })
  end
  for _, key in ipairs(Term.edit_keys) do
    vim.keymap.set("n", key, function()
      self:edit(key)
    end, { buffer = buf, desc = "noren: edit the command line with `" .. key .. "`" })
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
  local noren, payload = seq:match("^\27%]1337;noren%-(%a+);?(.*)$")
  if noren == "ready" then
    self.integrated = payload == "utf-8" or payload == "utf-16" or payload == "utf-32"
    if self.integrated then
      self.unit = payload
    end
  elseif noren == "state" then
    local id, index, line = vim.base64.decode(payload):match("^(%d+)\n(%-?%d+)\n(.*)$")
    if id and id == self.pending_query then
      self.state = { line = line, cursor = tonumber(index) }
    end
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

--- Publish a complete request in `io` (renamed into place), then press the shell's key for it.
---@param kind "query"|"apply"
---@param body string
---@param key string
---@return string path of the request
---@return string id
function Term:queue(kind, body, key)
  self.request_id = self.request_id + 1
  local id = ("%010d"):format(self.request_id)
  local path = vim.fs.joinpath(self.io, kind .. "-" .. id .. ".req")
  local file = assert(io.open(path .. ".tmp", "wb"))
  file:write(body)
  file:close()
  assert(os.rename(path .. ".tmp", path))
  api.nvim_chan_send(self.chan, key)
  return path, id
end

--- Read the shell's command line and cursor (a UTF-16 index).
---@return { line: string, cursor: integer }?
function Term:query()
  self.state = nil
  local path, id = self:queue("query", "", QUERY)
  self.pending_query = id
  vim.wait(self.config.query_timeout, function()
    return self.state ~= nil
  end, 5)
  self.pending_query = nil
  if not self.state then
    os.remove(path)
  end
  return self.state
end

--- Replace the shell's command line (nil: keep it) and move its cursor to `cursor` (in
--- `unit`; -1: end of line). Returns when the shell is done with it: pwsh on Unix garbles a
--- key that arrives while a handler runs, and `execute` presses Enter only then.
---@param line string?
---@param cursor integer
---@param execute boolean?
function Term:apply(line, cursor, execute)
  local body = ("%d\n%d\n%s"):format(cursor, line and 1 or 0, line or "")
  local path = self:queue("apply", body, APPLY)
  local claimed = path .. ".claimed"
  local applied = claimed .. ".applied"
  local timeout = self.config.query_timeout
  local done = vim.wait(timeout, function()
    return not vim.uv.fs_stat(path) and not vim.uv.fs_stat(claimed)
  end, 5)
  -- The shell takes a request by renaming it. One still in place was never taken: remove it
  -- so a later key cannot pick it up. A taken one is being applied: let it finish.
  if not done then
    if os.remove(path) then
      error("the shell did not take the request")
    end
    if not vim.wait(5 * timeout, function()
      return not vim.uv.fs_stat(claimed)
    end, 5) then
      error("the shell did not finish applying the request")
    end
  end
  if not os.remove(applied) then
    error("the shell did not confirm the applied request")
  end
  if execute then
    api.nvim_chan_send(self.chan, "\r")
  end
end

--- Position of byte `col` of `text`, in the shell's `unit`.
---@param text string
---@param col integer?
---@return integer
function Term:index(text, col)
  return vim.str_utfindex(text, self.unit, col)
end

--- Byte offset into `text` of shell position `index` (`unit`).
---@param text string
---@param index integer
---@return integer
function Term:byte(text, index)
  return vim.str_byteindex(text, self.unit, index)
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

--- Keep `win`'s Normal-mode cursor on screen cell `cell` of the command line's first row
--- for a moment. A shell that redraws its line after a write-back (bash after `bind -x`
--- clears it first) otherwise leaves the cursor at column 0.
---@param win integer
---@param cell integer
function Term:pin_cursor(win, cell)
  self.pin = { win = win, cell = cell, expires = vim.uv.hrtime() + 5e8 }
  self:apply_pin()
end

function Term:apply_pin()
  local pin = self.pin
  if not pin or vim.uv.hrtime() > pin.expires or not self.input_start then
    self.pin = nil
    return
  end
  if not api.nvim_win_is_valid(pin.win) or api.nvim_win_get_buf(pin.win) ~= self.buf then
    return
  end
  local row = self.input_start[1]
  local line = api.nvim_buf_get_lines(self.buf, row - 1, row, false)[1] or ""
  api.nvim_win_set_cursor(pin.win, { row, math.max(0, math.min(cell_to_byte(line, pin.cell), #line - 1)) })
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

--- Index (in `unit`) into the command line of the character under the Neovim cursor
--- (`after`: of the position after it). A position inside the prompt is index 0;
--- nil when the cursor is not on the command line's rows.
---@param after boolean?
---@return integer?
function Term:cursor_index(after)
  local first = self.input_start[1]
  local row, col = unpack(api.nvim_win_get_cursor(0))
  if row < first or row > self:last_input_row(first) then
    return nil
  end
  local lines = api.nvim_buf_get_lines(self.buf, first - 1, row, false)
  local start = cell_to_byte(lines[1], self.input_start[2])
  local last = lines[#lines]
  if after and col < #last then
    col = col + #vim.fn.strcharpart(last:sub(col + 1), 0, 1)
  end
  lines[#lines] = last:sub(1, col) .. (" "):rep(col - #last)
  lines[1] = lines[1]:sub(start + 1)
  return self:index(table.concat(lines))
end

---@return boolean
function Term:editable()
  return self.integrated and self.at_prompt and self.input_start ~= nil
end

--- Enter Terminal mode, first moving the shell cursor like `key` would: `I`/`A` to the start/end
--- of the command line, `i`/`a` before/after the character under the Neovim cursor.
---@param key "i"|"a"|"I"|"A"
function Term:insert(key)
  if self:editable() then
    local index
    if key == "I" then
      index = 0
    elseif key == "A" then
      index = -1
    else
      index = self:cursor_index(key == "a")
    end
    local ok, err = index == nil or pcall(self.apply, self, nil, index)
    if not ok then
      vim.notify("noren: could not move the shell cursor: " .. tostring(err), vim.log.levels.WARN)
    end
  end
  vim.cmd.startinsert()
end

--- Edit the command line in an overlay with the Normal-mode command that starts with `key`.
---@param key string
function Term:edit(key)
  local count = vim.v.count > 0 and tostring(vim.v.count) or ""
  local keys = '"' .. vim.v.register .. count .. vim.keycode(key)
  local index = self:editable() and self:cursor_index()
  if not index then
    api.nvim_feedkeys(keys, "in", false)
    return
  end
  local state = self:query()
  if not state then
    vim.notify("noren: the shell did not report its command line", vim.log.levels.WARN)
    return
  end
  require("noren.edit").open(self, state.line, index, keys)
end

return Term
