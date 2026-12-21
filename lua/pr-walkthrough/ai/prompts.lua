--- Messages sent to the assistant.
local render = require("pr-walkthrough.render")

local M = {}

local MAX_BODY_CHARS = 6000

--- A code fence longer than any backtick run in text.
---@param text string
---@return string
function M.fence(text)
  local longest = 0
  for run in text:gmatch("`+") do
    longest = math.max(longest, #run)
  end
  return string.rep("`", math.max(3, longest + 1))
end

---@class PrwPr
---@field key string
---@field repo string
---@field number integer
---@field url string
---@field title string
---@field body string
---@field author string
---@field base string
---@field head string
---@field head_sha string
---@field files PrwFile[]
---@field raw_diff string
---@field local_path string|nil

--- Context sent once at the start of a session (and again when the pull request changed).
---@param pr PrwPr
---@param opts {diff_file: string, inline: boolean, updated: boolean|nil}
---@return string
function M.preamble(pr, opts)
  local out = {}
  local function add(s)
    out[#out + 1] = s
  end
  if opts.updated then
    add("The pull request was updated since we last talked. This is its current state; prefer it over earlier context.")
  else
    add("I am reviewing the GitHub pull request below. Keep this context for my follow-up questions.")
  end
  add("")
  add(("# %s#%d: %s"):format(pr.repo, pr.number, pr.title))
  add(
    ("Author: @%s · base `%s` ← head `%s` · head commit %s"):format(
      pr.author,
      pr.base,
      pr.head,
      (pr.head_sha or ""):sub(1, 12)
    )
  )
  add("URL: " .. pr.url)
  if pr.local_path then
    add(
      ("Local clone: %s (your working directory). It may be on another commit than the pull request."):format(
        pr.local_path
      )
    )
  else
    add("No local clone of the repository is available; rely on the diff.")
  end
  add("")
  add("## Description")
  local body = vim.trim(pr.body or "")
  if body == "" then
    body = "(no description)"
  elseif #body > MAX_BODY_CHARS then
    body = body:sub(1, MAX_BODY_CHARS) .. "\n[description truncated]"
  end
  add(body)
  add("")
  add("## Changed files")
  for _, f in ipairs(pr.files) do
    add(("- %s (+%d -%d)"):format(render.file_title(f), f.additions, f.deletions))
  end
  add("")
  add("## Diff")
  if opts.inline then
    local fence = M.fence(pr.raw_diff)
    add(fence .. "diff")
    add(pr.raw_diff)
    add(fence)
  else
    add(
      ("The diff is too large to include here. It is in the file %s; read the parts you need."):format(opts.diff_file)
    )
  end
  return table.concat(out, "\n")
end

---@class PrwSelection
---@field path string
---@field side_label string e.g. "lines 10-14 (head)"
---@field lines string[] diff lines including +/-/space markers

--- Message for a question, optionally about a piece of the diff.
---@param question string
---@param selection PrwSelection|nil
---@return string
function M.question(question, selection)
  if not selection then
    return question
  end
  local code = table.concat(selection.lines, "\n")
  local fence = M.fence(code)
  return table.concat({
    ("About `%s`, %s, from the pull request diff:"):format(selection.path, selection.side_label),
    fence .. "diff",
    code,
    fence,
    "",
    question,
  }, "\n")
end

--- Describe the diff rows first..last as a selection, or nil when they hold no code.
---@param rendered PrwRendered
---@param files PrwFile[]
---@param first integer
---@param last integer
---@return PrwSelection|nil
function M.selection(rendered, files, first, last)
  local lines, file_idx = {}, nil
  local new_min, new_max, old_min, old_max
  for lnum = first, last do
    local info = rendered.rows[lnum]
    if info and info.file and info.file > 0 then
      if file_idx and info.file ~= file_idx then
        break
      end
      file_idx = info.file
      if info.type == "hunk" then
        lines[#lines + 1] = files[info.file].hunks[info.hunk].header
      elseif info.type == "line" then
        local dl = info.dl
        lines[#lines + 1] = dl.text
        if dl.new then
          new_min = math.min(new_min or dl.new, dl.new)
          new_max = math.max(new_max or dl.new, dl.new)
        end
        if dl.old then
          old_min = math.min(old_min or dl.old, dl.old)
          old_max = math.max(old_max or dl.old, dl.old)
        end
      end
    end
  end
  if not file_idx or #lines == 0 then
    return nil
  end
  local label
  if new_min then
    label = new_min == new_max and ("line %d (head)"):format(new_min) or ("lines %d-%d (head)"):format(new_min, new_max)
  elseif old_min then
    label = old_min == old_max and ("deleted line %d (base)"):format(old_min)
      or ("deleted lines %d-%d (base)"):format(old_min, old_max)
  else
    label = "hunk header"
  end
  return { path = files[file_idx].path, side_label = label, lines = lines }
end

--- Selection covering a whole file's diff.
---@param file PrwFile
---@return PrwSelection
function M.file_selection(file)
  local lines = {}
  for _, h in ipairs(file.hunks) do
    lines[#lines + 1] = h.header
    for _, dl in ipairs(h.lines) do
      lines[#lines + 1] = dl.text
    end
  end
  if #lines == 0 then
    lines = { "(no textual changes: " .. file.status .. (file.binary and ", binary" or "") .. ")" }
  end
  return { path = file.path, side_label = "the whole file diff", lines = lines }
end

return M
