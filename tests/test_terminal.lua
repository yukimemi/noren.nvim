local child = MiniTest.new_child_neovim()
local eq = MiniTest.expect.equality

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      child.restart({ "-u", "NONE" })
      child.lua("vim.opt.runtimepath:prepend(...)", { vim.fn.getcwd() })
      child.cmd("runtime plugin/noren.lua")
      if vim.fn.has("win32") == 1 then
        -- The child's stdio are pipes. Neovim's ConPTY jobs inherit inheritable std handles, so
        -- pwsh would write into those pipes instead of the terminal. Real sessions run in a
        -- console and are unaffected.
        child.lua([[
          local ffi = require("ffi")
          ffi.cdef("int SetStdHandle(unsigned long, void*);")
          for _, handle in ipairs({ 0xFFFFFFF6, 0xFFFFFFF5, 0xFFFFFFF4 }) do
            ffi.C.SetStdHandle(handle, nil)
          end
        ]])
      end
    end,
    post_once = child.stop,
  },
})

-- Polls from this side: a `vim.wait` inside the child would nest in the one an editing key
-- runs while it waits for the shell, and neither could finish.
local function wait(expr, what)
  local deadline = vim.uv.hrtime() + 20e9
  repeat
    if child.lua_get(expr) then
      return
    end
    vim.uv.sleep(20)
  until vim.uv.hrtime() > deadline
  error("timed out waiting for " .. what)
end

-- No profile, no predictions (their ghost text would trail the typed text), no history written
-- to the user's file. `before` runs before noren's integration loads; by default it sets a
-- short prompt, so command lines do not wrap with long checkout paths. `after` runs once
-- the integration has switched PSReadLine to Emacs mode, which resets key handlers.
local function open(before, after)
  local script = child.lua_get('require("noren.shell").pwsh_script'):gsub("'", "''")
  child.lua('require("noren").setup({ shell = ..., shell_integration = false })', {
    {
      "pwsh",
      "-NoLogo",
      "-NoProfile",
      "-NoExit",
      "-Command",
      ("Set-PSReadLineOption -PredictionSource None -HistorySaveStyle SaveNothing; %s; . '%s'; %s"):format(
        before or "function global:prompt { 'PS> ' }",
        script,
        after or ""
      ),
    },
  })
  child.lua('require("noren").open()')
  wait('require("noren").list()[1].at_prompt', "the prompt")
end

-- Rows are joined without separators, so a command line that soft-wraps reads as one line.
local function wait_line_ends(text)
  wait(("vim.endswith(vim.trim(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false))), %q)"):format(text), text)
end

local function type_text(text)
  child.type_keys(text)
end

-- First column of the row where the prompt ends (`0` lands on a later row when the prompt wraps).
local function to_prompt_start()
  child.lua('vim.api.nvim_win_set_cursor(0, { require("noren").list()[1].input_start[1], 0 })')
end

local function real(path)
  return vim.fs.normalize(child.lua_get("vim.uv.fs_realpath(...)", { path }))
end

T["Esc leaves Terminal mode only while the shell waits at the prompt"] = function()
  open()
  eq(child.api.nvim_get_mode().mode, "t")
  child.type_keys("<Esc>")
  eq(child.api.nvim_get_mode().mode, "nt")

  child.type_keys("i")
  eq(child.api.nvim_get_mode().mode, "t")
  -- Ends on its own: CI runners may start processes that ignore Ctrl-C.
  type_text("Start-Sleep 3")
  child.type_keys("<CR>")
  wait('not require("noren").list()[1].at_prompt', "the command to start")
  child.type_keys("<Esc>")
  eq(child.api.nvim_get_mode().mode, "t")
  wait('require("noren").list()[1].at_prompt', "the prompt after the command")
end

T["a prompt repainted while typing (InvokePrompt) keeps the prompt state"] = function()
  open(
    nil,
    "Set-PSReadLineKeyHandler -Chord Ctrl+g -ScriptBlock { "
      .. "[Microsoft.PowerShell.PSConsoleReadLine]::InvokePrompt(); "
      .. '[Console]::Write("$([char]27)]1337;repainted$([char]7)") }'
  )
  child.lua([[
    _G.repainted = false
    vim.api.nvim_create_autocmd("TermRequest", {
      callback = function(ev)
        _G.repainted = _G.repainted or ev.data.sequence:find("1337;repainted", 1, true) ~= nil
      end,
    })
  ]])
  type_text("abc")
  wait_line_ends("abc")
  child.type_keys("<C-g>")
  wait("_G.repainted", "a prompt repaint")
  eq(child.lua_get('require("noren").list()[1].at_prompt'), true)
  child.type_keys("<Esc>")
  eq(child.api.nvim_get_mode().mode, "nt")
end

T["i / a / I / A move the shell cursor to the Neovim cursor"] = function()
  open()
  type_text("abcdef")
  wait_line_ends("abcdef")

  child.type_keys("<Esc>", "F", "c", "i", "X")
  wait_line_ends("abXcdef")
  child.type_keys("<Esc>", "F", "X", "a", "W")
  wait_line_ends("abXWcdef")
  child.type_keys("<Esc>", "I", "Y")
  wait_line_ends("YabXWcdef")
  child.type_keys("<Esc>", "0", "A", "Z")
  wait_line_ends("YabXWcdefZ")
  -- Inside the prompt, before the command line: clamps to its start.
  child.type_keys("<Esc>")
  to_prompt_start()
  child.type_keys("i", "V")
  wait_line_ends("VYabXWcdefZ")
end

T["cursor sync counts characters, not bytes or cells, under a Japanese prompt"] = function()
  -- Short enough not to wrap: a wide character cannot start in the last cell of a row.
  open("function global:prompt { '日本語> ' }")
  type_text("漢字かなabc")
  wait_line_ends("漢字かなabc")
  child.type_keys("<Esc>", "F", "か", "i", "X")
  wait_line_ends("漢字Xかなabc")
  child.type_keys("<Esc>")
  to_prompt_start()
  child.type_keys("i", "Y")
  wait_line_ends("日本語> Y漢字Xかなabc")
end

T["cursor sync follows a command line that wraps over several rows"] = function()
  open()
  local before, after = ("-"):rep(70), ("="):rep(70)
  type_text(before .. "Q" .. after)
  wait_line_ends(before .. "Q" .. after)
  child.type_keys("<Esc>", "?", "Q", "<CR>", "i", "Z")
  wait_line_ends(before .. "ZQ" .. after)
  child.type_keys("<Esc>", "?", "Z", "<CR>", "a", "Y")
  wait_line_ends(before .. "ZYQ" .. after)
end

local function overlay_open()
  return child.lua_get("vim.bo.buftype") == "nofile"
end

-- The editing keys wait for the shell's answer before the overlay opens.
local function wait_overlay(line)
  wait(("vim.bo.buftype == 'nofile' and vim.api.nvim_get_current_line() == %q"):format(line), "the overlay: " .. line)
end

T["an operator edits the command line in the overlay; <Esc> puts it back"] = function()
  open()
  type_text("echo hello world")
  wait_line_ends("echo hello world")
  child.type_keys("<Esc>", "F", "h", "d", "w")
  wait_overlay("echo world")
  child.type_keys("<Esc>")
  wait_line_ends("echo world")
  eq(child.api.nvim_get_mode().mode, "nt")
  eq(overlay_open(), false)
  -- The shell cursor follows the overlay's: typing goes where `dw` left off.
  child.type_keys("i", "X")
  wait_line_ends("echo Xworld")
end

T["entering Insert mode in the overlay continues in the shell"] = function()
  open()
  type_text("echo hello world")
  wait_line_ends("echo hello world")
  child.type_keys("<Esc>", "F", "h", "c", "w")
  wait('vim.api.nvim_get_mode().mode == "t"', "Terminal mode")
  eq(overlay_open(), false)
  type_text("bye")
  wait_line_ends("echo bye world")
end

T["<CR> in the overlay runs the edited command"] = function()
  open()
  type_text("echo abcd")
  wait_line_ends("echo abcd")
  child.type_keys("<Esc>", "F", "b", "x")
  wait_overlay("echo acd")
  child.type_keys("<CR>")
  wait('vim.tbl_contains(vim.api.nvim_buf_get_lines(0, 0, -1, false), "acd")', "the command's output")
  wait('require("noren").list()[1].at_prompt', "the next prompt")
end

T["a failed queue write keeps the overlay and does not execute the old command"] = function()
  open()
  type_text("echo abcd")
  wait_line_ends("echo abcd")
  child.type_keys("<Esc>", "F", "b", "x")
  wait_overlay("echo acd")
  child.lua([[
    local term = require("noren").list()[1]
    vim.fn.delete(term.io, "rf")
  ]])
  child.type_keys("<CR>")
  wait_overlay("echo acd")
  child.lua([[
    local term = require("noren").list()[1]
    vim.fn.mkdir(term.io, "p")
    assert(term:query().line == "echo abcd")
  ]])
  child.type_keys("<CR>")
  wait('vim.tbl_contains(vim.api.nvim_buf_get_lines(0, 0, -1, false), "acd")', "the command's output")
end

T["a late query answer does not satisfy the next query"] = function()
  child.lua([[
    local term = require("noren.term").new({ query_timeout = 200 })
    local function answer(id, line)
      local payload = vim.base64.encode(vim.json.encode({ id = id, line = line, cursor = 0 }))
      term:on_request("\27]1337;noren-state;" .. payload, { 1, 0 })
    end
    term.queue = function(self)
      self.request_id = self.request_id + 1
      return tostring(self.request_id)
    end
    assert(term:query() == nil)
    vim.schedule(function()
      answer("1", "old")
      vim.defer_fn(function() answer("2", "new") end, 20)
    end)
    assert(term:query().line == "new")
    vim.fn.delete(term.io, "rf")
  ]])
end

T["an unhandled query does not prevent the next query from succeeding"] = function()
  open()
  type_text("echo current")
  wait_line_ends("echo current")
  child.lua([[
    local term = require("noren").list()[1]
    local send = vim.api.nvim_chan_send
    vim.api.nvim_chan_send = function() end
    local state = term:query()
    vim.api.nvim_chan_send = send
    assert(state == nil)
    assert(term:query().line == "echo current")
  ]])
end

T["an unhandled execute request cannot run during a later cursor movement"] = function()
  open()
  type_text("echo current")
  wait_line_ends("echo current")
  child.lua([[
    local term = require("noren").list()[1]
    local send = vim.api.nvim_chan_send
    vim.api.nvim_chan_send = function() end
    local ok = pcall(term.apply, term, "echo stale", 0, true)
    vim.api.nvim_chan_send = send
    assert(not ok)
    term:apply(nil, 0)
    local state = term:query()
    assert(state.line == "echo current" and state.cursor == 0)
  ]])
end

T["failed writes and flushes never publish apply requests"] = function()
  child.lua([[
    local term = require("noren.term").new({})
    local open = io.open
    for _, failure in ipairs({ "write", "close" }) do
      io.open = function()
        return {
          write = function() if failure == "write" then return nil, "write failed" end return true end,
          close = function() if failure == "close" then return nil, "close failed" end return true end,
        }
      end
      local ok, err = pcall(term.apply, term, "echo edited", 0, true)
      io.open = open
      assert(not ok and tostring(err):find(failure .. " failed", 1, true))
      assert(#vim.fn.globpath(term.io, "*.json", false, true) == 0)
    end
    vim.fn.delete(term.io, "rf")
  ]])
end

T["the overlay holds the shell's text and counts UTF-16 like PSReadLine"] = function()
  open()
  type_text("echo 😀あいう")
  wait_line_ends("echo 😀あいう")
  child.type_keys("<Esc>", "F", "い", "x")
  wait_overlay("echo 😀あう")
  child.type_keys("<Esc>", "i", "Z")
  -- Asks PSReadLine: after a Replace, ConPTY may draw the emoji as "??" until the line is redrawn.
  wait('require("noren").list()[1]:query().line == "echo 😀あZう"', "the shell's line: echo 😀あZう")
end

T["OSC 7 follows the shell's directory with :lcd"] = function()
  open()
  local dir = child.fn.tempname()
  child.fn.mkdir(dir, "p")
  type_text(("Set-Location '%s'"):format(dir))
  child.type_keys("<CR>")
  wait(("vim.b.noren_cwd and vim.uv.fs_realpath(vim.b.noren_cwd) == vim.uv.fs_realpath(%q)"):format(dir), "OSC 7")
  eq(real(child.fn.getcwd(0)), real(dir))
end

T["exit closes the terminal"] = function()
  open()
  local buf = child.api.nvim_get_current_buf()
  type_text("exit")
  child.type_keys("<CR>")
  wait(("not vim.api.nvim_buf_is_valid(%d)"):format(buf), "the buffer to be wiped")
  eq(child.lua_get('#require("noren").list()'), 0)
end

T["toggle hides and restores the same shell"] = function()
  open()
  local buf = child.api.nvim_get_current_buf()
  child.lua('require("noren").toggle()')
  eq(#child.fn.win_findbuf(buf), 0)
  child.lua('require("noren").toggle()')
  eq(child.api.nvim_get_current_buf(), buf)
  eq(child.lua_get('require("noren").list()[1].at_prompt'), true)
end

return T
