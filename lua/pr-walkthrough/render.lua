--- Turns parsed diff files into buffer lines, a line map and extmark specs. No editor state is touched.
local M = {}

M.STATUS_ICON = { added = "A", deleted = "D", modified = "M", renamed = "R" }

---@class PrwRowInfo
---@field type "file"|"hunk"|"line"|"info"|"blank"
---@field file integer index in files
---@field hunk integer|nil
---@field dl PrwDiffLine|nil

---@class PrwMark
---@field row integer 0-based
---@field opts table nvim_buf_set_extmark options (col 0)

---@class PrwRendered
---@field lines string[]
---@field rows PrwRowInfo[] indexed by 1-based buffer line
---@field file_rows integer[] 1-based header line of each file
---@field hunk_rows integer[] 1-based header line of every hunk, ascending
---@field marks PrwMark[]
---@field outdated table<integer, integer> file index -> outdated comment count
---@field threads table<integer, table[]> 1-based buffer line -> review threads shown under it
---@field pending_rows table<integer, PrwDraft[]> 1-based buffer line -> pending comments shown below it

local function digits(n)
  return #tostring(math.max(n, 1))
end

--- Display text of a file header.
---@param f PrwFile
---@return string
function M.file_title(f)
  local icon = M.STATUS_ICON[f.status] or "M"
  if f.status == "renamed" and f.old_path ~= f.path then
    return ("%s %s → %s"):format(icon, f.old_path, f.path)
  end
  return ("%s %s"):format(icon, f.path)
end

--- Group comments into threads and index them by file path, side and line.
---@param comments table[]
---@return table<string, table[]> key "path\0SIDE\0line" -> list of threads (each a list of comments)
---@return table<string, integer> path -> outdated thread count
---@return table<string, table[]> path -> file-level threads
function M.index_comments(comments)
  local roots, by_id, order = {}, {}, {}
  for _, c in ipairs(comments or {}) do
    by_id[c.id] = c
  end
  for _, c in ipairs(comments or {}) do
    local root = c
    local guard = 0
    while root.in_reply_to_id and by_id[root.in_reply_to_id] and guard < 100 do
      root = by_id[root.in_reply_to_id]
      guard = guard + 1
    end
    if not roots[root.id] then
      roots[root.id] = { root }
      order[#order + 1] = root.id
    end
    if root ~= c then
      table.insert(roots[root.id], c)
    end
  end
  local index, outdated, file_level = {}, {}, {}
  for _, id in ipairs(order) do
    local thread = roots[id]
    local root = thread[1]
    if root.subject_type == "file" then
      file_level[root.path] = file_level[root.path] or {}
      table.insert(file_level[root.path], thread)
    elseif root.line == nil then
      outdated[root.path] = (outdated[root.path] or 0) + 1
    else
      local key = table.concat({ root.path or "", root.side or "RIGHT", tostring(root.line) }, "\0")
      index[key] = index[key] or {}
      table.insert(index[key], thread)
    end
  end
  return index, outdated, file_level
end

local function comment_virt_lines(threads, age, states)
  local out = {}
  for _, thread in ipairs(threads) do
    for i, c in ipairs(thread) do
      local who = c.user and c.user.login or "?"
      local head = ("%s %s%s"):format(
        i == 1 and "▍💬" or "▍  ↳",
        who,
        age and (" · " .. age(c.created_at)) or ""
      )
      local state = i == 1 and states and states[c.id]
      if state and state.resolved then
        out[#out + 1] = { { head, "PrwCommentAuthor" }, { " · ✓ resolved", "PrwViewed" } }
      else
        out[#out + 1] = { { head, "PrwCommentAuthor" } }
      end
      for _, l in ipairs(vim.split(c.body or "", "\r?\n")) do
        out[#out + 1] = { { "▍    " .. l, "PrwComment" } }
      end
    end
  end
  return out
end

--- Virtual lines of pending (not yet submitted) review comments.
---@param list PrwDraft[]
local function pending_virt_lines(list)
  local out = {}
  for _, d in ipairs(list) do
    local head_text = "▍✎ pending comment"
    if d.start_line then
      local sides = d.start_side ~= d.side
      head_text = head_text
        .. (" · lines %s%d–%s%d"):format(
          sides and (d.start_side == "LEFT" and "old " or "new ") or "",
          d.start_line,
          sides and (d.side == "LEFT" and "old " or "new ") or "",
          d.line
        )
    end
    out[#out + 1] = { { head_text, "PrwPending" } }
    for _, l in ipairs(vim.split(d.body or "", "\r?\n")) do
      out[#out + 1] = { { "▍    " .. l, "PrwPendingBody" } }
    end
  end
  return out
end

---@class PrwRenderOpts
---@field comments table[]|nil review comments from the API
---@field threads table<integer, PrwThreadState>|nil review thread states by first comment id
---@field pending PrwDraft[]|nil comments of the pending review
---@field head string|nil head commit of the pull request; pending comments written on another one are not drawn,
--- since their line numbers refer to another version of the files
---@field viewed table<string, boolean>|nil
---@field age fun(iso: string): string|nil

---@param files PrwFile[]
---@param opts PrwRenderOpts|nil
---@return PrwRendered
function M.render(files, opts)
  opts = opts or {}
  local viewed = opts.viewed or {}
  local threads, outdated_by_path, file_threads = M.index_comments(opts.comments)
  local pending, pending_by_path = {}, {}
  for _, d in ipairs(opts.pending or {}) do
    if not opts.head or d.commit_id == opts.head then
      local key = table.concat({ d.path, d.side, tostring(d.line) }, "\0")
      pending[key] = pending[key] or {}
      table.insert(pending[key], d)
      pending_by_path[d.path] = (pending_by_path[d.path] or 0) + 1
    end
  end

  local max_line = 1
  for _, f in ipairs(files) do
    for _, h in ipairs(f.hunks) do
      max_line = math.max(max_line, h.old_start + h.old_count, h.new_start + h.new_count)
    end
  end
  local w = digits(max_line)
  local blank_gutter = string.rep(" ", w * 2 + 1) .. " │"

  local r = {
    lines = {},
    rows = {},
    file_rows = {},
    hunk_rows = {},
    marks = {},
    outdated = {},
    threads = {},
    pending_rows = {},
  }
  local function add(text, info)
    r.lines[#r.lines + 1] = text
    r.rows[#r.rows + 1] = info
    return #r.lines
  end
  local function mark(row, o)
    r.marks[#r.marks + 1] = { row = row - 1, opts = o }
  end

  for fi, f in ipairs(files) do
    if fi > 1 then
      add("", { type = "blank", file = fi - 1 })
    end
    local row = add(M.file_title(f), { type = "file", file = fi })
    r.file_rows[fi] = row
    local stats = { { ("  +%d"):format(f.additions), "PrwAddText" }, { (" -%d"):format(f.deletions), "PrwDeleteText" } }
    if viewed[f.path] then
      stats[#stats + 1] = { "  ✓ viewed", "PrwViewed" }
    end
    local outdated = outdated_by_path[f.path] or 0
    if outdated > 0 then
      r.outdated[fi] = outdated
      stats[#stats + 1] = { ("  · %d outdated comment%s"):format(outdated, outdated == 1 and "" or "s"), "PrwComment" }
    end
    if pending_by_path[f.path] then
      stats[#stats + 1] = { ("  · %d pending"):format(pending_by_path[f.path]), "PrwPending" }
    end
    mark(row, { line_hl_group = "PrwFileHeader", virt_text = stats, virt_text_pos = "eol" })
    if file_threads[f.path] then
      r.threads[row] = file_threads[f.path]
      mark(row, { virt_lines = comment_virt_lines(file_threads[f.path], opts.age, opts.threads) })
    end

    if f.binary then
      local info = add("Binary file not shown", { type = "info", file = fi })
      mark(info, { line_hl_group = "PrwInfo" })
    elseif f.too_large then
      local info = add("Diff too large to show; open it with gd or gf", { type = "info", file = fi })
      mark(info, { line_hl_group = "PrwInfo" })
    elseif #f.hunks == 0 then
      local text = f.status == "renamed" and "File renamed without changes" or "No content changes"
      local info = add(text, { type = "info", file = fi })
      mark(info, { line_hl_group = "PrwInfo" })
    end

    for hi, h in ipairs(f.hunks) do
      local hrow = add(h.header, { type = "hunk", file = fi, hunk = hi })
      r.hunk_rows[#r.hunk_rows + 1] = hrow
      mark(hrow, {
        line_hl_group = "PrwHunk",
        virt_text = { { blank_gutter, "PrwLineNr" } },
        virt_text_pos = "inline",
      })
      for _, dl in ipairs(h.lines) do
        local lrow = add(dl.text, { type = "line", file = fi, hunk = hi, dl = dl })
        local gutter = ("%" .. w .. "s %" .. w .. "s │"):format(dl.old or "", dl.new or "")
        local hl = dl.kind == "+" and "PrwAdd" or dl.kind == "-" and "PrwDelete" or nil
        mark(lrow, {
          line_hl_group = hl,
          virt_text = { { gutter, "PrwLineNr" } },
          virt_text_pos = "inline",
        })
        local key, left_key
        if dl.kind == "-" then
          key = table.concat({ f.path, "LEFT", tostring(dl.old) }, "\0")
        elseif dl.kind == "+" or dl.kind == " " then
          key = table.concat({ f.path, "RIGHT", tostring(dl.new) }, "\0")
          if dl.kind == " " then
            left_key = table.concat({ f.path, "LEFT", tostring(dl.old) }, "\0")
          end
        end
        local t = key and threads[key]
        if t == nil and left_key then
          t = threads[left_key]
        end
        local p = key and pending[key]
        if left_key and pending[left_key] then
          p = vim.list_extend(vim.list_extend({}, p or {}), pending[left_key])
        end
        if t or p then
          local vl = t and comment_virt_lines(t, opts.age, opts.threads) or {}
          if t then
            r.threads[lrow] = t
          end
          if p then
            vim.list_extend(vl, pending_virt_lines(p))
            r.pending_rows[lrow] = p
          end
          mark(lrow, { virt_lines = vl })
        end
      end
    end
  end
  if #r.lines == 0 then
    add("This pull request has no changed files.", { type = "info", file = 0 })
  end
  return r
end

--- Text of a line of the diff (without the +/-/space marker), or nil when the diff does not show it.
---@param files PrwFile[]
---@param path string
---@param side "LEFT"|"RIGHT"
---@param line integer
---@return string|nil text, integer|nil hunk index of the hunk showing it
function M.line_text(files, path, side, line)
  for _, f in ipairs(files) do
    if f.path == path then
      for hi, h in ipairs(f.hunks) do
        for _, dl in ipairs(h.lines) do
          local n = side == "LEFT" and dl.kind ~= "+" and dl.old or side == "RIGHT" and dl.kind ~= "-" and dl.new
          if n == line and dl.kind ~= "\\" then
            return dl.text:sub(2), hi
          end
        end
      end
    end
  end
  return nil
end

--- Index of the file shown at a buffer line (1-based), or nil.
---@param rendered PrwRendered
---@param lnum integer
---@return integer|nil
function M.file_at(rendered, lnum)
  local info = rendered.rows[lnum]
  if info and info.file and info.file > 0 then
    return info.file
  end
  return nil
end

--- Rows of the hunk containing lnum (header to last line), or nil.
---@param rendered PrwRendered
---@param lnum integer
---@return integer|nil, integer|nil
function M.hunk_range(rendered, lnum)
  local info = rendered.rows[lnum]
  if not info or not info.hunk then
    return nil, nil
  end
  local first, last = lnum, lnum
  while first > 1 and rendered.rows[first].type ~= "hunk" do
    first = first - 1
  end
  while
    rendered.rows[last + 1]
    and rendered.rows[last + 1].type == "line"
    and rendered.rows[last + 1].file == info.file
    and rendered.rows[last + 1].hunk == info.hunk
  do
    last = last + 1
  end
  return first, last
end

--- Comment target for buffer lines first..last, or nil and the reason.
---@param rendered PrwRendered
---@param files PrwFile[]
---@param first integer
---@param last integer
---@return PrwCommentTarget|nil, string|nil
function M.comment_target(rendered, files, first, last)
  local function side_line(info)
    local dl = info.dl
    if dl.kind == "-" then
      return "LEFT", dl.old
    end
    return "RIGHT", dl.new
  end
  -- Skip hunk headers and "\ No newline" markers at the edges of a selection.
  while
    first <= last
    and not (rendered.rows[first] and rendered.rows[first].type == "line" and rendered.rows[first].dl.kind ~= "\\")
  do
    first = first + 1
  end
  while
    last >= first
    and not (rendered.rows[last] and rendered.rows[last].type == "line" and rendered.rows[last].dl.kind ~= "\\")
  do
    last = last - 1
  end
  if first > last then
    return nil, "put the cursor on a changed or context line of the diff"
  end
  local a, b = rendered.rows[first], rendered.rows[last]
  if a.file ~= b.file or a.hunk ~= b.hunk then
    return nil, "a comment can only span lines of one hunk"
  end
  local side, line = side_line(b)
  local target = { path = files[b.file].path, side = side, line = line }
  if first ~= last then
    target.start_side, target.start_line = side_line(a)
    if side == "LEFT" and target.start_side == "RIGHT" then
      -- GitHub rejects a range from the head side to the base side. Start at the first selected
      -- line that exists on the base side (a context or deleted line) instead.
      for row = first, last do
        local dl = rendered.rows[row].dl
        if dl and dl.old and dl.kind ~= "\\" then
          target.start_side, target.start_line = "LEFT", dl.old
          break
        end
      end
      if target.start_line == line then
        target.start_side, target.start_line = nil, nil
      end
    end
  end
  return target, nil
end

return M
