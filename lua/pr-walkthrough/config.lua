---@mod pr-walkthrough.config Configuration

local M = {}

local SYSTEM_PROMPT = table.concat({
  "You are a senior software engineer helping a reviewer understand a GitHub pull request from inside Neovim.",
  "Answer in concise GitHub-flavoured markdown. Quote file paths and line numbers so the reviewer can find them.",
  "The pull request diff is the source of truth for what changed. The working directory may be a local clone",
  "of the repository; it can be on another commit than the pull request, so use it for surrounding context only.",
  "Never modify files.",
}, " ")

---@class PrwSkill
---@field desc string           shown in the skill picker
---@field scope "selection"|"pr" "selection" uses the visual selection (or the hunk under the cursor)
---@field prompt string         instruction sent to the AI

---@type table<string, PrwSkill>
local SKILLS = {
  explain = {
    desc = "Explain this part of the change",
    scope = "selection",
    prompt = "Explain what this part of the change does and why it was likely made. "
      .. "Describe how it fits into the surrounding code (read the local repository if that helps). "
      .. "Keep it short: a summary sentence, then the details that matter to a reviewer.",
  },
  bugs = {
    desc = "Look for bugs in this part of the change",
    scope = "selection",
    prompt = "Review this part of the change for bugs: logic errors, unhandled edge cases, error handling, "
      .. "concurrency, security and performance regressions. For each finding give the line, the problem, "
      .. "a concrete input or state that triggers it and a suggested fix. "
      .. "If you find nothing worth raising, say so in one sentence instead of inventing issues.",
  },
  files = {
    desc = "Briefly explain what every changed file does",
    scope = "pr",
    prompt = "Give a two-sentence overview of this pull request. Then, for every changed file, write one or two "
      .. "sentences: what the file is for and what this pull request changes in it. "
      .. "Use a markdown list with the file path in backticks, grouped by area.",
  },
}

M.defaults = {
  -- Executable used for every GitHub call.
  gh_cmd = "gh",
  -- Maximum number of pull requests fetched per search (authored, assigned, review requested).
  list_limit = 50,
  repos = {
    -- Explicit mapping from "owner/name" to a local clone, e.g. { ["me/app"] = "~/code/app" }.
    map = {},
    -- Directories searched for local clones; missing ones are skipped.
    roots = { "~/code", "~/src", "~/projects", "~/dev", "~/git", "~/repos", "~/work" },
    -- How deep below each root to look for git repositories.
    depth = 2,
  },
  ui = {
    files_width = 40,
    chat_width = 70,
    -- Border used by floating windows (review/comment editor, help, overview).
    border = "rounded",
    -- Show existing review comments as virtual lines below the commented line.
    show_comments = true,
    -- Highlight code in the diff with Tree-sitter when a parser for the file type is installed.
    syntax = true,
  },
  review = {
    -- "pending": comments are kept as drafts (shown as pending in the diff) and sent together with the
    -- review you submit with R, so the author gets one notification, like "Start a review" on GitHub.
    -- "single": every comment is posted right away on its own, like "Add single comment".
    comment_mode = "pending",
  },
  ai = {
    -- "claude" is the only provider for now.
    provider = "claude",
    cmd = "claude",
    -- Model alias or full name passed to --model; false uses the Claude Code default.
    model = "sonnet",
    -- Appended to Claude Code's system prompt (persona). Set to "" to disable.
    system_prompt = SYSTEM_PROMPT,
    -- Tools the assistant may use without asking. Prompts cannot be answered from Neovim,
    -- so anything not listed here that needs permission is denied. Pull request text is untrusted
    -- input to the model: only allow tools that cannot write files or run code (git log/show/diff
    -- can write files through --output, so Bash rules are not allowed by default).
    allowed_tools = { "Read", "Grep", "Glob" },
    -- Denied even if your own ~/.claude settings allow them (deny rules win over allow rules).
    disallowed_tools = { "Edit", "Write", "NotebookEdit", "Bash", "WebFetch", "WebSearch" },
    -- "dontAsk" denies every tool that is not pre-approved instead of waiting for a prompt.
    -- false leaves the mode from your Claude Code settings.
    permission_mode = "dontAsk",
    -- Load project-level Claude Code settings (.claude/settings.json hooks, .mcp.json) of the clone.
    -- Off by default: after checking out a pull request those files come from its author.
    trust_project = false,
    -- A single answer is stopped after this long.
    timeout_ms = 10 * 60 * 1000,
    -- Extra arguments appended to every call, e.g. { "--effort", "low" } or { "--agent", "reviewer" }.
    extra_args = {},
    -- The diff is sent inline in the first message of a session up to this many characters.
    -- Larger diffs are written to a file the assistant reads on demand.
    max_inline_diff_chars = 120000,
    -- Stream text as it is generated (uses --include-partial-messages).
    stream = true,
    -- Keep sessions and chat transcripts across Neovim restarts.
    persist = true,
    -- Predefined prompts; add your own or set one to false to remove it.
    skills = SKILLS,
  },
  -- Set any key to false to disable it.
  keymaps = {
    list = {
      open = "<CR>",
      browser = "gx",
      refresh = "r",
      close = "q",
      help = "?",
    },
    pr = {
      jump = "<CR>", -- files panel: jump to the file in the diff
      next_file = "]f",
      prev_file = "[f",
      next_hunk = "]c",
      prev_hunk = "[c",
      toggle_viewed = "x",
      open_local = "gf",
      side_by_side = "gd",
      comment = "c",
      reply = "C", -- reply to the review thread on the line
      resolve = "gr", -- resolve or unresolve the review thread on the line
      review = "R",
      merge = "M",
      overview = "o",
      browser = "gx",
      refresh = "r",
      close = "q",
      help = "?",
      ai_ask = "<leader>aa",
      ai_explain = "<leader>ae",
      ai_bugs = "<leader>ab",
      ai_files = "<leader>af",
      ai_skill = "<leader>as",
      ai_chat = "<leader>ac",
      ai_flush = "<leader>ax",
    },
    chat = {
      ask = "i",
      cancel = "<C-c>",
      flush = "X",
      close = "q",
    },
    input = {
      submit = "<C-s>",
      submit_normal = "<CR>",
      cancel = "q",
    },
  },
}

---@type table
M.options = vim.deepcopy(M.defaults)

local function check(path, value, expected)
  if value ~= nil and type(value) ~= expected then
    error(("pr-walkthrough: option %s must be a %s, got %s"):format(path, expected, type(value)), 0)
  end
end

local function validate(opts)
  check("gh_cmd", opts.gh_cmd, "string")
  check("list_limit", opts.list_limit, "number")
  check("repos.map", opts.repos.map, "table")
  check("repos.roots", opts.repos.roots, "table")
  check("repos.depth", opts.repos.depth, "number")
  if opts.review.comment_mode ~= "pending" and opts.review.comment_mode ~= "single" then
    error(
      ("pr-walkthrough: review.comment_mode must be 'pending' or 'single', got %q"):format(
        tostring(opts.review.comment_mode)
      ),
      0
    )
  end
  check("ai.cmd", opts.ai.cmd, "string")
  if opts.ai.model ~= false then
    check("ai.model", opts.ai.model, "string")
  end
  check("ai.system_prompt", opts.ai.system_prompt, "string")
  check("ai.allowed_tools", opts.ai.allowed_tools, "table")
  check("ai.disallowed_tools", opts.ai.disallowed_tools, "table")
  check("ai.extra_args", opts.ai.extra_args, "table")
  check("ai.max_inline_diff_chars", opts.ai.max_inline_diff_chars, "number")
  check("ai.timeout_ms", opts.ai.timeout_ms, "number")
  check("ai.trust_project", opts.ai.trust_project, "boolean")
  if opts.ai.permission_mode ~= false then
    check("ai.permission_mode", opts.ai.permission_mode, "string")
  end
  if opts.ai.provider ~= "claude" then
    error(("pr-walkthrough: unknown ai.provider %q (supported: claude)"):format(tostring(opts.ai.provider)), 0)
  end
  for name, skill in pairs(opts.ai.skills) do
    if skill == false then
      opts.ai.skills[name] = nil
    elseif type(skill) ~= "table" or type(skill.prompt) ~= "string" then
      error(("pr-walkthrough: ai.skills.%s needs a prompt string"):format(name), 0)
    else
      skill.scope = skill.scope or "selection"
      skill.desc = skill.desc or name
      if skill.scope ~= "selection" and skill.scope ~= "pr" then
        error(("pr-walkthrough: ai.skills.%s.scope must be 'selection' or 'pr'"):format(name), 0)
      end
    end
  end
  if opts.list_limit < 1 then
    error("pr-walkthrough: list_limit must be at least 1", 0)
  end
end

--- Merge user options over the defaults. List-like tables (roots, tools, args) are replaced, not merged.
---@param user table|nil
function M.setup(user)
  local opts = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), user or {})
  -- tbl_deep_extend merges lists index by index; a user list must replace the default one.
  for _, path in ipairs({
    { "repos", "roots" },
    { "ai", "allowed_tools" },
    { "ai", "disallowed_tools" },
    { "ai", "extra_args" },
  }) do
    local u = user and user[path[1]] and user[path[1]][path[2]]
    if u ~= nil then
      opts[path[1]][path[2]] = vim.deepcopy(u)
    end
  end
  validate(opts)
  M.options = opts
  return opts
end

return M
