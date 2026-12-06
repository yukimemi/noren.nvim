local M = {}

local defaults = {
  shell = nil, -- executable or argv; nil = { "pwsh", "-NoLogo" } when pwsh is on PATH, else 'shell'
  shell_integration = true, -- load noren's integration into supported shells (pwsh / powershell)
  layout = "float", -- "float", or an Ex command that opens a window, e.g. "botright 15split"
  float = { width = 0.8, height = 0.8, border = "rounded" },
  start_insert = true, -- enter Terminal mode when the terminal is opened or focused
  close_on_exit = true, -- wipe the terminal when the shell exits with status 0
  cwd_sync = true, -- :lcd the terminal's windows to the shell's directory (OSC 7)
  keymaps = true, -- buffer-local <Esc> (Terminal mode), i/a/I/A and the editing keys (Normal mode)
  query_timeout = 1000, -- ms to wait for a shell query answer or apply consumption
}

M.config = vim.deepcopy(defaults)

---@type noren.Term[]
local terms = {}
---@type noren.Term?
local last

---@param opts table?
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
end

local function current()
  local buf = vim.api.nvim_get_current_buf()
  for _, term in ipairs(terms) do
    if term.buf == buf then
      return term
    end
  end
end

local function prune()
  terms = vim.tbl_filter(function(term)
    return term:alive()
  end, terms)
  if last and not last:alive() then
    last = terms[#terms]
  end
end

---@return noren.Term
local function new_term()
  local term = require("noren.term").new(M.config)
  terms[#terms + 1] = term
  last = term
  vim.api.nvim_create_autocmd("BufEnter", {
    buffer = term.buf,
    callback = function()
      last = term
    end,
  })
  term:show()
  return term
end

--- Focus the most recent terminal, showing it if hidden; start one if there is none.
---@param new boolean? always start a new terminal
---@return noren.Term
function M.open(new)
  prune()
  if new or not last then
    return new_term()
  end
  last:focus()
  return last
end

--- Hide the terminal in the current window, or show/hide the most recent one.
---@return noren.Term?
function M.toggle()
  prune()
  local term = current() or last
  if term and #term:wins() > 0 then
    term:hide()
    return term
  end
  return M.open()
end

---@return noren.Term[]
function M.list()
  prune()
  return vim.list_slice(terms)
end

return M
