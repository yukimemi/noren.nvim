local M = {}

local root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))))

M.pwsh_script = vim.fs.joinpath(root, "shell", "noren.ps1")
M.bash_script = vim.fs.joinpath(root, "shell", "noren.bash")
-- A ZDOTDIR whose .zshenv restores the user's ZDOTDIR and loads noren.zsh.
M.zsh_dir = vim.fs.joinpath(root, "shell", "zsh")
M.fish_script = vim.fs.joinpath(root, "shell", "noren.fish")

---@param exe string
---@return "pwsh"|"bash"|"zsh"|"fish"|nil
function M.kind(exe)
  local name = vim.fs.basename(exe):lower():gsub("%.exe$", "")
  if name == "pwsh" or name == "powershell" then
    return "pwsh"
  elseif name == "bash" or name == "zsh" or name == "fish" then
    return name
  end
end

--- Build the argv and extra environment for a new terminal.
---@param shell string|string[]|nil executable or argv; nil picks pwsh when available, else 'shell'
---@param integration boolean load noren's shell integration when the shell is supported
---@return string[] argv
---@return table<string, string> env
function M.command(shell, integration)
  local argv
  if shell == nil then
    argv = vim.fn.executable("pwsh") == 1 and { "pwsh", "-NoLogo" } or { vim.o.shell }
  elseif type(shell) == "string" then
    argv = { shell }
  else
    argv = vim.deepcopy(shell)
  end
  local env = {}
  local kind = integration and M.kind(argv[1])
  if kind == "pwsh" then
    vim.list_extend(argv, { "-NoExit", "-Command", ". '" .. M.pwsh_script:gsub("'", "''") .. "'" })
  elseif kind == "bash" then
    -- In place of ~/.bashrc, which noren.bash sources first. Options go before any
    -- arguments the user gave.
    table.insert(argv, 2, "--rcfile")
    table.insert(argv, 3, M.bash_script)
    table.insert(argv, 4, "-i")
  elseif kind == "zsh" then
    env.NOREN_ZDOTDIR = vim.env.ZDOTDIR or ""
    env.ZDOTDIR = M.zsh_dir
  elseif kind == "fish" then
    local script = M.fish_script:gsub("\\", "\\\\"):gsub("'", "\\'")
    table.insert(argv, 2, "--features=mark-prompt")
    table.insert(argv, 3, "--init-command")
    table.insert(argv, 4, "source '" .. script .. "'")
  end
  return argv, env
end

return M
