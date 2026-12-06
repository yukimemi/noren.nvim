-- The overlay: a float laid over the shell's command line that holds the shell's own
-- text, so any Normal-mode command edits it. The result goes back to the shell when
-- Insert mode starts (then Terminal mode continues in the shell), on <Esc>, on <CR>
-- (which also runs the command) and when the overlay loses focus.
local api = vim.api

local M = {}

---@param lines string[]
---@param row integer 1-indexed
---@param col integer byte
---@return integer UTF-16 index into the lines joined with "\n"
local function utf16_index(lines, row, col)
  local index = 0
  for i = 1, row - 1 do
    index = index + vim.str_utfindex(lines[i], "utf-16") + 1
  end
  return index + vim.str_utfindex(lines[row], "utf-16", math.min(col, #lines[row]))
end

---@param lines string[]
---@param index integer UTF-16 index into the lines joined with "\n"
---@return integer row, integer col
local function position(lines, index)
  for row, line in ipairs(lines) do
    local len = vim.str_utfindex(line, "utf-16")
    if index <= len or row == #lines then
      return row, vim.str_byteindex(line, "utf-16", math.min(index, len))
    end
    index = index - len - 1
  end
  error("unreachable")
end

---@param lines string[]
---@param width integer
---@return integer
local function height(lines, width)
  local rows = 0
  for _, line in ipairs(lines) do
    rows = rows + math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / width))
  end
  return rows
end

---@param term noren.Term
---@param line string the shell's command line
---@param index integer UTF-16 index to put the cursor at
---@param keys string Normal-mode keys to run in the overlay
function M.open(term, line, index, keys)
  local term_win = api.nvim_get_current_win()
  local lines = vim.split(line, "\n", { plain = true })
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  -- Not undoable: `u` must not empty the overlay.
  vim.bo[buf].undolevels = -1
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].undolevels = -123456

  local width = api.nvim_win_get_width(term_win) - vim.fn.getwininfo(term_win)[1].textoff
  local col = math.min(term.input_start[2], math.max(0, width - 20))
  local float_width = width - col
  local win = api.nvim_open_win(buf, true, {
    relative = "win",
    win = term_win,
    bufpos = { term.input_start[1] - 1, 0 },
    row = 0,
    col = col,
    width = float_width,
    height = height(lines, float_width),
    style = "minimal",
    zindex = (api.nvim_win_get_config(term_win).zindex or 50) + 1,
  })
  vim.wo[win].wrap = true
  vim.wo[win].winhighlight = "NormalFloat:Normal"
  api.nvim_win_set_cursor(win, { position(lines, index) })

  local done = false
  ---@param how "insert"|"normal"|"execute"|"leave"|"discard"
  local function finish(how)
    if done then
      return
    end
    local text = api.nvim_buf_get_lines(buf, 0, -1, false)
    local cursor = api.nvim_win_get_cursor(win)
    if how ~= "discard" then
      local ok, err =
        pcall(term.apply, term, table.concat(text, "\n"), utf16_index(text, cursor[1], cursor[2]), how == "execute")
      if not ok then
        vim.notify(
          "noren: could not queue the edit: " .. tostring(err) .. " (retry or <C-c> to discard)",
          vim.log.levels.WARN
        )
        if how == "insert" then
          vim.cmd.stopinsert()
        end
        return
      end
    end
    done = true
    local function close()
      if how ~= "leave" and api.nvim_win_is_valid(term_win) then
        api.nvim_set_current_win(term_win)
      end
      if api.nvim_win_is_valid(win) then
        api.nvim_win_close(win, true)
      end
      if how == "insert" or how == "execute" then
        vim.cmd.startinsert()
      elseif how == "normal" or how == "discard" then
        vim.cmd.stopinsert()
      end
    end
    -- Right away, so keys typed meanwhile (`<Esc>i…`) reach the terminal, not the overlay.
    -- A window cannot be closed while WinLeave runs for it.
    if how == "leave" then
      vim.schedule(close)
    else
      close()
    end
  end

  api.nvim_create_autocmd("InsertEnter", {
    buffer = buf,
    callback = function()
      vim.schedule(function()
        finish("insert")
      end)
    end,
  })
  api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    callback = function()
      finish("leave")
    end,
  })
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = buf,
    callback = function()
      if api.nvim_win_is_valid(win) then
        api.nvim_win_set_config(win, { height = height(api.nvim_buf_get_lines(buf, 0, -1, false), float_width) })
      end
    end,
  })
  vim.keymap.set("n", "<CR>", function()
    finish("execute")
  end, { buffer = buf, desc = "noren: run the edited command line" })
  vim.keymap.set("n", "<Esc>", function()
    finish("normal")
  end, { buffer = buf, desc = "noren: put the edited command line back into the shell" })
  vim.keymap.set("n", "<C-c>", function()
    finish("discard")
  end, { buffer = buf, desc = "noren: discard the edited command line" })

  -- Ahead of keys typed meanwhile (the motion after an operator): they belong after it.
  api.nvim_feedkeys(keys, "in", false)
end

return M
