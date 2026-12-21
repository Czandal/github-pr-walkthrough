--- Find local clones of GitHub repositories.
local config = require("pr-walkthrough.config")
local util = require("pr-walkthrough.util")

local M = {}

-- Upper bound on directories visited per scan, so a huge root cannot stall the editor.
local MAX_VISITS = 5000

local SKIP = { node_modules = true, vendor = true, target = true, dist = true, build = true }

---@type table<string, string>|nil lowercased "owner/name" -> absolute path
local index = nil

--- "owner/name" (lowercased) from a remote URL, or nil.
---@param url string
---@return string|nil
function M.slug_from_url(url)
  url = vim.trim(url or ""):gsub("/+$", ""):gsub("%.git$", "")
  local owner, name = url:match("[:/]([^/:]+)/([^/:]+)$")
  if not owner then
    return nil
  end
  return (owner .. "/" .. name):lower()
end

--- Directory holding the git config of a working tree (handles worktrees and submodules).
---@param dir string
---@return string|nil
local function git_common_dir(dir)
  local dotgit = dir .. "/.git"
  local stat = vim.uv.fs_stat(dotgit)
  if not stat then
    return nil
  end
  if stat.type == "directory" then
    return dotgit
  end
  local content = util.read_file(dotgit) or ""
  local gitdir = content:match("gitdir:%s*([^\r\n]+)")
  if not gitdir then
    return nil
  end
  if not gitdir:match("^/") then
    gitdir = vim.fs.normalize(dir .. "/" .. gitdir)
  end
  local common = util.read_file(gitdir .. "/commondir")
  if common then
    common = vim.trim(common)
    return common:match("^/") and common or vim.fs.normalize(gitdir .. "/" .. common)
  end
  return gitdir
end

--- Remote URLs configured for the repository at dir.
---@param dir string
---@return string[]
function M.remote_urls(dir)
  local common = git_common_dir(dir)
  if not common then
    return {}
  end
  local text = util.read_file(common .. "/config") or ""
  local urls, in_remote = {}, false
  for line in text:gmatch("[^\r\n]+") do
    local section = line:match("^%s*%[(.-)%]")
    if section then
      in_remote = section:match('^remote%s+"') ~= nil
    elseif in_remote then
      local url = line:match("^%s*url%s*=%s*(.-)%s*$")
      if url then
        urls[#urls + 1] = url
      end
    end
  end
  return urls
end

---@param dir string
---@param depth integer
---@param out table<string, string>
---@param budget {n: integer}
local function scan(dir, depth, out, budget)
  if budget.n <= 0 then
    return
  end
  budget.n = budget.n - 1
  if vim.uv.fs_stat(dir .. "/.git") then
    for _, url in ipairs(M.remote_urls(dir)) do
      local slug = M.slug_from_url(url)
      if slug and not out[slug] then
        out[slug] = dir
      end
    end
    return
  end
  if depth <= 0 then
    return
  end
  local handle = vim.uv.fs_scandir(dir)
  if not handle then
    return
  end
  while true do
    local name, kind = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if (kind == "directory" or kind == "link") and name:sub(1, 1) ~= "." and not SKIP[name] then
      scan(dir .. "/" .. name, depth - 1, out, budget)
    end
  end
end

--- Rebuild the index of local clones.
---@return table<string, string>
function M.refresh()
  local out = {}
  local budget = { n = MAX_VISITS }
  for _, root in ipairs(config.options.repos.roots or {}) do
    local path = vim.fs.normalize(root)
    if vim.fn.isdirectory(path) == 1 then
      scan(path, config.options.repos.depth, out, budget)
    end
  end
  index = out
  return out
end

--- Local clone of "owner/name", or nil. Explicit mappings win over the scan, the scan over the cwd.
---@param repo string
---@return string|nil
function M.find(repo)
  if not repo or repo == "" then
    return nil
  end
  local want = repo:lower()
  for name, path in pairs(config.options.repos.map or {}) do
    if name:lower() == want then
      local p = vim.fs.normalize(path)
      if vim.fn.isdirectory(p) == 1 then
        return p
      end
      util.warn(("repos.map[%q] points to a missing directory: %s"):format(name, p))
    end
  end
  if index == nil then
    M.refresh()
  end
  local found = index and index[want]
  if found and vim.fn.isdirectory(found) == 1 then
    return found
  end
  -- The repository Neovim was started in.
  local root = vim.fs.root(vim.fn.getcwd(), ".git")
  if root then
    for _, url in ipairs(M.remote_urls(root)) do
      if M.slug_from_url(url) == want then
        return root
      end
    end
  end
  return nil
end

--- Forget the scan so the next lookup rescans the roots.
function M.reset()
  index = nil
end

return M
