local M = {}

local defaults = {
  shell = nil, -- executable or argv; nil = { "pwsh", "-NoLogo" } when pwsh is on PATH, else 'shell'
  shell_integration = true, -- load noren's integration into supported shells (pwsh / powershell)
  layout = "float", -- "float", or an Ex command that opens a window, e.g. "botright 15split"
  float = { width = 0.9, height = 0.9, border = "rounded" },
  start_insert = true, -- enter Terminal mode when the terminal is opened or focused
  close_on_exit = true, -- wipe the terminal when the shell exits with status 0
  cwd_sync = true, -- :lcd the terminal's windows to the shell's directory (OSC 7)
  keymaps = true, -- buffer-local <Esc> (Terminal mode), i/a/I/A and the editing keys (Normal mode)
  query_timeout = 1000, -- ms to wait for a shell query answer or apply consumption
  persist = false, -- keep shells running in a background Neovim after this editor exits
  sidebar_width = 36,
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

local function mark_used(term)
  last = term
  if term.rpc then
    require("noren.host").remember(term.host.id)
  end
end

-- Give responsive hosts a chance to publish their detached status before a restart.
-- Share one deadline across all hosts; an unresponsive one must not hold up exit.
vim.api.nvim_create_autocmd("VimLeavePre", {
  callback = function()
    local pending = {}
    for _, term in ipairs(terms) do
      if term.rpc and term.host_chan then
        local ok, sent =
          pcall(vim.rpcnotify, term.rpc, "nvim_exec_lua", "return _G.noren_detach(...)", { term.host_chan })
        if ok and sent ~= false then
          pending[term.host.id] = true
        end
      end
    end
    if next(pending) then
      local host = require("noren.host")
      vim.wait(200, function()
        for id in pairs(pending) do
          local status = host.status(id)
          if status and status.attached == false then
            pending[id] = nil
          end
        end
        return next(pending) == nil
      end, 10)
    end
  end,
})

---@param host noren.Host?
---@return noren.Term?, string?, boolean? interrupted
local function new_term(host)
  local term = require("noren.term").new(M.config, host)
  local ok, shown, err, interrupted = pcall(function()
    local visible, show_err, was_interrupted = term:show()
    if visible and not host and term.host then
      return require("noren.host").accept(term.host)
    end
    return visible, show_err, was_interrupted
  end)
  if not ok or not shown then
    -- Closing the channel also releases any claim, without waiting for the host.
    term.host_chan = nil
    term:release()
    if term:alive() then
      vim.api.nvim_buf_delete(term.buf, { force = true })
    end
    if not host and term.host then
      require("noren.host").cancel_startup(term.host)
    elseif not term.host and term.io then
      vim.fn.delete(term.io, "rf")
    end
    if not ok then
      error(shown)
    end
    return nil, err, interrupted
  end
  terms[#terms + 1] = term
  mark_used(term)
  vim.api.nvim_create_autocmd("BufEnter", {
    buffer = term.buf,
    callback = function()
      mark_used(term)
    end,
  })
  return term
end

--- Focus the most recent terminal, showing it if hidden; start one if there is none.
---@param new boolean? always start a new terminal
---@return noren.Term
function M.open(new)
  prune()
  if new or not last then
    return assert(new_term())
  end
  last:focus()
  return last
end

---@return noren.Term[]
function M.list()
  prune()
  return vim.list_slice(terms)
end

--- Local terminals and persistent shells that have no local terminal buffer.
function M.entries()
  local entries, attached = {}, {}
  for _, term in ipairs(M.list()) do
    local host = term.rpc and term.host or nil
    if host then
      attached[host.id] = true
    end
    entries[#entries + 1] = {
      id = host and host.id or ("local:" .. term.buf),
      label = term:label(),
      cwd = term.cwd,
      current = term == last,
      status = term.exited and "exited" or #term:wins() == 0 and "hidden" or term.at_prompt and "prompt" or "running",
      term = term,
      host = host,
    }
  end
  for _, host in ipairs(require("noren.host").list()) do
    if not attached[host.id] then
      entries[#entries + 1] = {
        id = host.id,
        label = vim.fs.basename(host.argv[1]),
        cwd = host.cwd_uri and require("noren.term").parse_osc7(host.cwd_uri) or host.cwd,
        status = host.attached and "attached elsewhere" or "detached",
        host = host,
      }
    end
  end
  return entries
end

--- Show one session, hiding the other terminals in this tab.
function M.select(entry)
  if entry.status == "attached elsewhere" then
    vim.notify("noren: the session is shown in another editor", vim.log.levels.INFO)
    return
  end
  local selected
  if entry.term and entry.term:alive() then
    selected = entry.term
    selected:focus()
  elseif entry.host then
    selected = assert(new_term(entry.host))
  else
    return
  end
  for _, term in ipairs(M.list()) do
    if term ~= selected and #term:wins() > 0 then
      term:hide()
    end
  end
  return selected
end

local function pick(entries, prompt)
  if #entries == 0 then
    vim.notify("noren: no sessions", vim.log.levels.INFO)
    return
  end
  vim.ui.select(entries, {
    prompt = prompt,
    format_item = function(entry)
      return ("[%s] %s  %s"):format(entry.status, entry.label, entry.cwd or "")
    end,
  }, function(entry)
    if entry then
      M.select(entry)
    end
  end)
end

function M.switch()
  pick(M.entries(), "Noren session")
end

function M.sessions()
  require("noren.sidebar").toggle()
end

function M.detach(entry)
  prune()
  local term = entry and entry.term or not entry and (current() or last)
  if not (term and term.rpc) then
    vim.notify("noren: select an attached persistent session", vim.log.levels.WARN)
    return false
  end
  vim.api.nvim_buf_delete(term.buf, { force = true })
  prune()
  return true
end

local function detached_entries(entries)
  return vim.tbl_filter(function(entry)
    return entry.status == "detached"
  end, entries)
end

function M.reattach()
  pick(detached_entries(M.entries()), "Reattach Noren session")
end

--- Toggle the local terminal, or recover a persistent session before starting a new one.
---@return noren.Term?
function M.toggle()
  prune()
  local term = current() or last
  if term then
    if #term:wins() > 0 then
      term:hide()
    else
      term:focus()
    end
    return term
  end

  if M.config.persist then
    local entries = M.entries()
    local previous = #entries > 0 and require("noren.host").last_used()
    for i, entry in ipairs(entries) do
      if entry.id == previous then
        -- A restarting editor can see a stale attached status; let the host arbitrate.
        local resumed, _, interrupted = new_term(entry.host)
        if resumed or interrupted then
          return resumed
        end
        table.remove(entries, i)
        break
      end
    end
    local detached = detached_entries(entries)
    if #detached == 1 then
      local resumed, _, interrupted = new_term(detached[1].host)
      if resumed or interrupted then
        return resumed
      end
    elseif #detached > 1 then
      pick(detached, "Reattach Noren session")
      return
    end
  end
  return assert(new_term())
end

return M
