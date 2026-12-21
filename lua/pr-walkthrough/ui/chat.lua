--- Chat panel showing the AI conversation of a pull request.
local config = require("pr-walkthrough.config")
local util = require("pr-walkthrough.util")
local ai = require("pr-walkthrough.ai")
local float = require("pr-walkthrough.ui.float")

local M = {}

---@type table<string, {buf: integer, pr: PrwPr}>
local panels = {}
local pending_render = {}

local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

--- Transcript as markdown lines.
---@param transcript PrwTranscriptEntry[]
---@param running boolean
---@return string[]
function M.format(transcript, running)
  local lines = {}
  local function add_text(text)
    for _, l in ipairs(vim.split(text, "\n")) do
      lines[#lines + 1] = l
    end
  end
  local prev
  for _, e in ipairs(transcript) do
    if e.role == "user" then
      if #lines > 0 then
        lines[#lines + 1] = ""
      end
      lines[#lines + 1] = "## You"
      add_text(e.text)
      lines[#lines + 1] = ""
      lines[#lines + 1] = "## Claude"
    elseif e.role == "assistant" then
      if prev == "tool" then
        lines[#lines + 1] = ""
      end
      add_text(e.text)
    elseif e.role == "tool" then
      if prev == "assistant" then
        lines[#lines + 1] = ""
      end
      lines[#lines + 1] = "> ⚙ " .. e.text
    elseif e.role == "error" then
      lines[#lines + 1] = ""
      lines[#lines + 1] = "> **Error:** " .. e.text:gsub("\n", " ")
    else
      lines[#lines + 1] = ""
      lines[#lines + 1] = "_" .. e.text:gsub("\n", " ") .. "_"
    end
    prev = e.role
  end
  if running then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "_thinking…_"
  end
  if #lines == 0 then
    lines = {
      "_Ask about this pull request._",
      "",
      "_The conversation keeps its context between questions; flush it to start over._",
    }
  end
  return lines
end

local function find_win(buf)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(win) == buf then
      return win
    end
  end
  return nil
end

local function winbar(key)
  local conv = ai.get(key)
  local parts = { "Claude" }
  local model = config.options.ai.model
  if model then
    parts[#parts + 1] = model
  end
  if conv.running then
    local i = math.floor(vim.uv.hrtime() / 1e8) % #SPINNER + 1
    parts[#parts + 1] = SPINNER[i] .. " answering"
  elseif conv.session and conv.session.established then
    parts[#parts + 1] = "session " .. conv.session.id:sub(1, 8)
    if conv.session.cost and conv.session.cost > 0 then
      parts[#parts + 1] = ("$%.3f"):format(conv.session.cost)
    end
  else
    parts[#parts + 1] = "new session"
  end
  local keys = config.options.keymaps.chat
  local hints = {}
  for _, k in ipairs({ { "ask", "ask" }, { "cancel", "cancel" }, { "flush", "flush" }, { "close", "close" } }) do
    if keys[k[1]] then
      hints[#hints + 1] = keys[k[1]] .. " " .. k[2]
    end
  end
  return (" %s  %%=%s "):format(
    table.concat(parts, " · "):gsub("%%", "%%%%"),
    table.concat(hints, "  "):gsub("%%", "%%%%")
  )
end

local function render(key)
  pending_render[key] = nil
  local panel = panels[key]
  if not panel or not vim.api.nvim_buf_is_valid(panel.buf) then
    return
  end
  local conv = ai.get(key)
  local lines = M.format(conv.transcript, conv.running ~= nil)
  local win = find_win(panel.buf)
  local follow = true
  if win then
    local cur = vim.api.nvim_win_get_cursor(win)[1]
    -- Follow the answer only while the cursor sits at the end, so the user can scroll back.
    follow = cur >= vim.api.nvim_buf_line_count(panel.buf) - 1
  end
  util.set_lines(panel.buf, lines)
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(w) == panel.buf then
      vim.wo[w].winbar = winbar(key)
      if follow and w == win then
        vim.api.nvim_win_set_cursor(w, { #lines, 0 })
      end
    end
  end
end

-- Coalesce bursts of streamed text into one redraw per 60 ms.
ai.on_change(function(key)
  if not panels[key] or pending_render[key] then
    return
  end
  pending_render[key] = true
  vim.defer_fn(function()
    render(key)
  end, 60)
end)

-- Keep the spinner moving while an answer streams.
local spinner_timer
local function ensure_spinner()
  if spinner_timer then
    return
  end
  spinner_timer = vim.uv.new_timer()
  spinner_timer:start(
    150,
    150,
    vim.schedule_wrap(function()
      local any = false
      for key, panel in pairs(panels) do
        if vim.api.nvim_buf_is_valid(panel.buf) and ai.is_running(key) then
          any = true
          for _, w in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_buf(w) == panel.buf then
              vim.wo[w].winbar = winbar(key)
            end
          end
        end
      end
      if not any and spinner_timer then
        spinner_timer:stop()
        spinner_timer:close()
        spinner_timer = nil
      end
    end)
  )
end

local function get_buf(pr)
  local panel = panels[pr.key]
  if panel and vim.api.nvim_buf_is_valid(panel.buf) then
    panel.pr = pr
    return panel.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  pcall(vim.api.nvim_buf_set_name, buf, ("prw://chat/%s#%d"):format(pr.repo, pr.number))
  vim.bo[buf].filetype = "markdown"
  panels[pr.key] = { buf = buf, pr = pr }
  local keys = config.options.keymaps.chat
  util.map(buf, keys, {
    ask = {
      fn = function()
        M.ask(panels[pr.key].pr)
      end,
      desc = "Ask a follow-up question",
    },
    cancel = {
      fn = function()
        ai.cancel(pr.key)
      end,
      desc = "Cancel the running answer",
    },
    flush = {
      fn = function()
        M.flush(pr.key)
      end,
      desc = "Flush the AI session",
    },
    close = {
      fn = function()
        local win = find_win(buf)
        if win and #vim.api.nvim_tabpage_list_wins(0) > 1 then
          vim.api.nvim_win_close(win, false)
        end
      end,
      desc = "Close the chat",
    },
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      panels[pr.key] = nil
    end,
  })
  render(pr.key)
  return buf
end

--- Point an open chat at fresh pull request data (after a reload).
---@param pr PrwPr
function M.update_pr(pr)
  local panel = panels[pr.key]
  if panel then
    panel.pr = pr
  end
end

--- Show the chat of a pull request in the current tab. Returns its window.
---@param pr PrwPr
---@param focus boolean|nil
---@return integer
function M.open(pr, focus)
  local buf = get_buf(pr)
  local win = find_win(buf)
  if not win then
    local cur = vim.api.nvim_get_current_win()
    vim.cmd("botright vsplit")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
    vim.api.nvim_win_set_width(win, config.options.ui.chat_width)
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].conceallevel = 2
    vim.wo[win].winfixwidth = true
    if not focus then
      vim.api.nvim_set_current_win(cur)
    end
  elseif focus then
    vim.api.nvim_set_current_win(win)
  end
  render(pr.key)
  if ai.is_running(pr.key) then
    ensure_spinner()
  end
  return win
end

--- Toggle the chat window of a pull request.
---@param pr PrwPr
function M.toggle(pr)
  local panel = panels[pr.key]
  local win = panel and vim.api.nvim_buf_is_valid(panel.buf) and find_win(panel.buf)
  if win and #vim.api.nvim_tabpage_list_wins(0) > 1 then
    vim.api.nvim_win_close(win, false)
  else
    M.open(pr, true)
  end
end

--- Send a question and show the chat.
---@param pr PrwPr
---@param display string
---@param message string
function M.send(pr, display, message)
  M.open(pr, false)
  if ai.ask(pr, display, message) then
    ensure_spinner()
    render(pr.key)
  end
end

--- Ask a free-form follow-up question.
---@param pr PrwPr
---@param selection PrwSelection|nil
function M.ask(pr, selection)
  local prompts = require("pr-walkthrough.ai.prompts")
  local title = selection and ("Ask about %s, %s"):format(selection.path, selection.side_label)
    or ("Ask about %s#%d"):format(pr.repo, pr.number)
  float.input({
    title = title,
    context = selection and selection.lines or nil,
    on_submit = function(text)
      if text == "" then
        return
      end
      local display = text
      if selection then
        display = ("`%s`, %s:\n%s"):format(selection.path, selection.side_label, text)
      end
      M.send(pr, display, prompts.question(text, selection))
    end,
  })
end

--- Ask for confirmation, then flush the session.
---@param key string
function M.flush(key)
  local choice = vim.fn.confirm("Flush the AI session? The assistant forgets this conversation.", "&Flush\n&Cancel", 2)
  if choice == 1 then
    ai.flush(key)
    util.notify("AI session flushed")
  end
end

return M
