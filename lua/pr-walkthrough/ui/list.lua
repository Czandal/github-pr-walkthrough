--- Pull request list: open pull requests you created, are assigned to or are asked to review.
local config = require("pr-walkthrough.config")
local util = require("pr-walkthrough.util")
local gh = require("pr-walkthrough.gh")

local M = {}

local NS = vim.api.nvim_create_namespace("pr-walkthrough-list")
local BUF_NAME = "prw://pulls"

---@type {buf: integer|nil, items: table<integer, PrwListItem>, loading: boolean}
local state = { buf = nil, items = {}, loading = false }

--- Lines and highlights for the list.
---@param items PrwListItem[]
---@param width integer
---@return string[] lines, table<integer, PrwListItem> row_items, table[] highlights {row, col_start, col_end, group}
function M.format(items, width)
  local lines, rows, hls = {}, {}, {}
  local repo_w, num_w = 4, 2
  for _, it in ipairs(items) do
    repo_w = math.max(repo_w, vim.fn.strdisplaywidth(it.repo))
    num_w = math.max(num_w, #tostring(it.number) + 1)
  end
  repo_w = math.min(repo_w, 32)
  local last_reason
  for _, it in ipairs(items) do
    if it.reason ~= last_reason then
      if #lines > 0 then
        lines[#lines + 1] = ""
      end
      local label = it.reason
      local count = 0
      for _, r in ipairs(gh.REASONS) do
        if r.key == it.reason then
          label = r.label
        end
      end
      for _, other in ipairs(items) do
        if other.reason == it.reason then
          count = count + 1
        end
      end
      lines[#lines + 1] = ("%s (%d)"):format(label, count)
      hls[#hls + 1] = { #lines - 1, 0, -1, "PrwSection" }
      last_reason = it.reason
    end
    local tags = {}
    if it.draft then
      tags[#tags + 1] = "draft"
    end
    if it.reason ~= "assigned" and it.reasons.assigned then
      tags[#tags + 1] = "assigned"
    end
    if it.reason ~= "authored" and it.reasons.authored then
      tags[#tags + 1] = "yours"
    end
    for _, l in ipairs(it.labels) do
      tags[#tags + 1] = l
    end
    local left = ("  %s %s  "):format(util.fit(it.repo, repo_w), util.fit("#" .. it.number, num_w))
    local right = ("  @%s · %s"):format(it.author, util.age(it.updated_at))
    if #tags > 0 then
      right = "  [" .. table.concat(tags, ", ") .. "]" .. right
    end
    local title_w = math.max(20, width - vim.fn.strdisplaywidth(left) - vim.fn.strdisplaywidth(right) - 1)
    local line = left .. util.fit(it.title, title_w) .. right
    lines[#lines + 1] = line
    rows[#lines] = it
    local repo_end = 2 + #util.fit(it.repo, repo_w)
    hls[#hls + 1] = { #lines - 1, 2, repo_end, "PrwRepo" }
    hls[#hls + 1] = { #lines - 1, repo_end + 1, repo_end + 1 + #util.fit("#" .. it.number, num_w), "PrwNumber" }
    hls[#hls + 1] = { #lines - 1, #line - #right, -1, it.draft and "PrwDraft" or "PrwMeta" }
  end
  if #items == 0 then
    lines = { "No open pull requests need you right now." }
  end
  return lines, rows, hls
end

local function header_lines(errors)
  local keys = config.options.keymaps.list
  local hint = {}
  for _, k in ipairs({ { "open", "open" }, { "browser", "browser" }, { "refresh", "refresh" }, { "help", "help" } }) do
    if keys[k[1]] then
      hint[#hint + 1] = keys[k[1]] .. " " .. k[2]
    end
  end
  local lines = { "Pull requests  ·  " .. table.concat(hint, "  ") }
  for _, e in ipairs(errors or {}) do
    lines[#lines + 1] = "! " .. e
  end
  lines[#lines + 1] = ""
  return lines
end

local function draw(items, errors)
  local buf = state.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local win = vim.fn.bufwinid(buf)
  local width = win ~= -1 and vim.api.nvim_win_get_width(win) or vim.o.columns
  local header = header_lines(errors)
  local body, rows, hls = M.format(items, width)
  local lines = vim.list_extend(vim.deepcopy(header), body)
  util.set_lines(buf, lines)
  vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
  vim.api.nvim_buf_set_extmark(buf, NS, 0, 0, { line_hl_group = "PrwTitle" })
  for i = 2, #header - 1 do
    vim.api.nvim_buf_set_extmark(buf, NS, i - 1, 0, { line_hl_group = "PrwError" })
  end
  local offset = #header
  state.items = {}
  for row, it in pairs(rows) do
    state.items[row + offset] = it
  end
  for _, h in ipairs(hls) do
    local row = h[1] + offset
    local text = lines[row + 1] or ""
    local end_col = h[3] == -1 and #text or math.min(h[3], #text)
    if h[2] < end_col then
      vim.api.nvim_buf_set_extmark(buf, NS, row, h[2], { end_col = end_col, hl_group = h[4] })
    end
  end
  if win ~= -1 then
    -- Put the cursor on the first pull request.
    local first = math.huge
    for row in pairs(state.items) do
      first = math.min(first, row)
    end
    local cur = vim.api.nvim_win_get_cursor(win)[1]
    if not state.items[cur] and first ~= math.huge then
      vim.api.nvim_win_set_cursor(win, { first, 0 })
    end
  end
end

--- Fetch and redraw.
function M.refresh()
  if state.loading then
    return
  end
  state.loading = true
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    util.set_lines(state.buf, vim.list_extend(header_lines(), { "Loading pull requests…" }))
  end
  gh.list_prs(function(err, items, partial)
    state.loading = false
    if err then
      if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
        util.set_lines(
          state.buf,
          vim.list_extend(header_lines(), {
            "Could not load pull requests: " .. err,
            "",
            "Check that `gh auth status` succeeds, then press " .. (config.options.keymaps.list.refresh or "r") .. ".",
          })
        )
      end
      return
    end
    draw(items or {}, partial)
  end)
end

local function current_item()
  local row = vim.api.nvim_win_get_cursor(0)[1]
  return state.items[row]
end

local function show_help()
  local keys = config.options.keymaps.list
  local lines = { "# Pull request list", "" }
  for _, k in ipairs({
    { "open", "Open the pull request" },
    { "browser", "Open it in the browser" },
    { "refresh", "Reload the list" },
    { "close", "Close the list" },
  }) do
    if keys[k[1]] then
      lines[#lines + 1] = ("- `%s` %s"):format(keys[k[1]], k[2])
    end
  end
  require("pr-walkthrough.ui.float").view("Help", lines)
end

--- Open (or focus) the list in the current window.
function M.open()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    local win = vim.fn.bufwinid(state.buf)
    if win ~= -1 then
      vim.api.nvim_set_current_win(win)
    else
      vim.api.nvim_win_set_buf(0, state.buf)
    end
    M.refresh()
    return
  end
  local buf = util.scratch(BUF_NAME, "prw-list")
  vim.bo[buf].bufhidden = "hide"
  state.buf = buf
  -- Local to this buffer in each window that shows it (:setlocal), so other buffers keep the user's settings.
  vim.api.nvim_create_autocmd("BufWinEnter", {
    buffer = buf,
    callback = function()
      vim.wo[0][0].wrap = false
      vim.wo[0][0].cursorline = true
      vim.wo[0][0].number = false
      vim.wo[0][0].relativenumber = false
    end,
  })
  vim.api.nvim_win_set_buf(0, buf)
  util.map(buf, config.options.keymaps.list, {
    open = {
      fn = function()
        local it = current_item()
        if it then
          require("pr-walkthrough.ui.review").open(it.repo, it.number)
        end
      end,
      desc = "Open pull request",
    },
    browser = {
      fn = function()
        local it = current_item()
        if it then
          vim.ui.open(it.url)
        end
      end,
      desc = "Open in browser",
    },
    refresh = { fn = M.refresh, desc = "Refresh" },
    close = {
      fn = function()
        if #vim.api.nvim_list_wins() > 1 then
          vim.cmd.close()
        else
          pcall(vim.cmd.bprevious)
        end
      end,
      desc = "Close",
    },
    help = { fn = show_help, desc = "Help" },
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      state.buf = nil
      state.items = {}
    end,
  })
  M.refresh()
end

return M
