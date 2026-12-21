--- Floating windows: a multi-line editor for messages and a read-only viewer.
local config = require("pr-walkthrough.config")
local util = require("pr-walkthrough.util")

local M = {}

--- Lines of context shown above the editor at most.
local MAX_CONTEXT = 12

local function wrap_context(lines, width)
  local out = {}
  for _, l in ipairs(lines) do
    local indent = l:match("^%s*")
    local parts = util.wrap(l, math.max(10, width - #indent))
    if #parts == 0 then
      out[#out + 1] = ""
    end
    for _, p in ipairs(parts) do
      out[#out + 1] = indent .. p
    end
  end
  return out
end

local function geometry(width_ratio, height_ratio, min_w, min_h)
  local cols, rows = vim.o.columns, vim.o.lines - vim.o.cmdheight - 2
  local width = math.min(cols - 4, math.max(min_w, math.floor(cols * width_ratio)))
  local height = math.min(rows - 2, math.max(min_h, math.floor(rows * height_ratio)))
  return {
    relative = "editor",
    width = math.max(width, 10),
    height = math.max(height, 3),
    row = math.max(0, math.floor((rows - height) / 2)),
    col = math.max(0, math.floor((cols - width) / 2)),
    style = "minimal",
    border = config.options.ui.border,
  }
end

---@class PrwInputOpts
---@field title string
---@field context string[]|nil read-only lines shown above the editor (e.g. the code being asked about)
---@field context_wrap boolean|nil wrap context lines at the window width, keeping their indent (for prose)
---@field context_tail boolean|nil when the context is too long, show its last lines instead of its first
---@field initial string|nil
---@field on_submit fun(text: string, reopen: fun(message: string|nil))
--- reopen() shows the editor again with the submitted text, e.g. after the post failed.
---@field on_cancel fun()|nil

--- Open a markdown editor; submit with <C-s> (any mode) or <CR> in normal mode, cancel with q or <Esc>.
---@param opts PrwInputOpts
---@return integer buf, integer win
function M.input(opts)
  local keys = config.options.keymaps.input
  local buf = util.scratch(nil, "markdown")
  local lines = vim.split(opts.initial or "", "\n")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

  local win_opts = geometry(0.6, 0.35, 60, 8)
  local hints = {}
  if keys.submit then
    hints[#hints + 1] = keys.submit .. " submit"
  end
  if keys.submit_normal then
    hints[#hints + 1] = keys.submit_normal .. " (normal) submit"
  end
  if keys.cancel then
    hints[#hints + 1] = keys.cancel .. "/<Esc> (normal) cancel"
  end
  win_opts.title = " " .. opts.title .. " "
  win_opts.title_pos = "center"
  win_opts.footer = " " .. table.concat(hints, " · ") .. " "
  win_opts.footer_pos = "center"

  local ctx_win
  if opts.context and #opts.context > 0 then
    -- Show the context in a second float right above the editor.
    local src = opts.context_wrap and wrap_context(opts.context, win_opts.width) or opts.context
    local ctx_lines
    if #src <= MAX_CONTEXT then
      ctx_lines = src
    elseif opts.context_tail then
      ctx_lines = vim.list_slice(src, #src - MAX_CONTEXT + 1)
      table.insert(ctx_lines, 1, ("… %d earlier lines"):format(#src - MAX_CONTEXT))
    else
      ctx_lines = vim.list_slice(src, 1, MAX_CONTEXT)
      ctx_lines[#ctx_lines + 1] = ("… %d more lines"):format(#src - MAX_CONTEXT)
    end
    local ctx_buf = util.scratch(nil, "diff")
    util.set_lines(ctx_buf, ctx_lines)
    local h = #ctx_lines
    win_opts.row = math.max(h + 2, win_opts.row)
    ctx_win = vim.api.nvim_open_win(ctx_buf, false, {
      relative = "editor",
      width = win_opts.width,
      height = h,
      row = win_opts.row - h - 2,
      col = win_opts.col,
      style = "minimal",
      border = config.options.ui.border,
      focusable = false,
      zindex = 49,
    })
  end

  local win = vim.api.nvim_open_win(buf, true, win_opts)
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true

  local closed = false
  local function close()
    if closed then
      return
    end
    closed = true
    util.close_win(win)
    util.close_win(ctx_win)
  end
  local function submit()
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    vim.cmd.stopinsert()
    close()
    local trimmed = vim.trim(text)
    opts.on_submit(trimmed, function(message)
      if message then
        util.warn(message)
      end
      M.input(vim.tbl_extend("force", opts, { initial = trimmed }))
    end)
  end
  local function cancel()
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    if vim.trim(text) ~= "" and vim.fn.confirm("Discard this draft?", "&Discard\n&Keep editing", 2) ~= 1 then
      return
    end
    vim.cmd.stopinsert()
    close()
    if opts.on_cancel then
      opts.on_cancel()
    end
  end
  if keys.submit then
    vim.keymap.set({ "n", "i" }, keys.submit, submit, { buffer = buf, desc = "Submit" })
  end
  if keys.submit_normal then
    vim.keymap.set("n", keys.submit_normal, submit, { buffer = buf, desc = "Submit" })
  end
  if keys.cancel then
    vim.keymap.set("n", keys.cancel, cancel, { buffer = buf, nowait = true, desc = "Cancel" })
  end
  vim.keymap.set("n", "<Esc>", cancel, { buffer = buf, desc = "Cancel" })
  -- Leaving the window keeps the draft; closing it any other way still removes the context float.
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      vim.schedule(close)
    end,
  })
  if opts.initial == nil or opts.initial == "" then
    vim.cmd.startinsert()
  end
  return buf, win
end

--- Read-only floating viewer, closed with q or <Esc>.
---@param title string
---@param lines string[]
---@param filetype string|nil
---@return integer buf, integer win
function M.view(title, lines, filetype)
  local buf = util.scratch(nil, filetype or "markdown")
  util.set_lines(buf, lines)
  local win_opts = geometry(0.7, 0.75, 60, 10)
  win_opts.title = " " .. title .. " "
  win_opts.title_pos = "center"
  win_opts.footer = " q close "
  win_opts.footer_pos = "center"
  local win = vim.api.nvim_open_win(buf, true, win_opts)
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].conceallevel = 2
  for _, lhs in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", lhs, function()
      util.close_win(win)
    end, { buffer = buf, nowait = true })
  end
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    once = true,
    callback = function()
      vim.schedule(function()
        util.close_win(win)
      end)
    end,
  })
  return buf, win
end

return M
