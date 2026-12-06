local M = {}

local root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))))

M.pwsh_script = vim.fs.joinpath(root, "shell", "noren.ps1")

local function kind(exe)
  local name = vim.fs.basename(exe):lower():gsub("%.exe$", "")
  if name == "pwsh" or name == "powershell" then
    return "pwsh"
  end
end

--- Build the argv for a new terminal.
---@param shell string|string[]|nil executable or argv; nil picks pwsh when available, else 'shell'
---@param integration boolean append noren's shell integration when the shell is supported
---@return string[]
function M.command(shell, integration)
  local argv
  if shell == nil then
    argv = vim.fn.executable("pwsh") == 1 and { "pwsh", "-NoLogo" } or { vim.o.shell }
  elseif type(shell) == "string" then
    argv = { shell }
  else
    argv = vim.deepcopy(shell)
  end
  if integration and kind(argv[1]) == "pwsh" then
    vim.list_extend(argv, { "-NoExit", "-Command", ". '" .. M.pwsh_script:gsub("'", "''") .. "'" })
  end
  return argv
end

return M
