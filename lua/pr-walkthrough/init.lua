--- pr-walkthrough: browse and review GitHub pull requests in Neovim, with an AI assistant.
local config = require("pr-walkthrough.config")
local util = require("pr-walkthrough.util")

local M = {}

local HIGHLIGHTS = {
  PrwAdd = { link = "DiffAdd" },
  PrwDelete = { link = "DiffDelete" },
  PrwAddText = { link = "Added" },
  PrwDeleteText = { link = "Removed" },
  PrwHunk = { link = "DiffText" },
  PrwFileHeader = { link = "CursorLine", bold = true },
  PrwLineNr = { link = "LineNr" },
  PrwInfo = { link = "Comment" },
  PrwComment = { link = "Comment" },
  PrwCommentAuthor = { link = "Special" },
  PrwPending = { link = "DiagnosticWarn" },
  PrwPendingBody = { link = "Comment" },
  PrwViewed = { link = "Comment" },
  PrwTitle = { link = "Title" },
  PrwSection = { link = "Title" },
  PrwRepo = { link = "Directory" },
  PrwNumber = { link = "Number" },
  PrwMeta = { link = "Comment" },
  PrwDraft = { link = "NonText" },
  PrwError = { link = "ErrorMsg" },
  PrwStatusA = { link = "Added" },
  PrwStatusD = { link = "Removed" },
  PrwStatusM = { link = "Changed" },
  PrwStatusR = { link = "Changed" },
}

local function set_highlights()
  for name, spec in pairs(HIGHLIGHTS) do
    local s = vim.deepcopy(spec)
    s.default = true
    if s.bold then
      -- A link cannot add attributes; resolve the link and add bold on top.
      local base = vim.api.nvim_get_hl(0, { name = s.link, link = false })
      s = vim.tbl_extend("force", base, { bold = true, default = true })
    end
    vim.api.nvim_set_hl(0, name, s)
  end
end

local did_setup = false

--- Configure the plugin. Calling it is optional; the defaults apply otherwise.
---@param opts table|nil
function M.setup(opts)
  config.setup(opts)
  require("pr-walkthrough.repos").reset()
  set_highlights()
  if not did_setup then
    did_setup = true
    vim.api.nvim_create_autocmd("ColorScheme", {
      group = vim.api.nvim_create_augroup("pr-walkthrough", { clear = true }),
      callback = set_highlights,
    })
  end
end

local function ensure_setup()
  if not did_setup then
    M.setup({})
  end
end

--- Open the pull request list.
function M.list()
  ensure_setup()
  require("pr-walkthrough.ui.list").open()
end

--- Open a pull request: "owner/name#12", a URL or a number in the current directory's repository.
---@param ref string
function M.open(ref)
  ensure_setup()
  local gh = require("pr-walkthrough.gh")
  local parsed = gh.parse_ref(ref)
  if not parsed then
    return util.error(("Not a pull request reference: %q (use owner/name#12, a URL or a number)"):format(ref or ""))
  end
  require("pr-walkthrough.ui.review").open(parsed.repo, parsed.number)
end

local SUBCOMMANDS = {
  list = function()
    M.list()
  end,
  open = function(args)
    M.open(args[1])
  end,
  ask = function(_, range)
    require("pr-walkthrough.ui.review").action("ask", range)
  end,
  explain = function(_, range)
    require("pr-walkthrough.ui.review").action("skill:explain", range)
  end,
  bugs = function(_, range)
    require("pr-walkthrough.ui.review").action("skill:bugs", range)
  end,
  files = function()
    require("pr-walkthrough.ui.review").action("skill:files")
  end,
  skill = function(args, range)
    if args[1] then
      require("pr-walkthrough.ui.review").action("skill:" .. args[1], range)
    else
      require("pr-walkthrough.ui.review").action("skill_picker", range)
    end
  end,
  chat = function()
    require("pr-walkthrough.ui.review").action("ai_chat")
  end,
  flush = function()
    require("pr-walkthrough.ui.review").action("ai_flush")
  end,
  comment = function(_, range)
    require("pr-walkthrough.ui.review").action("comment", range)
  end,
  reply = function()
    require("pr-walkthrough.ui.review").action("reply")
  end,
  resolve = function()
    require("pr-walkthrough.ui.review").action("resolve")
  end,
  review = function()
    require("pr-walkthrough.ui.review").action("review")
  end,
  merge = function()
    require("pr-walkthrough.ui.review").action("merge")
  end,
  checkout = function()
    require("pr-walkthrough.ui.review").checkout()
  end,
  refresh = function()
    local review = require("pr-walkthrough.ui.review")
    if review.current() then
      review.action("refresh")
    else
      require("pr-walkthrough.repos").reset()
      require("pr-walkthrough.ui.list").refresh()
    end
  end,
}

--- Entry point of the :PRWalkthrough command.
---@param cmd table nvim_create_user_command callback argument
function M.command(cmd)
  ensure_setup()
  local args = vim.deepcopy(cmd.fargs)
  local name = table.remove(args, 1) or "list"
  local fn = SUBCOMMANDS[name]
  if not fn then
    -- Allow ":PRWalkthrough owner/name#12" as a shortcut for open.
    if require("pr-walkthrough.gh").parse_ref(name) then
      return M.open(name)
    end
    return util.error("Unknown subcommand: " .. name)
  end
  local range = cmd.range > 0 and { cmd.line1, cmd.line2 } or nil
  fn(args, range)
end

---@param arg_lead string
---@param line string
---@return string[]
function M.complete(arg_lead, line)
  local words = vim.split(line, "%s+", { trimempty = true })
  local n = #words + (line:match("%s$") and 1 or 0)
  if n <= 2 then
    local names = vim.tbl_keys(SUBCOMMANDS)
    table.sort(names)
    return vim.tbl_filter(function(s)
      return s:find(arg_lead, 1, true) == 1
    end, names)
  end
  if words[2] == "skill" then
    local names = vim.tbl_keys(config.options.ai.skills)
    table.sort(names)
    return vim.tbl_filter(function(s)
      return s:find(arg_lead, 1, true) == 1
    end, names)
  end
  return {}
end

return M
