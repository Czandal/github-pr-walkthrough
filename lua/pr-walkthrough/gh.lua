--- Thin asynchronous wrapper around the GitHub CLI.
local config = require("pr-walkthrough.config")
local util = require("pr-walkthrough.util")
local diff = require("pr-walkthrough.diff")

local M = {}

local SEARCH_FIELDS = "number,title,repository,url,author,isDraft,updatedAt,labels"
local VIEW_FIELDS = table.concat({
  "id",
  "number",
  "title",
  "body",
  "url",
  "state",
  "isDraft",
  "author",
  "baseRefName",
  "headRefName",
  "baseRefOid",
  "headRefOid",
  "additions",
  "deletions",
  "changedFiles",
  "reviewDecision",
  "createdAt",
  "updatedAt",
  "labels",
  "reviews",
  "comments",
}, ",")

--- Reasons a pull request shows in the list, in display priority.
M.REASONS = {
  { key = "review_requested", flag = "--review-requested=@me", label = "Review requested" },
  { key = "assigned", flag = "--assignee=@me", label = "Assigned to you" },
  { key = "authored", flag = "--author=@me", label = "Created by you" },
}

---@param args string[]
---@param opts table|nil
---@param cb fun(res: PrwSystemResult)
function M.run(args, opts, cb)
  local cmd = { config.options.gh_cmd }
  vim.list_extend(cmd, args)
  opts = vim.tbl_extend("force", { env = { GH_PROMPT_DISABLED = "1", NO_COLOR = "1", GH_PAGER = "" } }, opts or {})
  util.system(cmd, opts, cb)
end

--- Run gh and decode its JSON output.
---@param args string[]
---@param cb fun(err: string|nil, data: any)
function M.json(args, cb)
  M.run(args, nil, function(res)
    if res.code ~= 0 then
      return cb(util.first_error_line(res.stderr ~= "" and res.stderr or res.stdout), nil)
    end
    local data, err = util.json_decode(res.stdout)
    if err then
      return cb("could not parse gh output: " .. err, nil)
    end
    cb(nil, data)
  end)
end

---@class PrwListItem
---@field repo string owner/name
---@field number integer
---@field title string
---@field url string
---@field author string
---@field draft boolean
---@field updated_at string
---@field labels string[]
---@field reasons table<string, boolean>
---@field reason string primary reason key

--- Merge search results of several queries into one list, one entry per pull request.
---@param results table<string, table[]> reason key -> gh search results
---@return PrwListItem[]
function M.merge_search(results)
  local by_url, items = {}, {}
  for _, reason in ipairs(M.REASONS) do
    for _, pr in ipairs(results[reason.key] or {}) do
      local item = by_url[pr.url]
      if not item then
        local labels = {}
        for _, l in ipairs(pr.labels or {}) do
          labels[#labels + 1] = l.name
        end
        item = {
          repo = pr.repository and pr.repository.nameWithOwner or "",
          number = pr.number,
          title = pr.title or "",
          url = pr.url,
          author = pr.author and pr.author.login or "",
          draft = pr.isDraft == true,
          updated_at = pr.updatedAt or "",
          labels = labels,
          reasons = {},
          reason = reason.key,
        }
        by_url[pr.url] = item
        items[#items + 1] = item
      end
      item.reasons[reason.key] = true
    end
  end
  local rank = {}
  for i, r in ipairs(M.REASONS) do
    rank[r.key] = i
  end
  table.sort(items, function(a, b)
    if a.reason ~= b.reason then
      return rank[a.reason] < rank[b.reason]
    end
    return a.updated_at > b.updated_at
  end)
  return items
end

--- Open pull requests the user created, is assigned to or is asked to review.
---@param cb fun(err: string|nil, items: PrwListItem[]|nil, partial_errors: string[]|nil)
function M.list_prs(cb)
  local pending, results, errors = #M.REASONS, {}, {}
  for _, reason in ipairs(M.REASONS) do
    M.json({
      "search",
      "prs",
      reason.flag,
      "--state=open",
      "--limit=" .. tostring(config.options.list_limit),
      "--json",
      SEARCH_FIELDS,
    }, function(err, data)
      if err then
        errors[#errors + 1] = reason.label .. ": " .. err
      else
        results[reason.key] = data or {}
      end
      pending = pending - 1
      if pending == 0 then
        if #errors == #M.REASONS then
          return cb(errors[1], nil, errors)
        end
        cb(nil, M.merge_search(results), #errors > 0 and errors or nil)
      end
    end)
  end
end

--- Parse "owner/name#12", a pull request URL, or a bare number.
---@param ref string
---@return {repo: string|nil, number: integer}|nil
function M.parse_ref(ref)
  ref = vim.trim(ref or "")
  local owner, name, num = ref:match("^https?://[^/]+/([^/]+)/([^/]+)/pull/(%d+)")
  if owner then
    return { repo = owner .. "/" .. name, number = tonumber(num) }
  end
  local repo, n = ref:match("^([%w%._%-]+/[%w%._%-]+)#(%d+)$")
  if repo then
    return { repo = repo, number = tonumber(n) }
  end
  n = ref:match("^#?(%d+)$")
  if n then
    return { repo = nil, number = tonumber(n) }
  end
  return nil
end

--- Repository "owner/name" from a pull request URL.
---@param url string
---@return string|nil
function M.repo_from_url(url)
  local owner, name = (url or ""):match("^https?://[^/]+/([^/]+)/([^/]+)/pull/")
  return owner and (owner .. "/" .. name) or nil
end

local function repo_args(repo)
  return repo and { "-R", repo } or {}
end

--- Pull request metadata. Without repo, gh resolves the number in the current directory's repository.
---@param repo string|nil
---@param number integer
---@param cb fun(err: string|nil, data: table|nil)
function M.view(repo, number, cb)
  local args = { "pr", "view", tostring(number) }
  vim.list_extend(args, repo_args(repo))
  vim.list_extend(args, { "--json", VIEW_FIELDS })
  M.json(args, cb)
end

--- Parsed diff of a pull request. Falls back to the files API when GitHub refuses a full diff.
---@param repo string
---@param number integer
---@param cb fun(err: string|nil, files: PrwFile[]|nil, raw: string|nil)
function M.diff(repo, number, cb)
  M.run({ "pr", "diff", tostring(number), "-R", repo, "--color=never" }, nil, function(res)
    if res.code == 0 then
      return cb(nil, diff.parse(res.stdout), res.stdout)
    end
    local first_err = util.first_error_line(res.stderr)
    M.api_lines(("repos/%s/pulls/%d/files?per_page=100"):format(repo, number), function(err, entries)
      if err then
        return cb(first_err, nil, nil)
      end
      local files = diff.from_api_files(entries or {})
      local raw = {}
      for _, f in ipairs(files) do
        raw[#raw + 1] = ("diff --git a/%s b/%s"):format(f.old_path, f.path)
        vim.list_extend(raw, f.patch)
      end
      cb(nil, files, table.concat(raw, "\n"))
    end)
  end)
end

--- Decode one JSON value per output line, skipping lines that are not objects.
---@param stdout string
---@return table[]
local function decode_lines(stdout)
  local items = {}
  for line in stdout:gmatch("[^\n]+") do
    local item = util.json_decode(line)
    if type(item) == "table" then
      items[#items + 1] = item
    end
  end
  return items
end

--- GET a paginated list endpoint; every array element is decoded.
---@param endpoint string
---@param cb fun(err: string|nil, items: table[]|nil)
function M.api_lines(endpoint, cb)
  M.run({ "api", "--paginate", endpoint, "--jq", ".[]" }, nil, function(res)
    if res.code ~= 0 then
      return cb(util.first_error_line(res.stderr), nil)
    end
    cb(nil, decode_lines(res.stdout))
  end)
end

--- Inline review comments of a pull request.
---@param repo string
---@param number integer
---@param cb fun(err: string|nil, comments: table[]|nil)
function M.review_comments(repo, number, cb)
  M.api_lines(("repos/%s/pulls/%d/comments?per_page=100"):format(repo, number), cb)
end

M.REVIEW_EVENTS = {
  approve = { flag = "--approve", api = "APPROVE", label = "Approve", body_required = false },
  comment = { flag = "--comment", api = "COMMENT", label = "Comment", body_required = true },
  request_changes = {
    flag = "--request-changes",
    api = "REQUEST_CHANGES",
    label = "Request changes",
    body_required = true,
  },
}

--- Submit a review.
---@param repo string
---@param number integer
---@param event "approve"|"comment"|"request_changes"
---@param body string
---@param cb fun(err: string|nil)
function M.review(repo, number, event, body, cb)
  local ev = M.REVIEW_EVENTS[event]
  if not ev then
    return cb("unknown review event " .. tostring(event))
  end
  if ev.body_required and vim.trim(body) == "" then
    return cb(ev.label .. " needs a message")
  end
  local args = { "pr", "review", tostring(number), "-R", repo, ev.flag }
  local opts = nil
  if vim.trim(body) ~= "" then
    vim.list_extend(args, { "--body-file", "-" })
    opts = { stdin = body }
  end
  M.run(args, opts, function(res)
    cb(res.code ~= 0 and util.first_error_line(res.stderr) or nil)
  end)
end

M.MERGE_METHODS = {
  merge = { flag = "--merge", label = "Merge commit" },
  squash = { flag = "--squash", label = "Squash and merge" },
  rebase = { flag = "--rebase", label = "Rebase and merge" },
}

--- Merge a pull request.
---@param repo string
---@param number integer
---@param method "merge"|"squash"|"rebase"
---@param opts {delete_branch: boolean, head_sha: string|nil}
---@param cb fun(err: string|nil)
function M.merge(repo, number, method, opts, cb)
  local m = M.MERGE_METHODS[method]
  if not m then
    return cb("unknown merge method " .. tostring(method))
  end
  local args = { "pr", "merge", tostring(number), "-R", repo, m.flag }
  if opts.delete_branch then
    args[#args + 1] = "--delete-branch"
  end
  -- Refuse to merge when new commits arrived after the diff was loaded.
  if opts.head_sha and opts.head_sha ~= "" then
    vim.list_extend(args, { "--match-head-commit", opts.head_sha })
  end
  M.run(args, nil, function(res)
    cb(res.code ~= 0 and util.first_error_line(res.stderr ~= "" and res.stderr or res.stdout) or nil)
  end)
end

---@class PrwCommentTarget
---@field path string
---@field line integer
---@field side "LEFT"|"RIGHT"
---@field start_line integer|nil
---@field start_side "LEFT"|"RIGHT"|nil

--- Post a single inline comment on the pull request diff.
---@param repo string
---@param number integer
---@param commit_id string head commit of the pull request
---@param target PrwCommentTarget
---@param body string
---@param cb fun(err: string|nil, comment: table|nil)
function M.add_comment(repo, number, commit_id, target, body, cb)
  if vim.trim(body) == "" then
    return cb("comment is empty", nil)
  end
  local payload = M.comment_fields(target, body)
  payload.commit_id = commit_id
  M.post_json(("repos/%s/pulls/%d/comments"):format(repo, number), payload, cb)
end

--- Fields of an inline comment as the pull request comment and review APIs take them.
---@param target PrwCommentTarget
---@param body string
---@return table
function M.comment_fields(target, body)
  local fields = { body = body, path = target.path, line = target.line, side = target.side }
  if target.start_line and (target.start_line ~= target.line or target.start_side ~= target.side) then
    fields.start_line = target.start_line
    fields.start_side = target.start_side
  end
  return fields
end

--- Readable reason of a failed API call: GitHub's message plus the details of a 422 ("errors").
---@param res PrwSystemResult
---@return string
function M.api_error(res)
  local data = util.json_decode(res.stdout)
  if type(data) ~= "table" or type(data.message) ~= "string" then
    -- GraphQL answers have no top-level message, only "errors".
    local first = type(data) == "table" and type(data.errors) == "table" and data.errors[1]
    if type(first) == "string" and first ~= "" then
      return first
    elseif type(first) == "table" and type(first.message) == "string" then
      return first.message
    end
    return util.first_error_line(res.stderr) or "request failed"
  end
  local details = {}
  for _, e in ipairs(type(data.errors) == "table" and data.errors or {}) do
    local text = type(e) == "string" and e
      or type(e) == "table" and (e.message or (e.code and table.concat({ e.field or "", tostring(e.code) }, " ")))
    if type(text) == "string" and text ~= "" and #details < 5 then
      details[#details + 1] = text
    end
  end
  if #details == 0 then
    return data.message
  end
  return ("%s: %s"):format(data.message, table.concat(details, "; "))
end

--- POST a JSON payload to an API endpoint and decode the answer.
---@param endpoint string
---@param payload table
---@param cb fun(err: string|nil, data: table|nil)
function M.post_json(endpoint, payload, cb)
  M.run({ "api", "--method", "POST", endpoint, "--input", "-" }, { stdin = vim.json.encode(payload) }, function(res)
    if res.code ~= 0 then
      return cb(M.api_error(res), nil)
    end
    cb(nil, util.json_decode(res.stdout))
  end)
end

---@class PrwReviewComment: PrwCommentTarget
---@field body string

--- Submit a review together with inline comments, in one request (one notification for the author).
---@param repo string
---@param number integer
---@param commit_id string commit the comments' line numbers refer to
---@param event "approve"|"comment"|"request_changes"
---@param body string
---@param comments PrwReviewComment[]
---@param cb fun(err: string|nil, review: table|nil)
function M.submit_review(repo, number, commit_id, event, body, comments, cb)
  local ev = M.REVIEW_EVENTS[event]
  if not ev then
    return cb("unknown review event " .. tostring(event), nil)
  end
  body = vim.trim(body or "")
  -- Inline comments are enough content for a "Comment" review; requesting changes always needs a message.
  if body == "" and (event == "request_changes" or (event == "comment" and #comments == 0)) then
    return cb(ev.label .. " needs a message", nil)
  end
  local list = {}
  for _, c in ipairs(comments) do
    if vim.trim(c.body or "") == "" then
      return cb("a pending comment is empty", nil)
    end
    list[#list + 1] = M.comment_fields(c, c.body)
  end
  local payload = { commit_id = commit_id, event = ev.api }
  if body ~= "" then
    payload.body = body
  end
  if #list > 0 then
    payload.comments = list
  end
  M.post_json(("repos/%s/pulls/%d/reviews"):format(repo, number), payload, cb)
end

--- Reply to a review comment thread. GitHub only accepts the id of the thread's first comment.
---@param repo string
---@param number integer
---@param comment_id integer id of the thread's first comment
---@param body string
---@param cb fun(err: string|nil, comment: table|nil)
function M.reply(repo, number, comment_id, body, cb)
  if vim.trim(body) == "" then
    return cb("reply is empty", nil)
  end
  if type(comment_id) ~= "number" or comment_id < 1 or comment_id % 1 ~= 0 then
    return cb("invalid comment id " .. tostring(comment_id), nil)
  end
  M.post_json(("repos/%s/pulls/%d/comments/%d/replies"):format(repo, number, comment_id), { body = body }, cb)
end

local THREADS_QUERY = [[
query($owner: String!, $name: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $endCursor) {
        nodes {
          id
          isResolved
          viewerCanResolve
          viewerCanUnresolve
          viewerCanReply
          comments(first: 1) { nodes { fullDatabaseId } }
        }
        pageInfo { hasNextPage endCursor }
      }
    }
  }
}]]

local THREADS_JQ = ".data.repository.pullRequest.reviewThreads.nodes[] | "
  .. "{id, isResolved, viewerCanResolve, viewerCanUnresolve, viewerCanReply, "
  .. "root: (.comments.nodes[0].fullDatabaseId // empty | tonumber)}"

---@class PrwThreadState
---@field id string GraphQL node id of the review thread
---@field resolved boolean
---@field can_resolve boolean GitHub sets this only while the thread is unresolved
---@field can_unresolve boolean GitHub sets this only while the thread is resolved
---@field can_reply boolean

--- Thread state from a GraphQL PullRequestReviewThread object.
---@param t table
---@return PrwThreadState
local function thread_state(t)
  return {
    id = t.id,
    resolved = t.isResolved == true,
    can_resolve = t.viewerCanResolve == true,
    can_unresolve = t.viewerCanUnresolve == true,
    can_reply = t.viewerCanReply == true,
  }
end

--- Review thread states, keyed by the REST id of each thread's first comment.
---@param repo string owner/name
---@param number integer
---@param cb fun(err: string|nil, threads: table<integer, PrwThreadState>|nil)
function M.review_threads(repo, number, cb)
  local owner, name = repo:match("^([^/]+)/([^/]+)$")
  if not owner then
    return cb("invalid repository " .. tostring(repo), nil)
  end
  M.run(
    {
      "api",
      "graphql",
      "--paginate",
      "-f",
      "query=" .. THREADS_QUERY,
      "-f",
      "owner=" .. owner,
      "-f",
      "name=" .. name,
      "-F",
      "number=" .. tostring(number),
      "--jq",
      THREADS_JQ,
    },
    nil,
    function(res)
      if res.code ~= 0 then
        return cb(M.api_error(res), nil)
      end
      local threads = {}
      for _, t in ipairs(decode_lines(res.stdout)) do
        if type(t.root) == "number" and type(t.id) == "string" then
          threads[t.root] = thread_state(t)
        end
      end
      cb(nil, threads)
    end
  )
end

--- Resolve or unresolve a review thread.
---@param thread_id string GraphQL node id
---@param resolved boolean true resolves, false unresolves
---@param cb fun(err: string|nil, state: PrwThreadState|nil) the state GitHub reports afterwards,
--- including the permissions, which change with the resolved state
function M.set_thread_resolved(thread_id, resolved, cb)
  if type(thread_id) ~= "string" or thread_id == "" then
    return cb("missing review thread id", nil)
  end
  local field = resolved and "resolveReviewThread" or "unresolveReviewThread"
  local query = (
    "mutation($id: ID!) { %s(input: {threadId: $id}) "
    .. "{ thread { id isResolved viewerCanResolve viewerCanUnresolve viewerCanReply } } }"
  ):format(field)
  M.run({ "api", "graphql", "-f", "query=" .. query, "-f", "id=" .. thread_id }, nil, function(res)
    if res.code ~= 0 then
      return cb(M.api_error(res), nil)
    end
    local data = util.json_decode(res.stdout)
    local thread = type(data) == "table"
      and type(data.data) == "table"
      and type(data.data[field]) == "table"
      and data.data[field].thread
    if type(thread) ~= "table" or type(thread.id) ~= "string" or type(thread.isResolved) ~= "boolean" then
      return cb("unexpected response from GitHub", nil)
    end
    cb(nil, thread_state(thread))
  end)
end

local VIEWED_QUERY = [[
query($id: ID!, $endCursor: String) {
  node(id: $id) {
    ... on PullRequest {
      files(first: 100, after: $endCursor) {
        nodes { path viewerViewedState }
        pageInfo { hasNextPage endCursor }
      }
    }
  }
}]]

local VIEWED_MUTATION = [[
mutation($id: ID!, $path: String!) {
  %s(input: {pullRequestId: $id, path: $path}) { clientMutationId }
}]]

--- Files the authenticated user marked as viewed on GitHub. A file that changed since it was
--- marked (DISMISSED) is not viewed, as on GitHub.
---@param pr_id string node id of the pull request (the `id` field of gh pr view)
---@param cb fun(err: string|nil, viewed: table<string, boolean>|nil)
function M.viewed_files(pr_id, cb)
  if type(pr_id) ~= "string" or pr_id == "" then
    return cb("pull request id is missing", nil)
  end
  M.run(
    {
      "api",
      "graphql",
      "--paginate",
      "-f",
      "query=" .. VIEWED_QUERY,
      "-f",
      "id=" .. pr_id,
      "--jq",
      ".data.node.files.nodes[]",
    },
    nil,
    function(res)
      if res.code ~= 0 then
        return cb(util.first_error_line(res.stderr ~= "" and res.stderr or res.stdout), nil)
      end
      local viewed = {}
      for line in res.stdout:gmatch("[^\n]+") do
        local node = util.json_decode(line)
        if type(node) == "table" and type(node.path) == "string" and node.viewerViewedState == "VIEWED" then
          viewed[node.path] = true
        end
      end
      cb(nil, viewed)
    end
  )
end

--- Mark a file of a pull request as viewed, or not viewed, for the authenticated user.
---@param pr_id string node id of the pull request
---@param path string
---@param viewed boolean
---@param cb fun(err: string|nil)
function M.set_viewed(pr_id, path, viewed, cb)
  if type(pr_id) ~= "string" or pr_id == "" then
    return cb("pull request id is missing")
  end
  M.run(
    {
      "api",
      "graphql",
      "-f",
      "query=" .. VIEWED_MUTATION:format(viewed and "markFileAsViewed" or "unmarkFileAsViewed"),
      "-f",
      "id=" .. pr_id,
      "-f",
      "path=" .. path,
    },
    nil,
    function(res)
      cb(res.code ~= 0 and util.first_error_line(res.stderr ~= "" and res.stderr or res.stdout) or nil)
    end
  )
end

--- Merge base of the pull request, which GitHub diffs the head against.
---@param repo string
---@param base string
---@param head string
---@param cb fun(err: string|nil, sha: string|nil)
function M.merge_base(repo, base, head, cb)
  M.run(
    { "api", ("repos/%s/compare/%s...%s"):format(repo, base, head), "--jq", ".merge_base_commit.sha" },
    nil,
    function(res)
      local sha = vim.trim(res.stdout)
      if res.code ~= 0 or not sha:match("^%x+$") then
        return cb(util.first_error_line(res.stderr), nil)
      end
      cb(nil, sha)
    end
  )
end

--- Raw content of a file at a commit.
---@param repo string
---@param ref string commit sha
---@param path string
---@param cb fun(err: string|nil, content: string|nil)
function M.file_content(repo, ref, path, cb)
  M.run(
    {
      "api",
      "-H",
      "Accept: application/vnd.github.raw",
      ("repos/%s/contents/%s?ref=%s"):format(repo, util.url_path(path), ref),
    },
    nil,
    function(res)
      if res.code ~= 0 then
        return cb(util.first_error_line(res.stderr), nil)
      end
      cb(nil, res.stdout)
    end
  )
end

--- Check out the pull request in a local clone.
---@param repo string
---@param number integer
---@param cwd string
---@param cb fun(err: string|nil)
function M.checkout(repo, number, cwd, cb)
  M.run({ "pr", "checkout", tostring(number), "-R", repo }, { cwd = cwd }, function(res)
    cb(res.code ~= 0 and util.first_error_line(res.stderr) or nil)
  end)
end

return M
