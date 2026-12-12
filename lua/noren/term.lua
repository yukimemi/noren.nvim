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
---@field cwd string initial directory or last directory reported with OSC 7
---@field reported_cwd string? last directory reported with OSC 7
local Term = {}
Term.__index = Term

local relays = {}

local function changed()
  local sidebar = package.loaded["noren.sidebar"]
  if sidebar then
    sidebar.changed()
  end
end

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
---@param host table?
---@return noren.Term
function Term.new(config, host)
  local self = setmetatable({
    config = config,
    host = host,
    cwd = host and host.cwd or vim.fn.getcwd(),
    at_prompt = false,
    integrated = false,
    request_id = 0,
  }, Term)
  if not (host or config.persist) then
    self.io = vim.fn.tempname()
    vim.fn.mkdir(self.io, "p")
  end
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

local function float_geometry(f)
  local left = 0
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    if vim.bo[api.nvim_win_get_buf(win)].filetype == "noren-sidebar" then
      left = api.nvim_win_get_position(win)[2] + api.nvim_win_get_width(win) + 1
      break
    end
  end
  if vim.o.columns - left < 4 then
    left = 0
  end
  local columns, lines = vim.o.columns - left, vim.o.lines - vim.o.cmdheight
  local width, height = math.max(1, math.floor(columns * f.width)), math.max(1, math.floor(lines * f.height))
  return {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((lines - height) / 2) - 1),
    col = left + math.floor((columns - width) / 2),
    border = f.border,
    style = "minimal",
  }
end

function Term:open_win()
  local layout = self.config.layout
  if layout == "float" then
    api.nvim_open_win(self.buf, true, float_geometry(self.config.float))
  else
    vim.cmd(layout)
    api.nvim_win_set_buf(0, self.buf)
  end
end

--- Show the terminal in a new window and focus it, starting the shell on first use.
function Term:show()
  if not self.chan and (self.host or self.config.persist) then
    local ok, err, interrupted = self:start_persistent()
    if not ok then
      return nil, err, interrupted
    end
  end
  self:open_win()
  if not self.chan then
    self:start()
  end
  self:sync_size()
  if self.config.start_insert then
    vim.cmd.startinsert()
  end
  changed()
  return true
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
  changed()
end

function Term:focus()
  local win = self:wins()[1]
  if win then
    if api.nvim_win_get_config(win).relative == "editor" and self.config.layout == "float" then
      api.nvim_win_set_config(win, float_geometry(self.config.float))
    end
    api.nvim_set_current_win(win)
  else
    self:show()
    return
  end
  self:sync_size()
  if self.config.start_insert then
    vim.cmd.startinsert()
  end
  changed()
end

function Term:label()
  return vim.fs.basename(self.argv and self.argv[1] or "shell")
end

function Term:on_exit(code)
  self.exited = true
  self.at_prompt, self.integrated = false, false
  self.input_start = nil
  changed()
  if self:alive() and code == 0 and self.config.close_on_exit then
    api.nvim_buf_delete(self.buf, { force = true })
  end
end

function Term:start()
  local argv, env = require("noren.shell").command(self.config.shell, self.config.shell_integration)
  self.argv = argv
  self.chan = vim.fn.jobstart(argv, {
    term = true,
    env = vim.tbl_extend("force", env, { NOREN = "1", NOREN_IO = self.io }),
    on_exit = function(_, code)
      vim.fn.delete(self.io, "rf")
      vim.schedule(function()
        self:on_exit(code)
      end)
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

function Term:send(data)
  if self.rpc then
    vim.rpcnotify(self.rpc, "nvim_exec_lua", "return _G.noren_send(...)", { data })
  else
    api.nvim_chan_send(self.chan, data)
  end
end

function Term:sync_size()
  if not (self.rpc and self:alive()) then
    return
  end
  local w, h = 0, 0
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    local info = vim.fn.getwininfo(win)[1]
    w, h = math.max(w, info.width - info.textoff), math.max(h, info.height)
  end
  if w > 0 and h > 0 and (w ~= self.width or h ~= self.height) then
    self.width, self.height = w, h
    pcall(vim.rpcnotify, self.rpc, "nvim_exec_lua", "return _G.noren_resize(...)", { w, h })
  end
end

function Term:release()
  relays[self.buf] = nil
  if self.rpc then
    if self.host_chan then
      pcall(vim.rpcrequest, self.rpc, "nvim_exec_lua", "return _G.noren_detach(...)", { self.host_chan })
      self.host_chan = nil
    end
    pcall(vim.fn.chanclose, self.rpc)
    self.rpc = nil
  end
  if self.resize_autocmd then
    api.nvim_del_autocmd(self.resize_autocmd)
    self.resize_autocmd = nil
  end
end

function Term.relay(buf, data)
  local self = relays[buf]
  if self and self:alive() then
    if self.feed then
      self.feed(data)
    else
      self.pending_output[#self.pending_output + 1] = data
    end
  end
end

function Term.relay_exit(buf, code)
  local self = relays[buf]
  if self then
    vim.schedule(function()
      if vim.v.exiting == vim.NIL and relays[buf] == self then
        local exit = require("noren.host").take_exit(self.host)
        self:release()
        self:on_exit(code or exit or 1)
      end
    end)
  end
end

-- Notifications cannot return the host's channel ID as nvim_get_api_info does.
-- Name our connection so the host can find it and send the claim result back on it.
local CLAIM = [[
  local name, buf = ...
  for _, info in ipairs(vim.api.nvim_list_chans()) do
    if info.client and info.client.name == name then
      local ok, state = pcall(_G.noren_attach, info.id, buf)
      vim.rpcnotify(info.id, "nvim_exec_lua", "require('noren.term').claim_reply(...)", {
        buf, info.id, ok and state or { error = tostring(state) },
      })
      return
    end
  end
]]

function Term.claim_reply(buf, chan, state)
  local self = relays[buf]
  if self then
    self.claim_result = { chan = chan, state = state }
  end
end

local function claim(self)
  local rpc = self.rpc
  local name = ("noren:%d:%d"):format(vim.uv.os_getpid(), rpc)
  local dict = vim.empty_dict()
  local ok, sent = pcall(vim.rpcnotify, rpc, "nvim_set_client_info", name, dict, "remote", dict, dict)
  if not ok or sent == false then
    return nil, "noren: the session is no longer reachable"
  end

  local send = true
  local reached, wait_status = vim.wait(1500, function()
    local result = self.claim_result
    if result then
      if not result.state.repaint then
        return true
      end
      self.claim_result = nil
      send = true
    end
    if not next(api.nvim_get_chan_info(rpc)) then
      return true
    end
    if send then
      send = false
      local notified, queued = pcall(vim.rpcnotify, rpc, "nvim_exec_lua", CLAIM, { name, self.buf })
      return not notified or queued == false
    end
    return false
  end, 20)

  local result = self.claim_result
  self.claim_result = nil
  if wait_status == -2 then
    return nil, "noren: attachment interrupted", true
  elseif not self:alive() then
    -- The wait can run relay_exit after a successful reply, wiping the buffer before replay.
    return nil, "noren: the shell exited during attachment"
  elseif not reached then
    return nil, "noren: timed out waiting for the session"
  elseif not result then
    return nil, "noren: the session is no longer reachable"
  elseif not (result.state.segments and #result.state.segments > 0) then
    return nil, "noren: " .. (result.state.error or "invalid host reply")
  end
  self.host_chan = self.rpc and result.chan or nil
  return result.state
end

function Term:start_persistent()
  local host = require("noren.host")
  if not self.host then
    local argv, env = require("noren.shell").command(self.config.shell, self.config.shell_integration)
    local width, height = api.nvim_win_get_width(0), api.nvim_win_get_height(0)
    if self.config.layout == "float" then
      local geometry = float_geometry(self.config.float)
      width, height = geometry.width, geometry.height
    end
    local info, err = host.spawn(argv, vim.tbl_extend("force", env, { NOREN = "1" }), self.cwd, width, height)
    assert(info, "noren: " .. tostring(err))
    self.host = info
  end
  self.io, self.argv = self.host.io, self.host.argv
  self.request_id = math.floor(vim.uv.hrtime() / 1000)
  self.rpc = host.connect(self.host)
  if not self.rpc then
    return nil, "noren: the session is no longer reachable"
  end
  self.pending_output = {}
  relays[self.buf] = self
  local state, claim_err, interrupted = claim(self)
  if not state then
    return nil, claim_err, interrupted
  end

  local function fit(seg)
    return { width = math.min(seg[1], vim.o.columns), height = math.min(seg[2], vim.o.lines - vim.o.cmdheight) }
  end
  local win = api.nvim_open_win(
    self.buf,
    false,
    vim.tbl_extend("force", fit(state.segments[1]), {
      relative = "editor",
      row = 0,
      col = 0,
      hide = true,
      focusable = false,
      style = "minimal",
    })
  )
  local muted, deferred = false, 0
  local ok, err = pcall(function()
    api.nvim_create_autocmd("TermRequest", {
      buffer = self.buf,
      callback = function()
        deferred = deferred + 1
        vim.schedule(function()
          deferred = deferred - 1
        end)
      end,
    })
    self.chan = api.nvim_open_term(self.buf, {
      force_crlf = false,
      on_input = function(_, _, _, data)
        if not muted and deferred == 0 and self.rpc then
          self:send(data)
        end
      end,
    })
    self:attach()
    -- The last prompt marker may have been evicted. Replay can recover its screen
    -- position only if the marker is still present.
    self.at_prompt = state.at_prompt == true
    if state.unit then
      self.unit, self.integrated = state.unit, true
    end
    if state.cwd_uri then
      self:on_request("\27]7;" .. state.cwd_uri, { 1, 0 })
    end
    local function feed(data)
      muted = true
      api.nvim_chan_send(self.chan, data)
      muted = false
    end
    for _, seg in ipairs(state.segments) do
      api.nvim_win_set_config(win, fit(seg))
      feed(seg[3])
    end
    for _, data in ipairs(self.pending_output) do
      feed(data)
    end
    self.pending_output = nil
    self.feed = feed
  end)
  api.nvim_win_close(win, true)
  assert(ok, err)
  vim.bo[self.buf].filetype = "noren"
  api.nvim_create_autocmd("BufWipeout", {
    buffer = self.buf,
    callback = function()
      self:release()
      changed()
    end,
  })
  self.resize_autocmd = api.nvim_create_autocmd({ "WinResized", "VimResized", "BufWinEnter", "WinClosed" }, {
    callback = function()
      vim.schedule(function()
        self:sync_size()
      end)
    end,
  })
  local function watch()
    if self.rpc then
      if next(api.nvim_get_chan_info(self.rpc)) == nil then
        Term.relay_exit(self.buf)
      else
        vim.defer_fn(watch, 1000)
      end
    end
  end
  vim.defer_fn(watch, 1000)
  return true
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
      self.reported_cwd = dir
      vim.b[self.buf].noren_cwd = dir
      self:sync_cwd()
    end
  end
end

function Term:sync_cwd()
  local dir = self.reported_cwd
  if not (self.config.cwd_sync and dir and vim.fn.isdirectory(dir) == 1) then
    return
  end
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    api.nvim_win_call(win, function()
      vim.cmd.lcd(vim.fn.fnameescape(dir))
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
  self:send(key)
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
    self:send("\r")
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
  if self.integrated and self.at_prompt then
    local index
    if key == "I" then
      index = 0
    elseif key == "A" then
      index = -1
    elseif self.input_start then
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
