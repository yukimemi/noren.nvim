-- A persistent shell lives in a separate, headless Neovim (hostd.lua).
local M = {}
local uv, fn = vim.uv, vim.fn
local win = fn.has("win32") == 1
local START_TIMEOUT = 30000

---@class noren.Host
---@field id string
---@field pipe string
---@field pid integer
---@field cwd string
---@field argv string[]
---@field io string
---@field started integer

local function dir()
  return vim.fs.joinpath(fn.stdpath("state"), "noren", "hosts")
end

local function path(id)
  return vim.fs.joinpath(dir(), id)
end

local function exit_file(id)
  return path(id) .. ".exit"
end

local function read_file(file)
  local f = io.open(file, "rb")
  if f then
    local data = f:read("*a")
    f:close()
    return data
  end
end

local function valid_id(id)
  return type(id) == "string" and id:match("^%d+%-%d+$") ~= nil
end

function M.last_used()
  local id = read_file(vim.fs.joinpath(dir(), "last-used"))
  return valid_id(id) and id or nil
end

function M.remember(id)
  local file = vim.fs.joinpath(dir(), "last-used")
  local fd, tmp = uv.fs_mkstemp(file .. ".XXXXXX")
  if not fd then
    return
  end
  local written = uv.fs_write(fd, id, 0)
  local closed = uv.fs_close(fd)
  if written ~= #id or not closed or not uv.fs_rename(tmp, file) then
    uv.fs_unlink(tmp)
  end
end

function M.status(id)
  local text = read_file(vim.fs.joinpath(path(id), "status.json"))
  if text then
    local ok, data = pcall(vim.json.decode, text)
    if ok and type(data) == "table" then
      return data
    end
  end
end

local function read_info(id)
  local text = read_file(vim.fs.joinpath(path(id), "info.json"))
  if not text then
    return
  end
  local ok, info = pcall(vim.json.decode, text)
  if
    ok
    and type(info) == "table"
    and info.id == id
    and type(info.pid) == "number"
    and info.pid > 0
    and info.pid % 1 == 0
    and type(info.pipe) == "string"
    and type(info.cwd) == "string"
    and type(info.argv) == "table"
    and type(info.argv[1]) == "string"
    and info.argv[1] ~= ""
    and info.io == vim.fs.joinpath(path(id), "io")
    and type(info.started) == "number"
  then
    local status = M.status(id)
    if status then
      info.attached = status.attached == true
      info.cwd_uri = type(status.cwd_uri) == "string" and status.cwd_uri or nil
    end
    return info
  end
end

local function forget(id)
  fn.delete(path(id), "rf")
end

--- Start an unclaimed background host and wait for it to publish its RPC address.
---@param argv string[]
---@param env table<string, string>?
---@param cwd string
---@param width integer
---@param height integer
---@return noren.Host? info
---@return string? err
function M.spawn(argv, env, cwd, width, height)
  local hosts = dir()
  local ok, mkdir_err = pcall(fn.mkdir, hosts, "p", 448) -- 0700
  if not ok then
    return nil, tostring(mkdir_err)
  end
  local id = ("%d-%.0f"):format(uv.os_getpid(), uv.hrtime())
  local session = path(id)
  local io_dir = vim.fs.joinpath(session, "io")
  local made, err = uv.fs_mkdir(session, 448)
  if not made then
    return nil, err
  end
  made, err = uv.fs_mkdir(io_dir, 448)
  if not made then
    forget(id)
    return nil, err
  end
  local spec = {
    id = id,
    argv = argv,
    env = env or {},
    cwd = cwd,
    width = width,
    height = height,
    io = io_dir,
    path = session,
    exit_file = exit_file(id),
  }
  local hostd = vim.fs.joinpath(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)), "hostd.lua")
  local host_env = {
    NOREN_HOST_SPEC = vim.json.encode(spec),
    NOREN_HOSTD = hostd,
    NOREN_HOST_NVIM = vim.v.progpath,
    NVIM = "",
    NVIM_LISTEN_ADDRESS = "",
  }
  local launch
  if win then
    -- ConPTY needs the host to have its own console, independent of the editor's.
    -- All dynamic values are passed via the environment, never interpolated into PowerShell code.
    launch = {
      fn.exepath("pwsh.exe") ~= "" and "pwsh.exe" or "powershell.exe",
      "-NoProfile",
      "-NonInteractive",
      "-Command",
      [[(Start-Process -ErrorAction Stop -WindowStyle Hidden -FilePath $env:NOREN_HOST_NVIM -ArgumentList @('--headless','-u','NONE','-i','NONE','-n','-c','"lua dofile(vim.env.NOREN_HOSTD)"') -PassThru).Id]],
    }
  else
    launch = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n", "-c", "lua dofile(vim.env.NOREN_HOSTD)" }
  end
  -- Let Neovim pick its own local server address in its own runtime directory. A socket in
  -- this editor's tempname() directory would disappear on editor exit, and a state directory
  -- can be too long for a Unix domain socket address.
  local failure, pid
  local opts = { env = host_env, detach = not win }
  if not win then
    opts.stdout, opts.stderr = false, false
  end
  local started, process = pcall(vim.system, launch, opts, function(res)
    if win then
      pid = tonumber(res.stdout)
    end
    if res.code ~= 0 then
      failure = res.stderr and res.stderr ~= "" and res.stderr or ("host launcher exited with code " .. res.code)
    end
  end)
  if not started then
    forget(id)
    return nil, tostring(process)
  end
  vim.api.nvim_echo({ { "noren: starting a persistent session..." } }, false, {})
  vim.cmd.redraw()
  local info
  vim.wait(START_TIMEOUT, function()
    info = read_info(id)
    return info ~= nil or failure ~= nil or uv.fs_stat(exit_file(id)) ~= nil
  end, 25)
  if info and not failure then
    return info
  end
  -- Removing the entire startup directory cancels even a Windows host that starts late.
  -- An already-started daemon also watches for cancellation until acknowledged.
  forget(id)
  uv.fs_unlink(exit_file(id))
  if win then
    if pid and not info then
      uv.kill(pid, 15)
    end
  elseif not info then
    pcall(process.kill, process, 15)
  end
  return nil, failure or "the host did not start the shell"
end

--- Keep a fresh shell alive only after the launching editor can show it.
function M.accept(info)
  local fd, err = uv.fs_open(vim.fs.joinpath(path(info.id), "accepted"), "w", 384)
  if not fd then
    return nil, "noren: could not register the session: " .. tostring(err)
  end
  uv.fs_close(fd)
  return true
end

--- Cancel an unacknowledged startup; the daemon stops its own shell.
function M.cancel_startup(info)
  forget(info.id)
end

---@param info noren.Host
---@return integer?
function M.connect(info)
  -- Only local IPC is used (never TCP or a remote named pipe).
  local pipe = info.pipe
  if type(pipe) ~= "string" then
    return nil
  end
  if win then
    -- Neovim nightly exposes the same named pipe with forward slashes.
    pipe = pipe:gsub("/", "\\")
  end
  if (win and pipe:sub(1, 9) ~= [[\\.\pipe\]]) or (not win and pipe:sub(1, 1) ~= "/") then
    return nil
  end
  local ok, ch = pcall(fn.sockconnect, "pipe", pipe, { rpc = true })
  if ok and ch > 0 then
    return ch
  end
end

---@return noren.Host[]
function M.list()
  local out = {}
  local hosts = dir()
  if not uv.fs_stat(hosts) then
    return out
  end
  for id, kind in vim.fs.dir(hosts) do
    if kind == "directory" and valid_id(id) then
      local info = read_info(id)
      if info then
        local _, _, err = uv.kill(info.pid, 0)
        if err == "ESRCH" then
          forget(id)
        elseif uv.fs_stat(vim.fs.joinpath(path(id), "accepted")) then
          out[#out + 1] = info
        end
      else
        local stat = uv.fs_stat(path(id))
        -- Do not remove incomplete registrations being started by another editor.
        if stat and os.time() - stat.mtime.sec > 120 then
          forget(id)
        end
      end
    elseif kind == "file" and valid_id(id:gsub("%.exit$", "")) and id:match("%.exit$") then
      local file = vim.fs.joinpath(hosts, id)
      local stat = uv.fs_stat(file)
      if stat and os.time() - stat.mtime.sec > 86400 then
        uv.fs_unlink(file)
      end
    end
  end
  table.sort(out, function(a, b)
    return a.started == b.started and a.id < b.id or a.started < b.started
  end)
  return out
end

--- Read and consume an exit status if a host disconnected before the editor got its notification.
---@param info noren.Host
---@return integer?
function M.take_exit(info)
  local file = exit_file(info.id)
  local text = read_file(file)
  if text then
    uv.fs_unlink(file)
    return tonumber(text)
  end
end

return M
