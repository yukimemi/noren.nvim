-- Headless daemon for noren.host. It owns the PTY and a hidden terminal emulator, which
-- answers queries even while no editor is attached. The editor renders a copy of the bytes.
local api, fn, uv = vim.api, vim.fn, vim.uv
local spec = vim.json.decode(vim.env.NOREN_HOST_SPEC)
vim.env.NOREN_HOST_SPEC = nil
vim.env.NOREN_HOSTD = nil
vim.env.NOREN_HOST_NVIM = nil

local LOG_LIMIT = 4 * 1024 * 1024
local REPAINT_DELAY = 100
local width, height = spec.width, spec.height
local job, client, client_buf
local accepted = false
local ending = false
local unit, cwd_uri
local at_prompt = false

-- A segment is output in one terminal size: ConPTY's repaint uses absolute cursor positions.
local segs = { { w = width, h = height, parts = {}, bytes = 0 } }
local total = 0
local base = { decset = {}, order = {}, kitty = { 0 } }
local trimmed, repaint_needed, repainting = false, false, false

local status_file = vim.fs.joinpath(spec.path, "status.json")

local function publish_status()
  if ending then
    return
  end
  local tmp = status_file .. ".tmp"
  local file = io.open(tmp, "wb")
  if file then
    local written = file:write(vim.json.encode({ cwd_uri = cwd_uri, attached = client ~= nil }))
    local closed = file:close()
    if written and closed then
      uv.fs_rename(tmp, status_file)
    end
  end
end

local function clear_client()
  client, client_buf = nil, nil
  publish_status()
end

local function attached()
  if client and next(api.nvim_get_chan_info(client)) == nil then
    clear_client()
  end
  return client ~= nil
end

local function notify(method, ...)
  if not attached() then
    return
  end
  if
    not pcall(
      vim.rpcnotify,
      client,
      "nvim_exec_lua",
      "return require('noren.term')." .. method .. "(...)",
      { client_buf, ... }
    )
  then
    clear_client()
  end
end

local function finish(code)
  if ending then
    return
  end
  ending = true
  if uv.fs_stat(spec.path) and (attached() or not accepted) then
    -- Only an attaching/attached editor needs an exit status. Detached exits leave no registry.
    local f = io.open(spec.exit_file, "wb")
    if f then
      f:write(tostring(code))
      f:close()
    end
  end
  fn.delete(spec.path, "rf")
  notify("relay_exit", code)
  vim.schedule(function()
    vim.cmd("qa!")
  end)
end

local function join(seg)
  if #seg.parts > 1 then
    seg.parts = { table.concat(seg.parts) }
  end
  return seg.parts[1] or ""
end

-- Track the modes affected by evicted bytes rather than replaying with incorrect input
-- modes (bracketed paste, application cursor, mouse, alternate screen, kitty keyboard).
local function apply(state, data)
  local offset = 1
  while true do
    local start = data:find("\27", offset, true)
    if not start then
      break
    end
    offset = start + 1
    local params, final = data:match("^\27%[%?([%d;]*)([hl])", start)
    if params then
      for p in params:gmatch("%d+") do
        if state.decset[p] == nil then
          state.order[#state.order + 1] = p
        end
        state.decset[p] = final
      end
    else
      local op, args = data:match("^\27%[([<>=])([%d;]*)u", start)
      if op then
        local n, mode = args:match("^(%d+);?(%d*)$")
        n, mode = tonumber(n), tonumber(mode) or 1
        if op == ">" then
          state.kitty[#state.kitty + 1] = n or 0
        elseif op == "<" then
          for _ = 1, math.min(n or 1, #state.kitty - 1) do
            table.remove(state.kitty)
          end
        else
          local flags = state.kitty[#state.kitty]
          state.kitty[#state.kitty] = mode == 2 and bit.bor(flags, n or 0)
            or mode == 3 and bit.band(flags, bit.bnot(n or 0))
            or (n or 0)
        end
      elseif data:match("^\27[=>]", start) then
        state.keypad = data:sub(start, start + 1)
      elseif data:match("^\27c", start) then
        state.decset, state.order, state.kitty, state.keypad = {}, {}, { 0 }, nil
      end
    end
  end
end

local function modes(state)
  local out = {}
  for _, p in ipairs(state.order) do
    out[#out + 1] = "\27[?" .. p .. state.decset[p]
  end
  if state.keypad then
    out[#out + 1] = state.keypad
  end
  if state.kitty[1] ~= 0 then
    out[#out + 1] = "\27[=" .. state.kitty[1] .. "u"
  end
  for i = 2, #state.kitty do
    out[#out + 1] = "\27[>" .. state.kitty[i] .. "u"
  end
  return table.concat(out)
end

local function trim()
  if total <= LOG_LIMIT then
    return
  end
  -- Trim to half the limit rather than copying the log on every new byte. Prefer a newline
  -- so replay does not start in the middle of a text/escape sequence. Detach-only resize below
  -- also asks the running program to repaint its latest screen into the remaining log.
  local excess = total - LOG_LIMIT / 2
  while excess > 0 and #segs > 1 and segs[1].bytes <= excess do
    local seg = table.remove(segs, 1)
    excess = excess - seg.bytes
    total = total - seg.bytes
    apply(base, join(seg))
  end
  if excess > 0 then
    local seg = segs[1]
    local data = join(seg)
    local cut = data:find("\n", excess, true) or math.floor(excess)
    apply(base, data:sub(1, cut))
    data = data:sub(cut + 1)
    total = total - (seg.bytes - #data)
    seg.parts, seg.bytes = { data }, #data
  end
  trimmed, repaint_needed = true, true
end

local function run()
  -- Cancellation can race a slow Windows background launch. Do not start a shell in a
  -- directory the editor has already removed following a failed startup.
  if not uv.fs_stat(spec.io) then
    vim.cmd("qa!")
    return
  end
  assert(vim.v.servername ~= "", "the host has no RPC listen address")
  vim.o.termguicolors = true
  local function fit(w, h)
    vim.o.columns = math.max(vim.o.columns, w)
    vim.o.lines = math.max(vim.o.lines, h + 2)
  end
  fit(width, height)
  local buf = api.nvim_create_buf(false, true)
  local win = api.nvim_open_win(buf, false, {
    relative = "editor",
    row = 0,
    col = 0,
    width = width,
    height = height,
    hide = true,
    focusable = false,
    style = "minimal",
  })
  api.nvim_create_autocmd("TermRequest", {
    buffer = buf,
    callback = function(ev)
      local seq = ev.data.sequence
      local mark = seq:match("^\27%]133;(%a)")
      if mark == "B" then
        at_prompt = true
      elseif mark == "A" or mark == "C" then
        at_prompt = false
      end
      local ready = seq:match("^\27%]1337;noren%-ready;(.*)$")
      if ready == "utf-8" or ready == "utf-16" or ready == "utf-32" then
        unit = ready
      end
      local uri = seq:match("^\27%]7;(.*)$")
      if uri and uri ~= cwd_uri then
        cwd_uri = uri
        publish_status()
      end
    end,
  })
  local term = api.nvim_open_term(buf, {
    force_crlf = false,
    on_input = function(_, _, _, data)
      -- The editor's copy suppresses its generated answers during relay/replay.
      if job and not ending then
        fn.chansend(job, data)
      end
    end,
  })

  local function resize(w, h)
    width, height = w, h
    local last = segs[#segs]
    if last.bytes == 0 then
      last.w, last.h = w, h
    elseif last.w ~= w or last.h ~= h then
      segs[#segs + 1] = { w = w, h = h, parts = {}, bytes = 0 }
    end
    fit(w, h)
    api.nvim_win_set_config(win, { width = w, height = h })
    fn.jobresize(job, w, h)
  end

  local function repaint()
    repaint_needed = false
    if height > 1 then
      repainting = true
      local w, h = width, height
      resize(w, h - 1)
      vim.defer_fn(function()
        if not ending then
          resize(w, h)
        end
        repainting = false
      end, REPAINT_DELAY)
    end
  end

  job = fn.jobstart(spec.argv, {
    pty = true,
    width = width,
    height = height,
    cwd = spec.cwd,
    env = vim.tbl_extend("force", { TERM = "xterm-256color", COLORTERM = "truecolor" }, spec.env, {
      NOREN = "1",
      NOREN_IO = spec.io,
    }),
    on_stdout = function(_, data)
      local s = table.concat(data, "\n")
      if s == "" then
        return
      end
      local seg = segs[#segs]
      seg.parts[#seg.parts + 1] = s
      seg.bytes = seg.bytes + #s
      total = total + #s
      api.nvim_chan_send(term, s)
      notify("relay", s)
      trim()
    end,
    on_exit = function(_, code)
      finish(code)
    end,
  })
  if job <= 0 then
    finish(1)
    return
  end

  _G.noren_attach = function(chan, editor_buf)
    if ending then
      return { error = "the shell has exited" }
    end
    if attached() then
      return { error = "the session is shown in another editor" }
    end
    if not repainting and repaint_needed then
      repaint()
    end
    if repainting then
      return { repaint = true, error = "the session is repainting" }
    end
    -- Requests from a disconnected editor must not be consumed by the next editor's
    -- shell query. Never clear these while another editor still owns the attachment.
    for name, kind in vim.fs.dir(spec.io) do
      if kind == "file" and (name:match("%.req$") or name:match("%.tmp$")) then
        uv.fs_unlink(vim.fs.joinpath(spec.io, name))
      end
    end
    client, client_buf = chan, editor_buf
    publish_status()
    local function watch_client()
      if not ending and client == chan and attached() then
        vim.defer_fn(watch_client, 500)
      end
    end
    vim.defer_fn(watch_client, 500)
    local out = {}
    if trimmed then
      out[1] = { segs[1].w, segs[1].h, modes(base) }
    end
    for _, seg in ipairs(segs) do
      out[#out + 1] = { seg.w, seg.h, join(seg) }
    end
    return { segments = out, unit = unit, cwd_uri = cwd_uri, at_prompt = at_prompt }
  end

  _G.noren_detach = function(chan)
    if client == chan then
      clear_client()
    end
  end

  _G.noren_send = function(data)
    return fn.chansend(job, data)
  end

  _G.noren_resize = function(w, h)
    if width ~= w or height ~= h then
      resize(w, h)
    end
  end

  _G.noren_stop = function()
    return fn.jobstop(job)
  end

  -- Publish the registration atomically only after the shell and RPC functions are ready.
  local info = {
    id = spec.id,
    pipe = vim.v.servername,
    pid = fn.getpid(),
    cwd = spec.cwd,
    argv = spec.argv,
    io = spec.io,
    started = os.time(),
  }
  local info_file = vim.fs.joinpath(spec.path, "info.json")
  local tmp = info_file .. ".tmp"
  local file = assert(io.open(tmp, "wb"))
  assert(file:write(vim.json.encode(info)))
  assert(file:close())
  assert(os.rename(tmp, info_file))

  local started = uv.hrtime()
  local marker = vim.fs.joinpath(spec.path, "accepted")
  local function check_startup()
    if ending then
      return
    end
    if uv.fs_stat(marker) then
      accepted = true
    elseif not uv.fs_stat(spec.path) or uv.hrtime() - started > 35e9 then
      fn.jobstop(job)
      finish(1)
    else
      vim.defer_fn(check_startup, 250)
    end
  end
  check_startup()
end

local ok, err = pcall(run)
if not ok then
  -- A setup error must never leave a headless Neovim (or a shell that was started before
  -- registration failed) running in the background.
  if job and job > 0 then
    fn.jobstop(job)
  end
  finish(1)
  io.stderr:write(tostring(err) .. "\n")
end
