--- Parser for the unified diffs printed by `gh pr diff` (git format).
local M = {}

---@class PrwDiffLine
---@field kind " "|"+"|"-"|"\\"
---@field text string  the line as in the diff, marker included
---@field old integer|nil line number on the base side
---@field new integer|nil line number on the head side

---@class PrwHunk
---@field header string
---@field old_start integer
---@field old_count integer
---@field new_start integer
---@field new_count integer
---@field lines PrwDiffLine[]

---@class PrwFile
---@field path string       path on the head side (base side for deleted files)
---@field old_path string   path on the base side
---@field status "added"|"deleted"|"modified"|"renamed"
---@field binary boolean
---@field hunks PrwHunk[]
---@field additions integer
---@field deletions integer
---@field patch string[]    raw diff lines of the file, headers included

local function unquote(p)
  if p:sub(1, 1) == '"' and p:sub(-1) == '"' then
    p = p:sub(2, -2)
    p = p:gsub("\\(%d%d%d)", function(oct)
      return string.char(tonumber(oct, 8))
    end)
    p = p:gsub('\\([\\"])', "%1"):gsub("\\t", "\t"):gsub("\\n", "\n")
  end
  return p
end

local function strip_prefix(p)
  p = unquote(vim.trim((p:gsub("\t.*$", ""))))
  if p == "/dev/null" then
    return nil
  end
  return (p:gsub("^[ab]/", "", 1))
end

--- Paths from a "diff --git a/X b/Y" line; exact when both sides are equal.
local function git_header_paths(line)
  local rest = line:sub(#"diff --git " + 1)
  local n = #rest
  if (n - 5) % 2 == 0 then
    local len = (n - 5) / 2
    local a, b = rest:sub(3, 2 + len), rest:sub(len + 6)
    if rest:sub(1, 2) == "a/" and rest:sub(len + 3, len + 5) == " b/" and a == b then
      return a, b
    end
  end
  local qa, qb = rest:match('^(".-")%s+(".-")$')
  if qa then
    return strip_prefix(qa), strip_prefix(qb)
  end
  local a, b = rest:match("^a/(.-) b/(.*)$")
  return a, b
end

local function parse_range(s)
  local start, count = s:match("^(%d+),(%d+)$")
  if start then
    return tonumber(start), tonumber(count)
  end
  return tonumber(s), 1
end

--- Parse "@@ -a,b +c,d @@ ..." into a hunk table, or nil.
---@param line string
---@return PrwHunk|nil
function M.parse_hunk_header(line)
  local old, new = line:match("^@@ %-(%S+) %+(%S+) @@")
  if not old then
    return nil
  end
  local os_, oc = parse_range(old)
  local ns, nc = parse_range(new)
  if not os_ or not ns then
    return nil
  end
  return { header = line, old_start = os_, old_count = oc, new_start = ns, new_count = nc, lines = {} }
end

--- Parse hunks (no file headers), as in the `patch` field of the pull request files API.
---@param lines string[]
---@param file PrwFile|nil file whose counters are updated
---@return PrwHunk[]
function M.parse_hunks(lines, file)
  local hunks = {}
  local hunk, old_no, new_no
  for _, line in ipairs(lines) do
    local h = M.parse_hunk_header(line)
    if h then
      hunk = h
      old_no, new_no = h.old_start, h.new_start
      hunks[#hunks + 1] = hunk
    elseif hunk then
      local kind = line:sub(1, 1)
      if kind == "+" then
        hunk.lines[#hunk.lines + 1] = { kind = "+", text = line, new = new_no }
        new_no = new_no + 1
        if file then
          file.additions = file.additions + 1
        end
      elseif kind == "-" then
        hunk.lines[#hunk.lines + 1] = { kind = "-", text = line, old = old_no }
        old_no = old_no + 1
        if file then
          file.deletions = file.deletions + 1
        end
      elseif kind == "\\" then
        hunk.lines[#hunk.lines + 1] = { kind = "\\", text = line }
      elseif kind == " " or line == "" then
        -- Some tools strip the trailing space of empty context lines.
        hunk.lines[#hunk.lines + 1] = { kind = " ", text = line == "" and " " or line, old = old_no, new = new_no }
        old_no, new_no = old_no + 1, new_no + 1
      end
    end
  end
  return hunks
end

---@param path string
---@return PrwFile
local function new_file(path)
  return {
    path = path,
    old_path = path,
    status = "modified",
    binary = false,
    hunks = {},
    additions = 0,
    deletions = 0,
    patch = {},
  }
end

--- Parse a full git diff into files.
---@param text string
---@return PrwFile[]
function M.parse(text)
  local files = {}
  local file ---@type PrwFile|nil
  local body ---@type string[]
  local in_hunks = false

  local function finish()
    if file then
      file.hunks = M.parse_hunks(body, file)
      files[#files + 1] = file
    end
  end

  local lines = vim.split(text, "\n", { plain = true })
  if lines[#lines] == "" then
    lines[#lines] = nil
  end
  for _, raw in ipairs(lines) do
    local line = raw:gsub("\r$", "")
    if line:sub(1, 11) == "diff --git " then
      finish()
      local a, b = git_header_paths(line)
      file = new_file(b or a or "")
      file.old_path = a or file.path
      body = {}
      in_hunks = false
      file.patch[#file.patch + 1] = line
    elseif file then
      file.patch[#file.patch + 1] = line
      if in_hunks then
        body[#body + 1] = line
      elseif line:sub(1, 2) == "@@" then
        in_hunks = true
        body[#body + 1] = line
      elseif line:match("^new file mode") then
        file.status = "added"
      elseif line:match("^deleted file mode") then
        file.status = "deleted"
      elseif line:match("^rename from ") then
        file.old_path = unquote(line:sub(#"rename from " + 1))
        file.status = "renamed"
      elseif line:match("^rename to ") then
        file.path = unquote(line:sub(#"rename to " + 1))
        file.status = "renamed"
      elseif line:match("^Binary files ") or line:match("^GIT binary patch") then
        file.binary = true
      elseif line:sub(1, 4) == "--- " then
        local p = strip_prefix(line:sub(5))
        if p then
          file.old_path = p
        else
          file.status = "added"
        end
      elseif line:sub(1, 4) == "+++ " then
        local p = strip_prefix(line:sub(5))
        if p then
          file.path = p
        else
          file.status = "deleted"
          file.path = file.old_path
        end
      end
    end
  end
  finish()
  return files
end

--- Build files from the pull request files API (fallback when the diff is too large for `gh pr diff`).
---@param entries table[] objects with filename, previous_filename, status, patch
---@return PrwFile[]
function M.from_api_files(entries)
  local files = {}
  for _, e in ipairs(entries) do
    local f = new_file(e.filename)
    f.old_path = e.previous_filename or e.filename
    local status = e.status
    if status == "added" or status == "removed" or status == "renamed" then
      f.status = status == "removed" and "deleted" or status
    end
    if e.patch then
      local lines = vim.split(e.patch, "\n", { plain = true })
      f.hunks = M.parse_hunks(lines, f)
      f.patch = lines
    else
      -- The API omits the patch for binary files and for very large ones.
      f.binary = (e.changes or 0) == 0
      f.too_large = not f.binary
      f.additions, f.deletions = e.additions or 0, e.deletions or 0
    end
    files[#files + 1] = f
  end
  return files
end

return M
