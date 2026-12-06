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

local function wait(expr, what)
  local ok = child.lua("return vim.wait(20000, function() return " .. expr .. " end, 20)")
  assert(ok, "timed out waiting for " .. what)
end

-- No profile, no predictions (their ghost text would trail the typed text), no history written
-- to the user's file. `before` runs before noren's integration loads (e.g. a prompt function),
-- `after` once it has switched PSReadLine to Emacs mode, which resets key handlers.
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
        before or "",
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
