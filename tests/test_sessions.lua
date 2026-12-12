local child = MiniTest.new_child_neovim()
local other = MiniTest.new_child_neovim()
local eq = MiniTest.expect.equality
local state_dir

local function start()
  child.start({ "-u", "NONE" })
  child.lua(
    [[
    vim.opt.runtimepath:prepend(vim.fn.getcwd())
    vim.env.XDG_STATE_HOME = ...
    vim.cmd('runtime plugin/noren.lua')
    if vim.fn.has('win32') == 1 then
      local ffi = require('ffi')
      ffi.cdef('int SetStdHandle(unsigned long, void*);')
      for _, handle in ipairs({ 0xFFFFFFF6, 0xFFFFFFF5, 0xFFFFFFF4 }) do
        ffi.C.SetStdHandle(handle, nil)
      end
    end
  ]],
    { state_dir }
  )
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      state_dir = vim.fn.tempname()
      start()
    end,
    post_case = function()
      other.stop()
      if not child.is_running() then
        start()
      end
      child.lua([[
        local host = require('noren.host')
        for _, info in ipairs(host.list()) do
          local rpc = host.connect(info)
          if rpc then
            vim.rpcnotify(rpc, 'nvim_exec_lua', 'return _G.noren_stop()', {})
            vim.fn.chanclose(rpc)
          end
        end
        vim.wait(5000, function() return #host.list() == 0 end, 20)
      ]])
      child.stop()
      vim.fn.delete(state_dir, "rf")
    end,
  },
})

local function wait(expr)
  local deadline = vim.uv.hrtime() + 20e9
  repeat
    if child.lua_get(expr) then
      return
    end
    vim.uv.sleep(20)
  until vim.uv.hrtime() > deadline
  error("timed out waiting for " .. expr)
end

local function setup(persist)
  if vim.fn.executable("pwsh") == 0 then
    MiniTest.skip("pwsh is not installed")
  end
  child.lua(
    [[
    local script = require('noren.shell').pwsh_script:gsub("'", "''")
    require('noren').setup({
      shell = { 'pwsh', '-NoLogo', '-NoProfile', '-NoExit', '-Command',
        "Set-PSReadLineOption -PredictionSource None -HistorySaveStyle SaveNothing; function global:prompt { 'PS> ' }; . '" .. script .. "'" },
      shell_integration = false,
      start_insert = false,
      persist = ...,
    })
  ]],
    { persist }
  )
end

T["sidebar switches between independent shells"] = function()
  setup(false)
  child.cmd("Noren")
  wait('require("noren").list()[1].at_prompt')
  local first = child.api.nvim_get_current_buf()
  child.cmd("Noren!")
  wait('require("noren").list()[2].at_prompt')
  local second = child.api.nvim_get_current_buf()
  eq(first == second, false)

  child.cmd("NorenSessions")
  eq(child.lua_get("vim.bo.filetype"), "noren-sidebar")
  local sidebar = child.api.nvim_get_current_win()
  local sidebar_right = child.api.nvim_win_get_position(sidebar)[2] + child.api.nvim_win_get_width(sidebar)
  eq(child.lua_get('#require("noren").entries()'), 2)
  child.api.nvim_win_set_cursor(0, { 3, 5 })
  vim.uv.sleep(650)
  eq(child.api.nvim_win_get_cursor(0), { 3, 5 })
  child.api.nvim_win_set_cursor(0, { 2, 0 })
  child.type_keys("<CR>")
  eq(child.api.nvim_get_current_buf(), first)
  eq(child.lua_get('#require("noren").list()[2]:wins()'), 0)
  eq(child.api.nvim_win_is_valid(sidebar), true)
  eq(child.api.nvim_win_get_position(0)[2] >= sidebar_right, true)
  child.cmd("Noren")
  eq(child.api.nvim_get_current_buf(), first)

  child.cmd("NorenSessions")
  child.type_keys("n")
  wait('#require("noren").list() == 3 and require("noren").list()[3].at_prompt')
  child.cmd("NorenSessions")
  child.type_keys("q")
  eq(child.lua_get("vim.bo.filetype == 'noren-sidebar'"), false)
  eq(child.lua_get('#require("noren").list()'), 3)
end

T["reopening a shell skips unreported and deleted working directories"] = function()
  child.lua([[
    local root = vim.fn.getcwd()
    local initial = vim.fn.tempname()
    vim.fn.mkdir(initial, "p")
    vim.cmd.cd(vim.fn.fnameescape(initial))
    require("noren").setup({
      shell = { vim.v.progpath, "--headless", "-u", "NONE" },
      shell_integration = false,
      start_insert = false,
    })
    _G.term = require("noren.term").new(require("noren").config)
    vim.cmd.cd(vim.fn.fnameescape(root))
    _G.term:show()
    _G.initial, _G.root = initial, root
  ]])
  child.lua([[
    _G.term:hide()
    vim.cmd.cd(vim.fn.fnameescape(_G.root))
    _G.term:show()
  ]])
  eq(child.lua_get("vim.uv.fs_realpath(vim.fn.getcwd())"), child.lua_get("vim.uv.fs_realpath(_G.root)"))
  child.lua([[
    _G.term:hide()
    assert(vim.fn.delete(_G.initial, "rf") == 0)
    _G.term:show()
  ]])
  eq(child.api.nvim_get_current_buf(), child.lua_get("_G.term.buf"))
  eq(child.lua_get("vim.uv.fs_realpath(vim.fn.getcwd())"), child.lua_get("vim.uv.fs_realpath(_G.root)"))
  child.lua([[
    local reported = vim.fn.tempname()
    vim.fn.mkdir(reported, "p")
    local path = reported:gsub("\\", "/")
    if path:match("^%a:") then
      path = "/" .. path
    end
    _G.term:on_request("\27]7;file://localhost" .. path, { 1, 0 })
    assert(vim.uv.fs_realpath(vim.fn.getcwd()) == vim.uv.fs_realpath(reported))
    _G.term:hide()
    assert(vim.fn.delete(reported, "rf") == 0)
    _G.term:show()
  ]])
  eq(child.api.nvim_get_current_buf(), child.lua_get("_G.term.buf"))
  eq(child.lua_get("vim.uv.fs_realpath(vim.fn.getcwd())"), child.lua_get("vim.uv.fs_realpath(_G.root)"))
end

T["persistent shell retains its draft and runs after editor exit"] = function()
  setup(true)
  child.cmd("Noren")
  wait('require("noren").list()[1].at_prompt and require("noren").list()[1].integrated')
  local id = child.lua_get('require("noren").entries()[1].id')
  other.start({ "-u", "NONE" })
  other.lua("vim.opt.runtimepath:prepend(vim.fn.getcwd()); vim.env.XDG_STATE_HOME = ...", { state_dir })
  eq(other.lua_get('require("noren").entries()[1].status'), "attached elsewhere")
  local dir = vim.fs.joinpath(state_dir, "changed cwd")
  vim.fn.mkdir(dir, "p")
  child.lua(
    [[
    local dir = (...):gsub("'", "''")
    require('noren').list()[1]:apply("Set-Location '" .. dir .. "'", -1, true)
  ]],
    { dir }
  )
  wait(('vim.uv.fs_realpath(require("noren").list()[1].cwd) == vim.uv.fs_realpath(%q)'):format(dir))
  wait('require("noren").list()[1].at_prompt')
  child.lua([[
    local term = require('noren').list()[1]
    term:apply('echo unfinished', 5)
  ]])
  eq(child.lua_get('require("noren").list()[1]:query()'), { line = "echo unfinished", cursor = 5 })
  child.cmd("NorenDetach")
  eq(child.lua_get('#require("noren").list()'), 0)
  eq(child.lua_get('require("noren").entries()[1].status'), "detached")
  eq(other.lua_get('require("noren").entries()[1].status'), "detached")
  eq(other.lua_get('vim.uv.fs_realpath(require("noren").entries()[1].cwd)'), vim.uv.fs_realpath(dir))
  other.lua("_G.detached = require('noren').entries()[1]")

  child.cmd("NorenSessions")
  child.api.nvim_win_set_cursor(0, { 2, 0 })
  child.type_keys("<CR>")
  wait([[
    (function(term) return term and term.at_prompt and term.integrated end)(require("noren").list()[1])
  ]])
  other.lua([[
    local noren = require("noren")
    noren.setup({
      shell = { vim.v.progpath, "--headless", "-u", "NONE" },
      shell_integration = false,
      start_insert = false,
    })
    local active = noren.open()
    local win = vim.api.nvim_get_current_win()
    local ok = pcall(noren.select, _G.detached)
    assert(not ok)
    assert(vim.api.nvim_get_current_win() == win and vim.api.nvim_get_current_buf() == active.buf)
    assert(#active:wins() == 1)
  ]])
  eq(child.lua_get('require("noren").list()[1]:query()'), { line = "echo unfinished", cursor = 5 })
  child.type_keys("A")
  wait('vim.api.nvim_get_mode().mode == "t"')
  child.type_keys("X", "<Esc>")
  wait('vim.api.nvim_get_mode().mode == "nt"')
  eq(child.lua_get('require("noren").list()[1]:query()'), { line = "echo unfinishedX", cursor = 16 })
  child.lua([[
    local term = require('noren').list()[1]
    term:apply('Start-Sleep -Seconds 2; Write-Output "noren-survived"', -1, true)
  ]])
  wait('not require("noren").list()[1].at_prompt')
  child.stop()
  start()
  setup(true)
  child.cmd("NorenToggle")
  eq(child.lua_get('require("noren").list()[1].host.id'), id)
  wait('require("noren").list()[1].at_prompt')
  wait([[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('\nnoren-survived\n', 1, true) ~= nil]])
  eq(child.lua_get('require("noren").list()[1]:query().line'), "")
  child.lua([[require('noren').list()[1]:apply('exit', -1, true)]])
  wait('#require("noren").entries() == 0')
end

local function block_host()
  local blocked = vim.fs.joinpath(state_dir, "host-blocked")
  local resume = vim.fs.joinpath(state_dir, "host-resume")
  child.lua(
    [[
    local host = require("noren").entries()[1].host
    local rpc = assert(require("noren.host").connect(host))
    vim.rpcnotify(rpc, "nvim_exec_lua", [=[
      local blocked, resume = ...
      vim.fn.writefile({}, blocked)
      local deadline = vim.uv.hrtime() + 10e9
      while not vim.uv.fs_stat(resume) and vim.uv.hrtime() < deadline do
        vim.uv.sleep(10)
      end
    ]=], { ... })
  ]],
    { blocked, resume }
  )
  eq(
    vim.wait(2000, function()
      return vim.uv.fs_stat(blocked) ~= nil
    end, 10),
    true
  )

  return resume
end

T["forced quit stays bounded with an unresponsive host and slow registry reads"] = function()
  setup(true)
  child.cmd("Noren")
  local resume = block_host()
  child.lua([[
    require("noren.host").status = function()
      vim.uv.sleep(3000)
    end
  ]])
  child.api_notify.nvim_command("qa!")
  local status = vim.fn.jobwait({ child.job.id }, 2000)[1]
  vim.fn.writefile({}, resume)
  eq(status, 0)
  child.stop()
end

T["forced quit lets a responsive host publish its detached status"] = function()
  setup(true)
  child.cmd("Noren")
  local host = child.lua_get('require("noren").list()[1].host')
  child.lua([[
    local term = require("noren").list()[1]
    vim.rpcrequest(term.rpc, "nvim_exec_lua", [=[
      local detach = _G.noren_detach
      _G.noren_detach = function(chan)
        vim.uv.sleep(100)
        detach(chan)
      end
    ]=], {})
  ]])
  local status_file = vim.fs.joinpath(vim.fs.dirname(host.io), "status.json")
  eq(vim.json.decode(vim.fn.readfile(status_file)[1]).attached, true)
  child.api_notify.nvim_command("qa!")
  local status = vim.fn.jobwait({ child.job.id }, 2000)[1]
  child.stop()
  eq(status, 0)
  eq(vim.json.decode(vim.fn.readfile(status_file)[1]).attached, false)
end

T["toggle reuses the last host after an immediate restart even when detach is delayed"] = function()
  setup(true)
  child.cmd("Noren")
  local id = child.lua_get('require("noren").list()[1].host.id')
  other.start({ "-u", "NONE" })
  other.lua("vim.opt.runtimepath:prepend(vim.fn.getcwd()); vim.env.XDG_STATE_HOME = ...", { state_dir })
  other.lua([[require("noren").setup({ persist = true, start_insert = false })]])
  child.lua([[
    local term = require("noren").list()[1]
    vim.rpcrequest(term.rpc, "nvim_exec_lua", [=[
      local detach = _G.noren_detach
      _G.noren_detach = function(chan)
        vim.uv.sleep(400)
        detach(chan)
      end
    ]=], {})
  ]])
  child.api_notify.nvim_command("qa!")
  local status = vim.fn.jobwait({ child.job.id }, 2000)[1]
  child.stop()
  eq(status, 0)
  other.lua([[require("noren").toggle()]])
  eq(other.lua_get('require("noren").list()[1].host.id'), id)
  eq(other.lua_get('#require("noren").entries()'), 1)
end

T["toggle recovers another session when the preferred shell exits just after claiming"] = function()
  setup(true)
  child.cmd("Noren")
  local survivor = child.lua_get('require("noren").list()[1].host.id')
  child.cmd("NorenDetach")
  child.cmd("Noren!")
  child.cmd("NorenDetach")
  child.lua([[
    local term = require("noren.term")
    local reply = term.claim_reply
    term.claim_reply = function(buf, chan, state)
      term.claim_reply = reply
      reply(buf, chan, state)
      term.relay_exit(buf, 0)
    end
  ]])
  child.cmd("NorenToggle")
  eq(child.lua_get('require("noren").list()[1].host.id'), survivor)
  eq(child.api.nvim_get_current_buf(), child.lua_get('require("noren").list()[1].buf'))
end

T["toggle skips a detached host that accepts IPC but does not reply"] = function()
  setup(true)
  child.cmd("Noren")
  local id = child.lua_get('require("noren").list()[1].host.id')
  child.cmd("NorenDetach")
  local resume = block_host()
  local result = vim.fs.joinpath(state_dir, "toggle-result")
  child.lua_notify(
    [[
    vim.cmd("NorenToggle")
    vim.fn.writefile({ require("noren").list()[1].host.id }, ...)
  ]],
    { result }
  )
  local ready = vim.wait(8000, function()
    local stat = vim.uv.fs_stat(result)
    return stat and stat.size > 0
  end, 20)
  vim.fn.writefile({}, resume)
  eq(ready, true)
  eq(vim.fn.readfile(result)[1] == id, false)
end

T["interrupting automatic reattachment does not start a new shell"] = function()
  setup(true)
  child.cmd("Noren")
  local id = child.lua_get('require("noren").list()[1].host.id')
  child.cmd("NorenDetach")
  local resume = block_host()
  child.lua_notify([[
    vim.defer_fn(function()
      vim.api.nvim_input("<C-c>")
    end, 100)
    vim.cmd("NorenToggle")
    _G.toggle_finished = true
  ]])
  wait("_G.toggle_finished == true")
  vim.fn.writefile({}, resume)
  eq(child.lua_get('#require("noren").list()'), 0)
  eq(child.lua_get('vim.tbl_map(function(entry) return entry.id end, require("noren").entries())'), { id })
end

T["failed initial attach stops the newly started shell"] = function()
  setup(true)
  child.lua_notify([[
    local host = require("noren.host")
    local connect = host.connect
    host.connect = function(info)
      _G.started = info
      local rpc = assert(connect(info))
      vim.rpcnotify(rpc, "nvim_exec_lua", "vim.uv.sleep(2000)", {})
      return rpc
    end
    local ok, err = pcall(vim.cmd, "Noren!")
    _G.start_error = not ok and tostring(err) or ""
    host.connect = connect
  ]])
  wait("_G.start_error ~= nil")
  eq(child.lua_get([[string.find(_G.start_error, "timed out waiting for the session", 1, true) ~= nil]]), true)
  eq(child.lua_get('#require("noren").entries()'), 0)
  wait("select(3, vim.uv.kill(_G.started.pid, 0)) == 'ESRCH'")
end

T["toggle opens a new shell when a detached candidate is already claimed"] = function()
  setup(true)
  child.cmd("Noren")
  wait('require("noren").list()[1].at_prompt')
  local id = child.lua_get('require("noren").list()[1].host.id')
  other.start({ "-u", "NONE" })
  other.lua("vim.opt.runtimepath:prepend(vim.fn.getcwd()); vim.env.XDG_STATE_HOME = ...", { state_dir })
  -- Give the new editor a stale snapshot without releasing the first editor's claim.
  local status = vim.fs.joinpath(child.lua_get('vim.fn.stdpath("state")'), "noren", "hosts", id, "status.json")
  eq(vim.fn.delete(status), 0)
  eq(other.lua_get('require("noren").entries()[1].status'), "detached")
  other.lua([[require("noren").setup({ persist = true, start_insert = false }); require("noren").toggle()]])
  eq(other.lua_get('require("noren").list()[1].host.id') == id, false)
  eq(child.lua_get('require("noren").list()[1].host.id'), id)
end

T["toggle opens a shell when the only registered session cannot be reached"] = function()
  setup(true)
  child.lua([[
    local id = vim.fn.getpid() .. "-0"
    local dir = vim.fs.joinpath(vim.fn.stdpath("state"), "noren", "hosts", id)
    vim.fn.mkdir(dir, "p")
    vim.fn.writefile({ vim.json.encode({
      id = id,
      pid = vim.fn.getpid(),
      pipe = vim.v.servername .. "-missing",
      cwd = vim.fn.getcwd(),
      argv = { "pwsh" },
      io = vim.fs.joinpath(dir, "io"),
      started = 0,
    }) }, vim.fs.joinpath(dir, "info.json"))
    vim.fn.writefile({}, vim.fs.joinpath(dir, "accepted"))
    local malformed_id = vim.fn.getpid() .. "-1"
    local malformed_dir = vim.fs.joinpath(vim.fs.dirname(dir), malformed_id)
    vim.fn.mkdir(malformed_dir, "p")
    vim.fn.writefile({ vim.json.encode({
      id = malformed_id,
      pid = vim.fn.getpid(),
      pipe = vim.v.servername,
      cwd = vim.fn.getcwd(),
      argv = {},
      io = vim.fs.joinpath(malformed_dir, "io"),
      started = 0,
    }) }, vim.fs.joinpath(malformed_dir, "info.json"))
    vim.fn.writefile({}, vim.fs.joinpath(malformed_dir, "accepted"))
    _G.stale = id
  ]])
  eq(child.lua_get('#require("noren").entries()'), 1)
  eq(child.lua_get('require("noren").entries()[1].status'), "detached")
  child.cmd("NorenToggle")
  local entry = child.lua_get([[
    (function()
      local term = require("noren").list()[1]
      return { id = term.host.id, shown = vim.api.nvim_get_current_buf() == term.buf }
    end)()
  ]])
  eq(entry.shown, true)
  eq(entry.id == child.lua_get("_G.stale"), false)

  child.cmd("NorenDetach")
  child.lua([[require("noren.host").remember(_G.stale)]])
  child.cmd("NorenToggle")
  eq(child.lua_get('require("noren").list()[1].host.id'), entry.id)
end

T["toggle after editor restart recovers the last-used shell, not the newest"] = function()
  setup(true)
  child.cmd("NorenToggle")
  local first = child.lua_get('require("noren").list()[1].host.id')
  child.cmd("Noren!")
  local second = child.lua_get('require("noren").list()[2].host.id')
  eq(first == second, false)
  child.lua([[vim.api.nvim_set_current_win(require("noren").list()[1]:wins()[1])]])

  child.stop()
  start()
  setup(true)
  child.cmd("NorenToggle")
  eq(child.lua_get('require("noren").list()[1].host.id'), first)
  local buf = child.api.nvim_get_current_buf()
  child.cmd("NorenToggle")
  eq(#child.fn.win_findbuf(buf), 0)
  child.cmd("NorenToggle")
  eq(child.api.nvim_get_current_buf(), buf)
  eq(child.lua_get('#require("noren").entries()'), 2)
end

T["toggle offers detached shells when the last-used shell has exited"] = function()
  setup(true)
  child.cmd("Noren")
  local first = child.lua_get('require("noren").list()[1].host.id')
  child.cmd("Noren!")
  local second = child.lua_get('require("noren").list()[2].host.id')
  child.cmd("Noren!")
  wait('require("noren").list()[3].at_prompt')
  child.lua([[
    local noren = require("noren")
    -- Keep closing the third window from focusing another terminal.
    noren.select(noren.entries()[3]):apply("exit", -1, true)
  ]])
  wait('#require("noren").entries() == 2')

  child.stop()
  start()
  setup(true)
  child.lua([[
    vim.ui.select = function(items, _, on_choice)
      _G.offered = vim.tbl_map(function(entry) return entry.id end, items)
      table.sort(_G.offered)
      _G.choose = on_choice
      _G.items = items
    end
  ]])
  child.cmd("NorenToggle")
  local expected = { first, second }
  table.sort(expected)
  eq(child.lua_get("_G.offered"), expected)
  child.lua("_G.choose(nil)")
  eq(child.lua_get('#require("noren").list()'), 0)
  eq(child.lua_get('#require("noren").entries()'), 2)

  child.cmd("NorenToggle")
  child.lua(
    [[
    local id = ...
    for _, entry in ipairs(_G.items) do
      if entry.id == id then
        _G.choose(entry)
        break
      end
    end
  ]],
    { second }
  )
  eq(child.lua_get('require("noren").list()[1].host.id'), second)

  other.start({ "-u", "NONE" })
  other.lua("vim.opt.runtimepath:prepend(vim.fn.getcwd()); vim.env.XDG_STATE_HOME = ...", { state_dir })
  other.lua([[require("noren").setup({ persist = true, start_insert = false }); require("noren").toggle()]])
  eq(other.lua_get('require("noren").list()[1].host.id'), first)
  eq(other.lua_get('#require("noren").entries()'), 2)
end

T["reattachment retains prompt state after log truncation"] = function()
  setup(true)
  child.cmd("Noren")
  wait('require("noren").list()[1].at_prompt')
  child.lua([[
    local term = require('noren').list()[1]
    -- Emit a prompt marker followed by enough output to evict it, without
    -- allowing PSReadLine to emit another prompt before reattachment.
    term:apply('[Console]::Write("`e]133;B`a"); [Console]::Write(("x" * 1000 + "`n") * 5000); Write-Output "noren-flood-end"; Start-Sleep -Seconds 120', -1, true)
  ]])
  child.cmd("NorenDetach")
  child.lua([[
    vim.ui.select = function(items, _, on_choice) on_choice(items[1]) end
  ]])
  -- Wait for the detached host to receive the tail of the flood.
  wait([=[(function()
    local host = require('noren.host')
    local rpc = host.connect(host.list()[1])
    local found = vim.rpcrequest(rpc, 'nvim_exec_lua', [[
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[buf].buftype == 'terminal' then
          return vim.tbl_contains(vim.api.nvim_buf_get_lines(buf, -20, -1, false), 'noren-flood-end')
        end
      end
    ]], {})
    vim.fn.chanclose(rpc)
    return found
  end)()]=])
  child.cmd("NorenReattach")
  wait('require("noren").list()[1].at_prompt')
  eq(child.lua_get('require("noren").list()[1].input_start == nil'), true)
end

return T
