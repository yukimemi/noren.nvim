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

local function skip_unless(shell)
  if shell ~= "pwsh" and vim.fn.has("win32") == 1 then
    MiniTest.skip(shell .. " integration is not tested on Windows")
  end
  if vim.fn.executable(shell) == 0 then
    MiniTest.skip(shell .. " is not installed")
  end
  if shell == "bash" then
    local version = vim.fn.system({ "bash", "-c", "echo $((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1]))" })
    if tonumber(version) < 404 then
      MiniTest.skip("noren needs bash 4.4 or newer, found " .. vim.trim(version))
    end
  elseif shell == "fish" then
    local version = vim.fn.system({ "fish", "--version" }):match("(%d+%.%d+%.%d+)")
    if not version or vim.version.lt(version, "4.3.0") then
      MiniTest.skip("noren needs fish 4.3 or newer, found " .. tostring(version))
    end
  end
end

--- Start a terminal running `shell` and wait for its first prompt.
---
--- pwsh: no profile, no predictions (their ghost text would trail the typed text), no history
--- written to the user's file; `opts.before` runs before noren's integration loads, `opts.after`
--- once it has switched PSReadLine to Emacs mode (which resets key handlers).
---
--- bash / zsh / fish: an empty HOME whose rc turns on vi mode (noren must win over it)
--- and sets the prompt, so the rc must have been sourced.
---@param shell "pwsh"|"bash"|"zsh"|"fish"
---@param opts? { prompt: string?, before: string?, after: string?, argv: string[]? }
local function open(shell, opts)
  opts = opts or {}
  skip_unless(shell)
  -- Short, so command lines do not wrap with long checkout paths.
  local prompt = opts.prompt or "PS> "
  if shell == "pwsh" then
    local script = child.lua_get('require("noren.shell").pwsh_script'):gsub("'", "''")
    child.lua('require("noren").setup({ shell = ..., shell_integration = false })', {
      {
        "pwsh",
        "-NoLogo",
        "-NoProfile",
        "-NoExit",
        "-Command",
        ("Set-PSReadLineOption -PredictionSource None -HistorySaveStyle SaveNothing; %s; . '%s'; %s"):format(
          opts.before or ("function global:prompt { '%s' }"):format(prompt),
          script,
          opts.after or ""
        ),
      },
    })
  else
    local home = child.fn.tempname()
    child.fn.mkdir(home, "p")
    if shell == "fish" then
      local config = vim.fs.joinpath(home, "fish")
      child.fn.mkdir(config, "p")
      child.fn.writefile({
        "fish_vi_key_bindings",
        "set -g fish_history ''",
        ("function fish_prompt; printf '%s'; end"):format(prompt),
      }, vim.fs.joinpath(config, "config.fish"))
      child.lua("vim.env.XDG_CONFIG_HOME = ...; vim.env.XDG_DATA_HOME = ...", { home })
    else
      local rc = shell == "bash" and { ".bashrc", "set -o vi", "PS1='%s'" } or { ".zshrc", "bindkey -v", "PROMPT='%s'" }
      child.fn.writefile({ rc[2], rc[3]:format(prompt) }, vim.fs.joinpath(home, rc[1]))
      if shell == "bash" then
        child.fn.writefile({ "PROMPT_COMMAND='history -a;'" }, vim.fs.joinpath(home, rc[1]), "a")
      end
    end
    child.lua(
      "vim.env.HOME = ...; vim.env.ZDOTDIR = nil; vim.env.LC_ALL = select(2, ...)",
      { home, vim.fn.has("mac") == 1 and "en_US.UTF-8" or "C.UTF-8" }
    )
    child.lua('require("noren").setup({ shell = ... })', { opts.argv or shell })
  end
  child.lua('require("noren").open()')
  wait('require("noren").list()[1].at_prompt and require("noren").list()[1].integrated', "the prompt")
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

local function overlay_open()
  return child.lua_get("vim.bo.buftype") == "nofile"
end

-- The editing keys wait for the shell's answer before the overlay opens.
local function wait_overlay(line)
  wait(("vim.bo.buftype == 'nofile' and vim.api.nvim_get_current_line() == %q"):format(line), "the overlay: " .. line)
end

local commands = {
  pwsh = { sleep = "Start-Sleep 3", cd = "Set-Location '%s'" },
  bash = { sleep = "sleep 3", cd = "cd '%s'" },
  zsh = { sleep = "sleep 3", cd = "cd '%s'" },
  fish = { sleep = "sleep 3", cd = "cd '%s'" },
}

-- Every shell noren integrates with goes through the same cases.
T["shell"] = MiniTest.new_set({ parametrize = { { "pwsh" }, { "bash" }, { "zsh" }, { "fish" } } })
local S = T["shell"]

S["Esc leaves Terminal mode only while the shell waits at the prompt"] = function(shell)
  open(shell)
  eq(child.api.nvim_get_mode().mode, "t")
  child.type_keys("<Esc>")
  eq(child.api.nvim_get_mode().mode, "nt")

  -- `i` waits for the shell to take the cursor move before entering Terminal mode.
  child.type_keys("i")
  wait('vim.api.nvim_get_mode().mode == "t"', "Terminal mode")
  -- Ends on its own: CI runners may start processes that ignore Ctrl-C.
  type_text(commands[shell].sleep)
  child.type_keys("<CR>")
  wait('not require("noren").list()[1].at_prompt', "the command to start")
  child.type_keys("<Esc>")
  eq(child.api.nvim_get_mode().mode, "t")
  wait('require("noren").list()[1].at_prompt', "the prompt after the command")
end

S["i / a / I / A move the shell cursor to the Neovim cursor"] = function(shell)
  open(shell)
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

S["cursor sync counts characters, not bytes or cells, under a Japanese prompt"] = function(shell)
  -- Short enough not to wrap: a wide character cannot start in the last cell of a row.
  open(shell, { prompt = "日本語> " })
  type_text("漢字かなabc")
  wait_line_ends("漢字かなabc")
  child.type_keys("<Esc>", "F", "か", "i", "X")
  wait_line_ends("漢字Xかなabc")
  child.type_keys("<Esc>")
  to_prompt_start()
  child.type_keys("i", "Y")
  wait_line_ends("日本語> Y漢字Xかなabc")
end

S["cursor sync follows a command line that wraps over several rows"] = function(shell)
  open(shell)
  local before, after = ("-"):rep(70), ("="):rep(70)
  type_text(before .. "Q" .. after)
  wait_line_ends(before .. "Q" .. after)
  child.type_keys("<Esc>", "?", "Q", "<CR>", "i", "Z")
  wait_line_ends(before .. "ZQ" .. after)
  child.type_keys("<Esc>", "?", "Z", "<CR>", "a", "Y")
  wait_line_ends(before .. "ZYQ" .. after)
end

S["an operator edits the command line in the overlay; <Esc> puts it back"] = function(shell)
  open(shell)
  type_text("echo hello world")
  wait_line_ends("echo hello world")
  child.type_keys("<Esc>", "F", "h", "d", "w")
  wait_overlay("echo world")
  child.type_keys("<Esc>")
  wait_line_ends("echo world")
  wait('vim.api.nvim_get_mode().mode == "nt" and vim.bo.buftype == "terminal"', "the terminal in Normal mode")
  -- The shell cursor follows the overlay's: typing goes where `dw` left off.
  child.type_keys("i", "X")
  wait_line_ends("echo Xworld")
end

S["entering Insert mode in the overlay continues in the shell"] = function(shell)
  open(shell)
  type_text("echo hello world")
  wait_line_ends("echo hello world")
  child.type_keys("<Esc>", "F", "h", "c", "w")
  wait('vim.api.nvim_get_mode().mode == "t"', "Terminal mode")
  eq(overlay_open(), false)
  type_text("bye")
  wait_line_ends("echo bye world")
end

S["<CR> in the overlay runs the edited command"] = function(shell)
  open(shell)
  type_text("echo abcd")
  wait_line_ends("echo abcd")
  child.type_keys("<Esc>", "F", "b", "x")
  wait_overlay("echo acd")
  child.type_keys("<CR>")
  wait('vim.tbl_contains(vim.api.nvim_buf_get_lines(0, 0, -1, false), "acd")', "the command's output")
  wait('require("noren").list()[1].at_prompt', "the next prompt")
end

S["the overlay holds the shell's text and cursor in the shell's own unit"] = function(shell)
  open(shell)
  type_text("echo 😀あいう")
  wait_line_ends("echo 😀あいう")
  -- `/` rather than `F`: where Normal mode puts the cursor after an emoji varies by platform.
  child.type_keys("<Esc>", "/", "い", "<CR>", "x")
  wait_overlay("echo 😀あう")
  child.type_keys("<Esc>")
  wait('vim.bo.buftype == "terminal"', "the terminal")
  -- On う, after "echo 😀あ": index 8 in UTF-16 (PSReadLine; 😀 is two units), 7 in characters
  -- (zsh, fish, bash 5+), 12 in bytes (bash 4.4).
  local state = child.lua_get('require("noren").list()[1]:query()')
  local unit = child.lua_get('require("noren").list()[1].unit')
  eq(state, { line = "echo 😀あう", cursor = ({ ["utf-16"] = 8, ["utf-32"] = 7, ["utf-8"] = 12 })[unit] })
end

S["OSC 7 follows the shell's directory with :lcd, spaces and Japanese included"] = function(shell)
  open(shell)
  local dir = vim.fs.joinpath(child.fn.tempname(), "a b 日本")
  child.fn.mkdir(dir, "p")
  type_text(commands[shell].cd:format(dir))
  child.type_keys("<CR>")
  wait(("vim.b.noren_cwd and vim.uv.fs_realpath(vim.b.noren_cwd) == vim.uv.fs_realpath(%q)"):format(dir), "OSC 7")
  eq(real(child.fn.getcwd(0)), real(dir))
end

S["exit closes the terminal"] = function(shell)
  open(shell)
  local buf = child.api.nvim_get_current_buf()
  type_text("exit")
  child.type_keys("<CR>")
  wait(("not vim.api.nvim_buf_is_valid(%d)"):format(buf), "the buffer to be wiped")
  eq(child.lua_get('#require("noren").list()'), 0)
end

T["fish preserves empty and multiline buffers in the editor protocol"] = function()
  open("fish", { argv = { "fish", "--" } })
  child.lua([[
    local term = require("noren").list()[1]
    local expected = "echo 'a\n日本'\n"
    term:apply(expected, -1)
    assert(vim.deep_equal(term:query(), { line = expected, cursor = vim.str_utfindex(expected, "utf-32") }))
    term:apply("", -1)
    assert(vim.deep_equal(term:query(), { line = "", cursor = 0 }))
  ]])
end

T["toggle hides and restores the same shell"] = function()
  open("pwsh")
  local buf = child.api.nvim_get_current_buf()
  child.lua('require("noren").toggle()')
  eq(#child.fn.win_findbuf(buf), 0)
  child.lua('require("noren").toggle()')
  eq(child.api.nvim_get_current_buf(), buf)
  eq(child.lua_get('require("noren").list()[1].at_prompt'), true)
end

T["a pwsh prompt repainted while typing (InvokePrompt) keeps the prompt state"] = function()
  open("pwsh", {
    after = "Set-PSReadLineKeyHandler -Chord Ctrl+g -ScriptBlock { "
      .. "[Microsoft.PowerShell.PSConsoleReadLine]::InvokePrompt(); "
      .. '[Console]::Write("$([char]27)]1337;repainted$([char]7)") }',
  })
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

T["a late query answer does not satisfy the next query"] = function()
  child.lua([[
    local term = require("noren.term").new({ query_timeout = 200 })
    local function answer(id, line)
      local payload = vim.base64.encode(("%010d\n0\n%s"):format(id, line))
      term:on_request("\27]1337;noren-state;" .. payload, { 1, 0 })
    end
    -- No shell: count requests without sending keys.
    term.queue = function(self)
      self.request_id = self.request_id + 1
      return vim.fs.joinpath(self.io, "none"), ("%010d"):format(self.request_id)
    end
    assert(term:query() == nil)
    vim.schedule(function()
      answer(1, "old")
      vim.defer_fn(function() answer(2, "new") end, 20)
    end)
    assert(term:query().line == "new")
    vim.fn.delete(term.io, "rf")
  ]])
end

T["an unhandled query does not prevent the next query from succeeding"] = function()
  open("pwsh")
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
  open("pwsh")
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

T["legacy readiness does not enable editing"] = function()
  child.lua([[
    local term = require("noren.term").new({})
    term:on_request("\27]133;B", { 1, 0 })
    term:on_request("\27]1337;noren-ready", { 1, 0 })
    assert(not term:editable())
    term:on_request("\27]1337;noren-ready;utf-32", { 1, 0 })
    assert(term:editable() and term.unit == "utf-32")
    vim.fn.delete(term.io, "rf")
  ]])
end

T["a stalled claimed apply does not send Enter"] = function()
  child.lua([[
    local term = require("noren.term").new({ query_timeout = 20 })
    local send = vim.api.nvim_chan_send
    local sent = {}
    term.queue = function(self)
      local path = vim.fs.joinpath(self.io, "apply.req")
      vim.fn.writefile({}, path .. ".claimed")
      return path
    end
    vim.api.nvim_chan_send = function(_, key)
      sent[#sent + 1] = key
    end
    local ok = pcall(term.apply, term, "echo stale", 0, true)
    vim.api.nvim_chan_send = send
    assert(not ok and #sent == 0)
    vim.fn.delete(term.io, "rf")
  ]])
end

T["a completed apply must confirm success before Enter"] = function()
  child.lua([[
    local term = require("noren.term").new({ query_timeout = 100 })
    local send = vim.api.nvim_chan_send
    local sent = {}
    local success = false
    term.queue = function(self)
      local path = vim.fs.joinpath(self.io, "apply.req")
      local claimed = path .. ".claimed"
      vim.fn.writefile({}, claimed)
      vim.schedule(function()
        if success then
          assert(os.rename(claimed, claimed .. ".applied"))
        else
          assert(os.remove(claimed))
        end
      end)
      return path
    end
    vim.api.nvim_chan_send = function(_, key)
      sent[#sent + 1] = key
    end
    assert(not pcall(term.apply, term, "echo stale", 0, true) and #sent == 0)
    success = true
    term:apply("echo current", 0, true)
    vim.api.nvim_chan_send = send
    assert(#sent == 1 and sent[1] == "\r")
    vim.fn.delete(term.io, "rf")
  ]])
end

return T
