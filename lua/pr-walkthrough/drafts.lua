--- Pending review comments: drafts kept on disk per pull request until they are submitted with a review.
local util = require("pr-walkthrough.util")

local M = {}

---@class PrwDraft: PrwCommentTarget
---@field id string
---@field body string
---@field commit_id string head commit the line numbers refer to
---@field created_at string
---@field line_text string|nil text of the commented line when it was written
---@field start_text string|nil text of the first line of a range

local SIDES = { LEFT = true, RIGHT = true }

local function file_of(key)
  local name = vim.fn.sha256(key):sub(1, 24) .. ".json"
  return vim.fs.joinpath(vim.fn.stdpath("state") --[[@as string]], "pr-walkthrough", "drafts", name)
end

local function positive_int(n)
  return type(n) == "number" and n >= 1 and n == math.floor(n)
end

--- Whether a decoded entry is a usable draft; anything else in the file is dropped.
---@param d any
---@return boolean
function M.valid(d)
  if type(d) ~= "table" then
    return false
  end
  if type(d.id) ~= "string" or type(d.path) ~= "string" or d.path == "" then
    return false
  end
  if type(d.body) ~= "string" or vim.trim(d.body) == "" or type(d.commit_id) ~= "string" then
    return false
  end
  if not positive_int(d.line) or not SIDES[d.side] then
    return false
  end
  if d.start_line ~= nil and (not positive_int(d.start_line) or not SIDES[d.start_side]) then
    return false
  end
  if
    (d.line_text ~= nil and type(d.line_text) ~= "string") or (d.start_text ~= nil and type(d.start_text) ~= "string")
  then
    return false
  end
  return true
end

--- Drafts saved for a pull request, oldest first.
---@param key string pull request URL
---@return PrwDraft[]
function M.load(key)
  local text = util.read_file(file_of(key))
  if not text then
    return {}
  end
  local data = util.json_decode(text)
  if type(data) ~= "table" or data.key ~= key or type(data.drafts) ~= "table" then
    return {}
  end
  local out = {}
  for _, d in ipairs(data.drafts) do
    if M.valid(d) then
      out[#out + 1] = {
        id = d.id,
        path = d.path,
        line = d.line,
        side = d.side,
        start_line = d.start_line,
        start_side = d.start_line and d.start_side or nil,
        body = d.body,
        commit_id = d.commit_id,
        created_at = type(d.created_at) == "string" and d.created_at or "",
        line_text = d.line_text,
        start_text = d.start_line and d.start_text or nil,
      }
    end
  end
  return out
end

--- Save the drafts of a pull request; an empty list removes the file.
---@param key string
---@param drafts PrwDraft[]
---@return boolean, string|nil
function M.save(key, drafts)
  local path = file_of(key)
  if #drafts == 0 then
    os.remove(path)
    return true, nil
  end
  local ok, err = util.write_file(path, vim.json.encode({ key = key, drafts = drafts }))
  if ok then
    -- Unpublished review text: readable by the user only.
    pcall(vim.uv.fs_chmod, path, tonumber("600", 8))
  end
  return ok, err
end

--- Apply a change to the drafts on disk and save them.
---@param key string
---@param fn fun(list: PrwDraft[]) changes the list in place
---@return PrwDraft[] list, boolean ok, string|nil err
function M.update(key, fn)
  local list = M.load(key)
  fn(list)
  local ok, err = M.save(key, list)
  return list, ok, err
end

--- A new draft for a comment target.
---@param target PrwCommentTarget
---@param body string
---@param commit_id string
---@param files PrwFile[]|nil the diff the comment was written on, to remember the text of its lines
---@return PrwDraft
function M.new(target, body, commit_id, files)
  local render = require("pr-walkthrough.render")
  return {
    line_text = files and render.line_text(files, target.path, target.side, target.line),
    start_text = files
      and target.start_line
      and render.line_text(files, target.path, target.start_side, target.start_line),
    id = util.uuid(),
    path = target.path,
    line = target.line,
    side = target.side,
    start_line = target.start_line,
    start_side = target.start_line and target.start_side or nil,
    body = body,
    commit_id = commit_id,
    created_at = os.date("!%Y-%m-%dT%H:%M:%SZ") --[[@as string]],
  }
end

--- Move drafts written on another commit to the head when their lines read the same at the same place in its
--- diff (a push that did not touch them). Returns the ids of the drafts moved.
---@param list PrwDraft[] changed in place
---@param head string
---@param files PrwFile[] diff of the head
---@return table<string, boolean>
function M.reanchor(list, head, files)
  local render = require("pr-walkthrough.render")
  local moved = {}
  for _, d in ipairs(list) do
    if head ~= "" and d.commit_id ~= head and d.line_text then
      local text, hunk = render.line_text(files, d.path, d.side, d.line)
      local same = text == d.line_text
      if same and d.start_line then
        -- GitHub takes a multi-line comment only within one hunk.
        local start_text, start_hunk = render.line_text(files, d.path, d.start_side, d.start_line)
        same = d.start_text ~= nil and start_text == d.start_text and start_hunk == hunk
      end
      if same then
        d.commit_id = head
        moved[d.id] = true
      end
    end
  end
  return moved
end

--- Short description of where a comment goes, e.g. "src/app.lua:4" or "src/app.lua:old 3-new 5".
---@param target PrwCommentTarget
---@return string
function M.where(target)
  if not target.start_line then
    return ("%s:%d"):format(target.path, target.line)
  end
  local sides = target.start_side ~= target.side
  return ("%s:%s%d-%s%d"):format(
    target.path,
    sides and (target.start_side == "LEFT" and "old " or "new ") or "",
    target.start_line,
    sides and (target.side == "LEFT" and "old " or "new ") or "",
    target.line
  )
end

return M
