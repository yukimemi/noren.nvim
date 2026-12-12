local api = vim.api
local M = {}

local sidebar

local function dispose(state)
  if sidebar == state then
    sidebar = nil
  end
  if state.timer then
    state.timer:stop()
    state.timer:close()
    state.timer = nil
  end
  if state.group then
    api.nvim_del_augroup_by_id(state.group)
    state.group = nil
  end
end

local function visible(state)
  return state == sidebar and api.nvim_win_is_valid(state.win) and api.nvim_win_get_buf(state.win) == state.buf
end

local function close(state)
  if not visible(state) then
    return
  end
  -- Closing the sidebar must not close the editor or a tab if its other splits
  -- have been closed in the meantime.
  local wins = api.nvim_tabpage_list_wins(api.nvim_win_get_tabpage(state.win))
  for _, win in ipairs(wins) do
    if win ~= state.win and api.nvim_win_get_config(win).relative == "" then
      api.nvim_win_close(state.win, false)
      return
    end
  end
  api.nvim_win_call(state.win, function()
    vim.cmd.enew()
    vim.cmd(
      "setlocal winfixwidth< number< relativenumber< cursorline< signcolumn< foldcolumn< breakindent< wrap< spell< list<"
    )
  end)
end

local function focused_entry(entries)
  local buf = api.nvim_get_current_buf()
  for _, entry in ipairs(entries) do
    if entry.term and entry.term.buf == buf then
      return entry
    end
  end
end

local function text(value)
  return (value:gsub("[%c]", " "))
end

local function refresh(state, preferred_id)
  if
    vim.v.exiting ~= vim.NIL
    or not visible(state)
    or api.nvim_win_get_tabpage(state.win) ~= api.nvim_get_current_tabpage()
  then
    return
  end
  local entries = require("noren").entries()
  local focused = focused_entry(entries)
  if focused then
    preferred_id = preferred_id or focused.id
  end

  local old_cursor = api.nvim_win_get_cursor(state.win)
  local old_row = old_cursor[1]
  local old_entry = state.rows[old_row]
  local directory_row = old_entry and state.rows[old_row - 1] == old_entry
  local initial = #state.lines == 0
  local selected_id = preferred_id or (old_entry and old_entry.id)
  local rows, lines, selected_row = {}, { "Noren sessions" }, nil
  for i, entry in ipairs(entries) do
    local row = #lines + 1
    local marker = entry.current and "*" or " "
    lines[row] = ("%s %d. %s [%s]"):format(marker, i, text(entry.label), entry.status)
    rows[row] = entry
    if entry.cwd then
      lines[row + 1] = "    " .. text(entry.cwd)
      rows[row + 1] = entry
    end
    if entry.id == selected_id or (not selected_id and initial and entry.current) then
      selected_row = row
      if old_entry and old_entry.id == entry.id and directory_row and entry.cwd then
        selected_row = row + 1
      end
    end
  end
  if #entries == 0 then
    lines[#lines + 1] = "No sessions (n to create)"
  end

  state.rows = rows
  local changed = not vim.deep_equal(lines, state.lines)
  if changed then
    vim.bo[state.buf].modifiable = true
    api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
    vim.bo[state.buf].modified = false
    vim.bo[state.buf].modifiable = false
    state.lines = lines
  end
  local row = selected_row or math.min(initial and 2 or old_row, #lines)
  if changed or row ~= old_row then
    local same_entry = old_entry and rows[row] and old_entry.id == rows[row].id
    local col = same_entry and math.min(old_cursor[2], #lines[row]) or 0
    api.nvim_win_set_cursor(state.win, { row, col })
  end
end

--- Refresh the open sidebar on the next main-loop turn, coalescing events.
function M.changed()
  local state = sidebar
  if not state or state.scheduled then
    return
  end
  state.scheduled = true
  vim.schedule(function()
    state.scheduled = false
    if visible(state) then
      refresh(state)
    else
      dispose(state)
    end
  end)
end

local function selected(state)
  local row = api.nvim_win_get_cursor(state.win)[1]
  local entry = state.rows[row]
  if entry then
    -- A detached session may have exited since the list was rendered. Never
    -- act on a different session just because its row number is now the same.
    for _, fresh in ipairs(require("noren").entries()) do
      if fresh.id == entry.id then
        return fresh
      end
    end
    refresh(state)
  end
end

local function create()
  local buf = api.nvim_create_buf(false, true)
  local bo = vim.bo[buf]
  bo.bufhidden = "wipe"
  bo.swapfile = false
  bo.filetype = "noren-sidebar"
  bo.modifiable = false
  local width = require("noren").config.sidebar_width
  local win = api.nvim_open_win(buf, true, { split = "left", win = -1, width = width })
  local wo = vim.wo[win]
  wo.winfixwidth = true
  wo.number = false
  wo.relativenumber = false
  wo.cursorline = true
  wo.signcolumn = "no"
  wo.foldcolumn = "0"
  wo.wrap = true
  wo.breakindent = true
  wo.spell = false
  wo.list = false

  local state = { buf = buf, win = win, rows = {}, lines = {}, timer = assert(vim.uv.new_timer()) }
  sidebar = state
  state.group = api.nvim_create_augroup("NorenSidebar", { clear = true })
  api.nvim_create_autocmd("WinClosed", {
    group = state.group,
    pattern = tostring(win),
    callback = function()
      dispose(state)
    end,
  })
  api.nvim_create_autocmd({ "BufWinLeave", "BufWipeout" }, {
    group = state.group,
    buffer = buf,
    callback = function()
      dispose(state)
    end,
  })
  api.nvim_create_autocmd("BufEnter", {
    group = state.group,
    callback = M.changed,
  })
  state.timer:start(500, 500, M.changed)

  local function map(key, fn, desc)
    vim.keymap.set("n", key, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
  end
  map("<CR>", function()
    local entry = selected(state)
    if entry then
      require("noren").select(entry)
      M.changed()
    end
  end, "Focus noren session")
  map("n", function()
    for _, term in ipairs(require("noren").list()) do
      term:hide()
    end
    require("noren").open(true)
    M.changed()
  end, "New noren session")
  map("r", function()
    refresh(state)
  end, "Refresh noren sessions")
  map("d", function()
    local entry = selected(state)
    if not entry then
      return
    end
    if not entry.host then
      vim.notify("Only persistent sessions can be detached", vim.log.levels.INFO)
    elseif entry.term then
      require("noren").detach(entry)
      M.changed()
    end
  end, "Detach persistent noren session")
  map("q", function()
    close(state)
  end, "Close noren sidebar")
  return state
end

--- Open or focus a sidebar; toggle it closed if it already has focus.
function M.toggle()
  if sidebar and not visible(sidebar) then
    dispose(sidebar)
  end
  if sidebar and visible(sidebar) then
    if api.nvim_get_current_win() == sidebar.win then
      close(sidebar)
      return
    elseif api.nvim_win_get_tabpage(sidebar.win) ~= api.nvim_get_current_tabpage() then
      close(sidebar)
    end
  end

  local entries = require("noren").entries()
  local focused = focused_entry(entries)
  local preferred_id = focused and focused.id
  -- Existing floats already leave room for the sidebar. On first opening,
  -- hide any full-width noren floats so the list is visible.
  for _, entry in ipairs(entries) do
    if not preferred_id and entry.current then
      preferred_id = entry.id
    end
    if entry.term and not sidebar then
      for _, win in ipairs(entry.term:wins()) do
        if api.nvim_win_get_config(win).relative ~= "" then
          api.nvim_win_close(win, false)
        end
      end
    end
  end
  vim.cmd.stopinsert()
  local state = sidebar or create()
  api.nvim_set_current_win(state.win)
  refresh(state, preferred_id)
end

return M
