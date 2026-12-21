-- End-to-end flows against the fake gh and claude executables in tests/bin.
local util = require("pr-walkthrough.util")
local config = require("pr-walkthrough.config")
local prw = require("pr-walkthrough")
local review = require("pr-walkthrough.ui.review")
local ai = require("pr-walkthrough.ai")
local drafts = require("pr-walkthrough.drafts")

local log_path = vim.env.PRW_TEST_LOG

local function calls(prefix)
  local out = {}
  for line in (util.read_file(log_path) or ""):gmatch("[^\n]+") do
    out[#out + 1] = line
  end
  local filtered = {}
  for i, line in ipairs(out) do
    if line:sub(1, #prefix) == prefix then
      local stdin = out[i + 1] and out[i + 1]:match("^STDIN\t(.*)$")
      filtered[#filtered + 1] = { args = vim.split(line, "\t"), stdin = stdin and stdin:gsub("\r", "\n") }
    end
  end
  return filtered
end

local function reset_log()
  util.write_file(log_path, "")
end

local function buf_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function has(list, value)
  return vim.tbl_contains(list, value)
end

--- Paginated GraphQL queries whose arguments include `marker`: "owner=octo" for review threads,
--- "id=PR_node1" for the viewed state of files.
local function graphql_queries(marker)
  return vim.tbl_filter(function(c)
    return has(c.args, marker)
  end, calls("gh\tapi\tgraphql\t--paginate"))
end

local function find_row(lines, text)
  for i, l in ipairs(lines) do
    if l == text then
      return i
    end
  end
end

--- Type text into the floating editor that is focused and submit it with <C-s>.
local function submit_float(text)
  local buf = vim.api.nvim_get_current_buf()
  truthy(vim.api.nvim_win_get_config(0).relative ~= "", "no floating editor is focused")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n"))
  vim.cmd.stopinsert()
  local map = vim.fn.maparg("<C-S>", "n", false, true)
  truthy(map.callback, "submit mapping missing")
  map.callback()
end

local function close_all_tabs()
  pcall(vim.cmd, "silent! only")
  pcall(vim.cmd, "silent! tabonly")
  vim.cmd("enew")
end

local function open_pr()
  reset_log()
  local v = review.open("octo/app", 12)
  wait_for(function()
    return v.pr ~= nil
  end, "pull request load")
  return v
end

prw.setup({ repos = { roots = {} } })

--- Post every comment right away, as before pending reviews.
local function single_mode()
  config.setup({ repos = { roots = {} }, review = { comment_mode = "single" } })
end

local function default_mode()
  config.setup({ repos = { roots = {} } })
end

describe("pull request list", function()
  it("shows open pull requests grouped by reason", function()
    reset_log()
    prw.list()
    local buf = vim.api.nvim_get_current_buf()
    wait_for(function()
      return has(buf_lines(buf), "Review requested (1)")
    end, "list render")
    local lines = buf_lines(buf)
    truthy(has(lines, "Assigned to you (1)"))
    truthy(has(lines, "Created by you (2)"))
    eq(3, #calls("gh\tsearch\tprs"))
    -- The cursor starts on the first pull request.
    truthy(vim.api.nvim_get_current_line():find("#12", 1, true))
    close_all_tabs()
  end)
end)

describe("pull request view", function()
  it("renders the files panel and the diff with review comments", function()
    local v = open_pr()
    local diff_lines = buf_lines(v.diff_buf)
    eq("M src/app.lua", diff_lines[1])
    truthy(has(diff_lines, "A docs/new file.md"))
    local files = table.concat(buf_lines(v.files_buf), "\n")
    truthy(files:find("octo/app#12", 1, true))
    truthy(files:find("Add step to run", 1, true))
    truthy(files:find("Files (5)", 1, true))
    truthy(files:find("local: not found", 1, true))
    local marks = vim.api.nvim_buf_get_extmarks(v.diff_buf, -1, 0, -1, { details = true })
    local comment_seen = false
    for _, m in ipairs(marks) do
      for _, vl in ipairs(m[4].virt_lines or {}) do
        comment_seen = comment_seen or vl[1][1]:find("Why a default of 1?", 1, true) ~= nil
      end
    end
    truthy(comment_seen, "review comment not shown")
    close_all_tabs()
  end)

  it("navigates files and hunks and folds viewed files", function()
    local v = open_pr()
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    review.action("next_file")
    eq(v.rendered.file_rows[2], vim.api.nvim_win_get_cursor(0)[1])
    review.action("prev_file")
    eq(1, vim.api.nvim_win_get_cursor(0)[1])
    review.action("next_hunk")
    eq(v.rendered.hunk_rows[1], vim.api.nvim_win_get_cursor(0)[1])
    review.action("toggle_viewed")
    truthy(v.viewed["src/app.lua"])
    eq(1, vim.fn.foldclosed(1))
    eq(v.rendered.file_rows[2], vim.api.nvim_win_get_cursor(0)[1])
    truthy(buf_lines(v.files_buf)[9]:find("^✓"))
    close_all_tabs()
  end)

  it("posts an inline comment on the line under the cursor", function()
    single_mode()
    local v = open_pr()
    local row = find_row(buf_lines(v.diff_buf), "+  return x + step")
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    reset_log()
    review.action("comment")
    submit_float("Consider a guard\nfor negative steps")
    wait_for(function()
      return #calls("gh\tapi\t--paginate") > 0
    end, "comments reload")
    local post = calls("gh\tapi\t--method\tPOST")[1]
    truthy(post, "no POST call")
    local payload = vim.json.decode(post.stdin)
    eq({
      body = "Consider a guard\nfor negative steps",
      commit_id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      path = "src/app.lua",
      line = 5,
      side = "RIGHT",
    }, payload)
    default_mode()
    close_all_tabs()
  end)

  it("posts a multi-line comment from a visual selection", function()
    single_mode()
    local v = open_pr()
    local first = find_row(buf_lines(v.diff_buf), "-  return x + 1")
    reset_log()
    review.action("comment", { first, first + 2 })
    submit_float("Range comment")
    wait_for(function()
      local post = calls("gh\tapi\t--method\tPOST")[1]
      return post and post.stdin
    end, "post")
    local payload = vim.json.decode(calls("gh\tapi\t--method\tPOST")[1].stdin)
    eq({ 4, "LEFT", 4, "RIGHT" }, { payload.start_line, payload.start_side, payload.line, payload.side })
    default_mode()
    close_all_tabs()
  end)

  it("reopens the editor with the text when posting fails", function()
    single_mode()
    local v = open_pr()
    local row = find_row(buf_lines(v.diff_buf), "+  return x + step")
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    vim.env.PRW_FAKE_GH_FAIL = "--method POST"
    review.action("comment")
    local editor = vim.api.nvim_get_current_buf()
    submit_float("Keep me")
    wait_for(function()
      local buf = vim.api.nvim_get_current_buf()
      return buf ~= editor and vim.api.nvim_win_get_config(0).relative ~= ""
    end, "editor reopened")
    vim.env.PRW_FAKE_GH_FAIL = nil
    eq({ "Keep me" }, buf_lines(vim.api.nvim_get_current_buf()))
    -- Cancelling a non-empty draft asks first; keep editing, then discard.
    local confirm = vim.fn.confirm
    local answer = 2
    vim.fn.confirm = function()
      return answer
    end
    vim.fn.maparg("q", "n", false, true).callback()
    truthy(vim.api.nvim_win_get_config(0).relative ~= "", "draft closed without asking")
    answer = 1
    vim.fn.maparg("q", "n", false, true).callback()
    vim.fn.confirm = confirm
    eq("", vim.api.nvim_win_get_config(0).relative)
    default_mode()
    close_all_tabs()
  end)

  it("loads the resolved state of review threads and marks resolved ones", function()
    local v = open_pr()
    eq(1, #graphql_queries("owner=octo"), "threads query")
    eq(
      { id = "PRRT_101", resolved = false, can_resolve = true, can_unresolve = false, can_reply = true },
      v.threads[101]
    )
    local row = find_row(buf_lines(v.diff_buf), "+  return x + step")
    eq(2, #v.rendered.threads[row])
    local resolved_seen = false
    for _, m in
      ipairs(vim.api.nvim_buf_get_extmarks(v.diff_buf, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true }))
    do
      for _, vl in ipairs(m[4].virt_lines or {}) do
        if vl[1][1]:find("carol", 1, true) then
          resolved_seen = vl[2] and vl[2][1]:find("resolved", 1, true) ~= nil
        end
      end
    end
    truthy(resolved_seen, "resolved thread not marked")
    close_all_tabs()
  end)

  it("replies to the thread under the cursor, picking one when the line has several", function()
    local v = open_pr()
    local row = find_row(buf_lines(v.diff_buf), "+  return x + step")
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    local select = vim.ui.select
    local offered
    vim.ui.select = function(items, opts, cb)
      offered = vim.tbl_map(opts.format_item, items)
      cb(items[1])
    end
    reset_log()
    review.action("reply")
    vim.ui.select = select
    eq(2, #offered)
    truthy(offered[1]:find("^@bob: Why a default of 1%?"), offered[1])
    truthy(offered[1]:find("2 comments", 1, true), offered[1])
    truthy(offered[2]:find("resolved", 1, true), offered[2])
    -- The thread is shown above the editor, latest comment last.
    local ctx_lines
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local cfg = vim.api.nvim_win_get_config(win)
      if cfg.relative ~= "" and cfg.focusable == false then
        ctx_lines = buf_lines(vim.api.nvim_win_get_buf(win))
      end
    end
    truthy(ctx_lines, "no thread context shown")
    eq("  Matches the old behaviour.", ctx_lines[#ctx_lines])
    submit_float("Agreed, thanks")
    wait_for(function()
      return #calls("gh\tapi\t--paginate") > 0
    end, "comments reload")
    local post = calls("gh\tapi\t--method\tPOST")[1]
    truthy(post, "no POST call")
    eq("repos/octo/app/pulls/12/comments/101/replies", post.args[5])
    eq({ body = "Agreed, thanks" }, vim.json.decode(post.stdin))
    close_all_tabs()
  end)

  it("reopens the reply editor with the draft when posting fails", function()
    local v = open_pr()
    local row = find_row(buf_lines(v.diff_buf), "+  return x + step")
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    local select = vim.ui.select
    vim.ui.select = function(items, _, cb)
      cb(items[1])
    end
    vim.env.PRW_FAKE_GH_FAIL = "/replies"
    review.action("reply")
    vim.ui.select = select
    local editor = vim.api.nvim_get_current_buf()
    submit_float("Keep this reply")
    wait_for(function()
      local buf = vim.api.nvim_get_current_buf()
      return buf ~= editor and vim.api.nvim_win_get_config(0).relative ~= ""
    end, "reply editor reopened")
    vim.env.PRW_FAKE_GH_FAIL = nil
    eq({ "Keep this reply" }, buf_lines(vim.api.nvim_get_current_buf()))
    local confirm = vim.fn.confirm
    vim.fn.confirm = function()
      return 1
    end
    vim.fn.maparg("q", "n", false, true).callback()
    vim.fn.confirm = confirm
    close_all_tabs()
  end)

  it("resolves and unresolves the thread under the cursor", function()
    local v = open_pr()
    local row = find_row(buf_lines(v.diff_buf), "+  return x + step")
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    local select = vim.ui.select
    vim.ui.select = function(items, _, cb)
      cb(items[1])
    end
    reset_log()
    review.action("resolve")
    wait_for(function()
      return v.threads[101].resolved
    end, "thread resolved")
    local call = calls("gh\tapi\tgraphql\t-f")[1]
    truthy(call.args[5]:find("{ resolveReviewThread(", 1, true), call.args[5])
    eq("id=PRRT_101", call.args[7])
    truthy(call.args[5]:find("viewerCanUnresolve", 1, true), "mutation must return the new permissions")
    -- GitHub only allows unresolving a resolved thread; the permissions follow the new state.
    eq({ false, true }, { v.threads[101].can_resolve, v.threads[101].can_unresolve })
    reset_log()
    review.action("resolve")
    wait_for(function()
      return not v.threads[101].resolved
    end, "thread unresolved")
    truthy(calls("gh\tapi\tgraphql\t-f")[1].args[5]:find("unresolveReviewThread", 1, true))
    eq("id=PRRT_101", calls("gh\tapi\tgraphql\t-f")[1].args[7])
    eq({ true, false }, { v.threads[101].can_resolve, v.threads[101].can_unresolve })
    -- The second thread is resolved but the viewer may not unresolve it: nothing is sent.
    vim.ui.select = function(items, _, cb)
      cb(items[2])
    end
    reset_log()
    review.action("resolve")
    vim.wait(100)
    eq(0, #calls("gh\tapi\tgraphql"), "no permission, no call")
    truthy(v.threads[104].resolved)
    vim.ui.select = select
    close_all_tabs()
  end)

  it("queries review threads of the right pull request", function()
    open_pr()
    local args = graphql_queries("owner=octo")[1].args
    truthy(has(args, "owner=octo"))
    truthy(has(args, "name=app"))
    truthy(has(args, "number=12"))
    local query = table.concat(args, "\n")
    truthy(query:find("$endCursor: String", 1, true), "pagination cursor missing")
    truthy(query:find("pageInfo { hasNextPage endCursor }", 1, true), "pageInfo missing")
    truthy(query:find("fullDatabaseId // empty | tonumber", 1, true), "jq filter missing")
    close_all_tabs()
  end)

  it("keeps the thread state and reports the error when resolving fails", function()
    local v = open_pr()
    vim.api.nvim_win_set_cursor(0, { find_row(buf_lines(v.diff_buf), "+  return x + step"), 0 })
    local select, err_fn = vim.ui.select, util.error
    local errors = {}
    util.error = function(msg)
      errors[#errors + 1] = msg
    end
    vim.ui.select = function(items, _, cb)
      cb(items[1])
    end
    vim.env.PRW_FAKE_GH_FAIL = "resolveReviewThread"
    review.action("resolve")
    wait_for(function()
      return #errors > 0
    end, "error reported")
    vim.env.PRW_FAKE_GH_FAIL = nil
    vim.ui.select, util.error = select, err_fn
    truthy(errors[1]:find("Could not resolve the thread on src/app.lua:5", 1, true), errors[1])
    eq(false, v.threads[101].resolved)
    close_all_tabs()
  end)

  it("still shows comments when thread states cannot be loaded, and explains why resolving is off", function()
    vim.env.PRW_FAKE_GH_FAIL = "reviewThreads"
    local v = open_pr()
    vim.env.PRW_FAKE_GH_FAIL = nil
    truthy(v.threads_err, "error not kept")
    local row = find_row(buf_lines(v.diff_buf), "+  return x + step")
    eq(2, #v.rendered.threads[row])
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    local select, warn = vim.ui.select, util.warn
    local warnings = {}
    util.warn = function(msg)
      warnings[#warnings + 1] = msg
    end
    vim.ui.select = function(items, _, cb)
      cb(items[1])
    end
    reset_log()
    review.action("resolve")
    vim.ui.select, util.warn = select, warn
    eq(0, #calls("gh\tapi\tgraphql"))
    truthy(warnings[1] and warnings[1]:find("could not be loaded", 1, true), vim.inspect(warnings))
    close_all_tabs()
  end)

  it("skips the thread query when comments are hidden", function()
    prw.setup({ repos = { roots = {} }, ui = { show_comments = false } })
    local ok, v = pcall(open_pr)
    prw.setup({ repos = { roots = {} } })
    truthy(ok, tostring(v))
    eq(0, #graphql_queries("owner=octo"), "threads query")
    eq(1, #graphql_queries("id=PR_node1"), "the viewed state does not depend on comments")
    eq(0, #calls("gh\tapi\t--paginate"))
    truthy(#v.files > 0, "diff not loaded")
    close_all_tabs()
  end)

  it("wraps long context lines and keeps the last ones when asked", function()
    local float = require("pr-walkthrough.ui.float")
    local ctx = { "@bob · 1h" }
    for i = 1, 20 do
      ctx[#ctx + 1] = "  line " .. i
    end
    ctx[#ctx + 1] = "  " .. string.rep("word ", 60)
    float.input({ title = "T", context = ctx, context_wrap = true, context_tail = true, on_submit = function() end })
    local shown
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_config(win).focusable == false then
        shown = buf_lines(vim.api.nvim_win_get_buf(win))
      end
    end
    truthy(shown, "no context window")
    truthy(shown[1]:find("^… %d+ earlier lines"), shown[1])
    eq(13, #shown)
    local width = vim.api.nvim_win_get_width(0)
    for i = 2, #shown do
      truthy(vim.fn.strdisplaywidth(shown[i]) <= width, "not wrapped: " .. shown[i])
    end
    truthy(shown[#shown]:find("^  word"), shown[#shown])
    vim.cmd.stopinsert()
    local confirm = vim.fn.confirm
    vim.fn.confirm = function()
      return 1
    end
    vim.fn.maparg("q", "n", false, true).callback()
    vim.fn.confirm = confirm
    close_all_tabs()
  end)

  it("does nothing on a line without review threads", function()
    local v = open_pr()
    vim.api.nvim_win_set_cursor(0, { find_row(buf_lines(v.diff_buf), "-  return x + 1"), 0 })
    local wins = #vim.api.nvim_tabpage_list_wins(0)
    reset_log()
    review.action("reply")
    review.action("resolve")
    vim.wait(100)
    eq(wins, #vim.api.nvim_tabpage_list_wins(0), "no editor opened")
    eq(0, #calls("gh"), "no call made")
    close_all_tabs()
  end)

  it("comments on a visual selection made with keys, and keeps v for visual mode", function()
    single_mode()
    local v = open_pr()
    eq("", vim.fn.maparg("v", "n"), "v must stay visual mode")
    local first = find_row(buf_lines(v.diff_buf), "-  return x + 1")
    vim.api.nvim_win_set_cursor(0, { first, 0 })
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("Vjjc", true, false, true), "x", false)
    wait_for(function()
      return vim.api.nvim_win_get_config(0).relative ~= ""
    end, "editor from visual mode")
    reset_log()
    submit_float("Visual")
    wait_for(function()
      local post = calls("gh\tapi\t--method\tPOST")[1]
      return post and post.stdin
    end, "post")
    local payload = vim.json.decode(calls("gh\tapi\t--method\tPOST")[1].stdin)
    eq({ 4, "LEFT", 4, "RIGHT" }, { payload.start_line, payload.start_side, payload.line, payload.side })
    default_mode()
    close_all_tabs()
  end)

  it("keeps folds the user closed across redraws", function()
    local v = open_pr()
    vim.api.nvim_win_set_cursor(0, { v.rendered.file_rows[2], 0 })
    vim.cmd("normal! zc")
    eq(v.rendered.file_rows[2], vim.fn.foldclosed(v.rendered.file_rows[2]))
    vim.api.nvim_win_set_cursor(0, { v.rendered.file_rows[3], 0 })
    review.action("toggle_viewed")
    truthy(vim.fn.foldclosed(v.rendered.file_rows[2]) ~= -1, "manual fold lost")
    truthy(vim.fn.foldclosed(v.rendered.file_rows[3]) ~= -1, "viewed file not folded")
    vim.api.nvim_win_set_cursor(0, { v.rendered.file_rows[3], 0 })
    review.action("toggle_viewed")
    eq(-1, vim.fn.foldclosed(v.rendered.file_rows[3]), "un-viewed file stays folded")
    close_all_tabs()
  end)

  describe("viewed files on GitHub", function()
    local function mutations()
      local out = {}
      for _, c in ipairs(calls("gh\tapi\tgraphql\t-f")) do
        local query = c.args[5]
        local path
        for _, a in ipairs(c.args) do
          path = path or a:match("^path=(.*)$")
        end
        out[#out + 1] = {
          query:find("unmarkFileAsViewed(", 1, true) and "unmark" or "mark",
          path,
          has(c.args, "id=PR_node1"),
        }
      end
      return out
    end

    --- Every toggle is saved on GitHub and no call is running.
    local function settled(v)
      for _, sync in pairs(v.viewed_sync) do
        if sync.busy or not sync.saved_gen then
          return false
        end
      end
      return true
    end

    --- Put the cursor of the files panel on a file and return the panel window.
    local function on_file_row(v, index)
      local win = vim.fn.bufwinid(v.files_buf)
      vim.api.nvim_set_current_win(win)
      for row, i in pairs(v.file_rows) do
        if i == index then
          vim.api.nvim_win_set_cursor(win, { row, 0 })
        end
      end
      return win
    end

    local function capture_notify()
      local notify, messages = vim.notify, {}
      vim.notify = function(msg, level)
        messages[#messages + 1] = { msg = msg, level = level }
      end
      return messages, function()
        vim.notify = notify
      end
    end

    it("loads the viewed state with the pull request", function()
      local v = open_pr()
      -- DISMISSED (changed since it was viewed) counts as not viewed, as on GitHub.
      eq({ ["img/logo.png"] = true }, v.viewed)
      local q = graphql_queries("id=PR_node1")
      eq(1, #q)
      truthy(has(q[1].args, "id=PR_node1"))
      truthy(has(q[1].args, ".data.node.files.nodes[]"))
      vim.api.nvim_set_current_win(vim.fn.bufwinid(v.diff_buf))
      eq(v.rendered.file_rows[5], vim.fn.foldclosed(v.rendered.file_rows[5]), "viewed file not folded")
      eq(-1, vim.fn.foldclosed(v.rendered.file_rows[3]))
      local panel = buf_lines(v.files_buf)
      for row, i in pairs(v.file_rows) do
        eq(i == 5, panel[row]:find("^✓") ~= nil, "mark of file " .. i)
      end
      close_all_tabs()
    end)

    it("saves every toggle, in order, and the last state wins", function()
      local v = open_pr()
      on_file_row(v, 1)
      reset_log()
      review.action("toggle_viewed")
      truthy(v.viewed["src/app.lua"], "state is local right away")
      review.action("toggle_viewed") -- sent once the first call ends
      wait_for(function()
        return settled(v)
      end, "sync done")
      eq({ { "mark", "src/app.lua", true }, { "unmark", "src/app.lua", true } }, mutations())
      eq(nil, v.viewed["src/app.lua"])
      -- Toggles made while a call runs collapse into the latest state.
      reset_log()
      review.action("toggle_viewed")
      review.action("toggle_viewed")
      review.action("toggle_viewed")
      wait_for(function()
        return settled(v)
      end, "sync done")
      eq({ { "mark", "src/app.lua", true } }, mutations())
      truthy(v.viewed["src/app.lua"])
      close_all_tabs()
    end)

    it("keeps a toggle saved while a reload runs over the reload's older answer", function()
      local v = open_pr()
      vim.env.PRW_FAKE_GH_SLOW = "pr diff"
      review.action("refresh")
      wait_for(function()
        return #graphql_queries("id=PR_node1") == 2
      end, "viewed state of the reload")
      vim.wait(100)
      on_file_row(v, 1)
      review.action("toggle_viewed")
      wait_for(function()
        return settled(v)
      end, "save")
      vim.env.PRW_FAKE_GH_SLOW = nil
      truthy(v.loading, "the reload finished before the save")
      wait_for(function()
        return not v.loading
      end, "reload")
      -- GitHub answered before the save: the toggle wins.
      truthy(v.viewed["src/app.lua"], "toggle undone by the reload")
      -- A load started after the save has the final say.
      review.action("refresh")
      wait_for(function()
        return not v.loading
      end, "second reload")
      eq(nil, v.viewed["src/app.lua"])
      eq({}, v.viewed_sync)
      close_all_tabs()
    end)

    it("keeps the local state when saving fails, and warns once", function()
      local v = open_pr()
      local messages, restore = capture_notify()
      vim.env.PRW_FAKE_GH_FAIL = "AsViewed(input"
      on_file_row(v, 1)
      review.action("toggle_viewed")
      on_file_row(v, 2)
      review.action("toggle_viewed")
      wait_for(function()
        return #calls("gh\tapi\tgraphql\t-f") == 2
          and not v.viewed_sync["src/app.lua"].busy
          and not v.viewed_sync["docs/new file.md"].busy
      end, "both calls failed")
      vim.env.PRW_FAKE_GH_FAIL = nil
      truthy(v.viewed["src/app.lua"] and v.viewed["docs/new file.md"], "local state lost")
      local warnings = vim.tbl_filter(function(m)
        return m.level == vim.log.levels.WARN
      end, messages)
      eq(1, #warnings, vim.inspect(messages))
      truthy(warnings[1].msg:find("Could not save viewed files on GitHub", 1, true))
      truthy(warnings[1].msg:find("Validation Failed", 1, true))
      -- A reload keeps the files toggled here over GitHub's state.
      review.action("refresh")
      wait_for(function()
        return not v.loading
      end, "reload")
      restore()
      eq({ ["src/app.lua"] = true, ["docs/new file.md"] = true, ["img/logo.png"] = true }, v.viewed)
      -- Toggling again saves the new state and drops the local override.
      on_file_row(v, 1)
      review.action("toggle_viewed")
      wait_for(function()
        local sync = v.viewed_sync["src/app.lua"]
        return not sync.busy and sync.saved_gen ~= nil
      end, "retry")
      eq(nil, v.viewed["src/app.lua"])
      close_all_tabs()
    end)

    it("keeps working locally when the viewed state cannot be loaded", function()
      local messages, restore = capture_notify()
      vim.env.PRW_FAKE_GH_FAIL = "viewerViewedState"
      local v = open_pr()
      vim.env.PRW_FAKE_GH_FAIL = nil
      restore()
      eq({}, v.viewed)
      local warned = vim.tbl_filter(function(m)
        return m.msg:find("Could not load viewed files from GitHub", 1, true) ~= nil
      end, messages)
      eq(1, #warned, vim.inspect(messages))
      truthy(buf_lines(v.diff_buf)[1] == "M src/app.lua", "diff not rendered")
      on_file_row(v, 3)
      review.action("toggle_viewed")
      truthy(v.viewed["old.txt"])
      wait_for(function()
        return settled(v)
      end, "sync")
      close_all_tabs()
    end)
  end)

  it("submits reviews with the chosen event", function()
    open_pr()
    local select = vim.ui.select
    local choice = "request_changes"
    vim.ui.select = function(items, _, cb)
      truthy(has(items, choice))
      cb(choice)
    end
    reset_log()
    review.action("review")
    submit_float("Please add tests")
    wait_for(function()
      return #calls("gh\tpr\treview") > 0
    end, "review call")
    local call = calls("gh\tpr\treview")[1]
    truthy(has(call.args, "--request-changes"))
    truthy(has(call.args, "--body-file"))
    eq("Please add tests", call.stdin)

    choice = "approve"
    reset_log()
    review.action("review")
    submit_float("")
    wait_for(function()
      return #calls("gh\tpr\treview") > 0
    end, "approve call")
    call = calls("gh\tpr\treview")[1]
    truthy(has(call.args, "--approve"))
    truthy(not has(call.args, "--body-file"), "empty approval must not send a body")

    choice = "comment"
    reset_log()
    review.action("review")
    submit_float("")
    vim.wait(200)
    eq(0, #calls("gh\tpr\treview"), "an empty comment review must not be sent")
    vim.ui.select = select
    close_all_tabs()
  end)

  it("merges with the chosen method and asks about the source branch", function()
    local v = open_pr()
    local select, confirm = vim.ui.select, vim.fn.confirm
    local method, answer = "rebase", 1
    vim.ui.select = function(items, _, cb)
      truthy(has(items, method))
      cb(method)
    end
    vim.fn.confirm = function()
      return answer
    end
    reset_log()
    review.action("merge")
    wait_for(function()
      return #calls("gh\tpr\tmerge") > 0
    end, "merge call")
    local call = calls("gh\tpr\tmerge")[1]
    truthy(has(call.args, "--rebase"))
    truthy(has(call.args, "--delete-branch"))
    truthy(has(call.args, "--match-head-commit"))

    method, answer = "squash", 2
    reset_log()
    review.action("merge")
    wait_for(function()
      return #calls("gh\tpr\tmerge") > 0
    end, "second merge call")
    call = calls("gh\tpr\tmerge")[1]
    truthy(has(call.args, "--squash"))
    truthy(not has(call.args, "--delete-branch"), "keeping the branch must not delete it")

    answer = 3
    reset_log()
    review.action("merge")
    vim.wait(200)
    eq(0, #calls("gh\tpr\tmerge"), "a cancelled merge must not run")
    vim.ui.select, vim.fn.confirm = select, confirm
    eq(true, v.pr ~= nil)
    close_all_tabs()
  end)

  it("opens a file side by side against the merge base", function()
    local v = open_pr()
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    local tabs = #vim.api.nvim_list_tabpages()
    review.action("side_by_side")
    wait_for(function()
      return #vim.api.nvim_list_tabpages() > tabs
    end, "diff tab")
    local wins = vim.api.nvim_tabpage_list_wins(0)
    eq(2, #wins)
    truthy(vim.wo[wins[1]].diff and vim.wo[wins[2]].diff)
    truthy(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(wins[1])):find("@ccccccc/src/app.lua", 1, true))
    eq(1, #calls("gh\tapi\trepos/octo/app/compare/"))
    truthy(v.merge_base)
    close_all_tabs()
  end)
end)

describe("pending review", function()
  local REVIEWS = "gh\tapi\t--method\tPOST\trepos/octo/app/pulls/12/reviews"
  local HEAD = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

  local queue = {}
  local real_select = vim.ui.select

  local function fresh_pr()
    queue = {}
    vim.ui.select = real_select
    close_all_tabs()
    vim.env.PRW_FAKE_GH_FAIL = nil
    default_mode()
    drafts.save("https://github.com/octo/app/pull/12", {})
    return open_pr()
  end

  local function virt_texts(buf)
    local out = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
      for _, vl in ipairs(m[4].virt_lines or {}) do
        out[#out + 1] = vl[1][1]
      end
    end
    return out
  end

  local function add_draft(v, text, row, range)
    if row then
      vim.api.nvim_win_set_cursor(0, { row, 0 })
    end
    local before = #v.drafts
    review.action("comment", range)
    submit_float(text)
    wait_for(function()
      return #v.drafts == before + 1
    end, "draft added")
  end

  --- Answer the next vim.ui.select calls, in order, with the item for which pick(item, opts) is true.
  local function stub_select(pick)
    queue[#queue + 1] = pick
    vim.ui.select = function(items, opts, cb)
      local next_pick = table.remove(queue, 1)
      if #queue == 0 then
        vim.ui.select = real_select
      end
      for _, item in ipairs(items) do
        if next_pick(item, opts) then
          return cb(item)
        end
      end
      error("no matching choice in " .. vim.inspect(items))
    end
  end

  it("keeps comments as pending and sends them with the review in one request", function()
    local v = fresh_pr()
    local lines = buf_lines(v.diff_buf)
    reset_log()
    add_draft(v, "Consider a guard\nfor negative steps", find_row(lines, "+  return x + step"))
    local first = find_row(lines, "-  return x + 1")
    add_draft(v, "Range comment", nil, { first, first + 2 })
    eq(0, #calls("gh\tapi\t--method\tPOST"), "nothing is posted before the review")
    local virt = virt_texts(v.diff_buf)
    truthy(has(virt, "▍✎ pending comment"), vim.inspect(virt))
    truthy(has(virt, "▍    for negative steps"))
    truthy(has(virt, "▍✎ pending comment · lines old 4–new 4"))
    truthy(table.concat(buf_lines(v.files_buf), "\n"):find("✎ 2 pending comments · R submits", 1, true))

    stub_select(function(item, opts)
      truthy(opts.prompt:find("with 2 pending comments", 1, true), opts.prompt)
      return item == "comment"
    end)
    review.action("review")
    submit_float("")
    wait_for(function()
      return #calls(REVIEWS) > 0
    end, "review request")
    local call = calls(REVIEWS)[1]
    eq({ "gh", "api", "--method", "POST", "repos/octo/app/pulls/12/reviews", "--input", "-" }, call.args)
    eq({
      commit_id = HEAD,
      event = "COMMENT",
      comments = {
        { body = "Consider a guard\nfor negative steps", path = "src/app.lua", line = 5, side = "RIGHT" },
        { body = "Range comment", path = "src/app.lua", line = 4, side = "RIGHT", start_line = 4, start_side = "LEFT" },
      },
    }, vim.json.decode(call.stdin))
    eq(0, #calls("gh\tpr\treview"))
    eq(0, #calls("gh\tapi\t--method\tPOST\trepos/octo/app/pulls/12/comments"))
    wait_for(function()
      return #v.drafts == 0
    end, "drafts cleared")
    eq({}, drafts.load(v.pr.key), "submitted drafts are removed from disk")
    wait_for(function()
      return not v.loading and #calls("gh\tapi\t--paginate") > 0
    end, "reload after the review")
    truthy(not has(virt_texts(v.diff_buf), "▍✎ pending comment"))
    truthy(not table.concat(buf_lines(v.files_buf), "\n"):find("pending", 1, true))
    close_all_tabs()
  end)

  it("keeps the pending comments when GitHub refuses the review, then sends them with the message", function()
    local v = fresh_pr()
    add_draft(v, "Off by one", find_row(buf_lines(v.diff_buf), "+  step = step or 1"))
    reset_log()
    vim.env.PRW_FAKE_GH_FAIL = "pulls/12/reviews"
    stub_select(function(item)
      return item == "request_changes"
    end)
    review.action("review")
    local editor = vim.api.nvim_get_current_buf()
    submit_float("Please fix")
    wait_for(function()
      local buf = vim.api.nvim_get_current_buf()
      return buf ~= editor and vim.api.nvim_win_get_config(0).relative ~= ""
    end, "editor reopened")
    vim.env.PRW_FAKE_GH_FAIL = nil
    eq({ "Please fix" }, buf_lines(vim.api.nvim_get_current_buf()))
    eq(1, #v.drafts)
    eq(1, #drafts.load(v.pr.key))
    reset_log()
    submit_float("Please fix")
    wait_for(function()
      return #calls(REVIEWS) > 0
    end, "second attempt")
    eq({
      commit_id = HEAD,
      event = "REQUEST_CHANGES",
      body = "Please fix",
      comments = { { body = "Off by one", path = "src/app.lua", line = 4, side = "RIGHT" } },
    }, vim.json.decode(calls(REVIEWS)[1].stdin))
    wait_for(function()
      return #v.drafts == 0 and not v.loading
    end, "drafts cleared")
    close_all_tabs()
  end)

  it("edits, deletes, restores and discards pending comments", function()
    local v = fresh_pr()
    local row = find_row(buf_lines(v.diff_buf), "+  return x + step")
    add_draft(v, "First", row)
    -- Commenting again on that line offers to edit the pending comment.
    stub_select(function(item)
      return item.kind == "edit"
    end)
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    review.action("comment")
    eq({ "First" }, buf_lines(vim.api.nvim_get_current_buf()))
    submit_float("Edited")
    eq("Edited", v.drafts[1].body)

    -- Pending comments survive closing the pull request.
    close_all_tabs()
    local again = open_pr()
    truthy(again ~= v)
    eq(1, #again.drafts)
    eq("Edited", again.drafts[1].body)
    truthy(has(virt_texts(again.diff_buf), "▍    Edited"))

    -- Delete it from the same menu.
    stub_select(function(item)
      return item.kind == "delete"
    end)
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    review.action("comment")
    eq({}, again.drafts)
    truthy(not has(virt_texts(again.diff_buf), "▍✎ pending comment"))

    -- Discard all from the review menu (after confirming).
    add_draft(again, "One", row)
    add_draft(again, "Two", find_row(buf_lines(again.diff_buf), "+  step = step or 1"))
    local confirm = vim.fn.confirm
    vim.fn.confirm = function()
      return 1
    end
    stub_select(function(item)
      return item == "discard"
    end)
    reset_log()
    review.action("review")
    vim.fn.confirm = confirm
    eq({}, again.drafts)
    eq({}, drafts.load(again.pr.key))
    eq(0, #calls("gh\tapi\t--method\tPOST"))
    close_all_tabs()
  end)

  it("follows unchanged lines to a new head and sends one commit per review", function()
    local key = "https://github.com/octo/app/pull/12"
    local OLD = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    local function saved(id, path, line, text)
      local d = drafts.new({ path = path, line = line, side = "RIGHT" }, "Note " .. id, OLD)
      d.id, d.line_text = id, text
      return d
    end
    close_all_tabs()
    vim.env.PRW_FAKE_GH_FAIL = nil
    queue = {}
    default_mode()
    -- Written on an older head: A's line reads the same on the current head, B's changed, C's file is gone.
    drafts.save(key, {
      saved("A", "src/app.lua", 5, "  return x + step"),
      saved("B", "src/app.lua", 4, "  step = step or 2"),
      saved("C", "gone.lua", 9, nil),
    })
    local v = open_pr()
    eq(
      { HEAD, OLD, OLD },
      vim.tbl_map(function(d)
        return d.commit_id
      end, v.drafts)
    )
    eq(HEAD, drafts.load(key)[1].commit_id, "the move is saved")
    local virt = virt_texts(v.diff_buf)
    truthy(has(virt, "▍    Note A"))
    truthy(not has(virt, "▍    Note B"), "a comment on a changed line is not drawn under other code")
    local panel = vim.tbl_map(vim.trim, buf_lines(v.files_buf))
    truthy(has(panel, "✎ 3 pending comments · R submits") and has(panel, "2 on an older commit"), vim.inspect(panel))

    -- The list in the review menu reaches the comments that are not drawn.
    local labels = {}
    stub_select(function(item)
      return item == "manage"
    end)
    stub_select(function(item, opts)
      labels[#labels + 1] = opts.format_item(item)
      return false
    end)
    pcall(review.action, "review")
    eq(
      { "src/app.lua:5 · Note A", "src/app.lua:4 · Note B (older commit)", "gone.lua:9 · Note C (older commit)" },
      labels
    )

    -- One review refers to one commit: the head's comments go first, after asking; cancelling sends nothing.
    local confirm = vim.fn.confirm
    local asked
    local answer = 2
    vim.fn.confirm = function(msg)
      asked = msg
      return answer
    end
    reset_log()
    stub_select(function(item)
      return item == "comment"
    end)
    review.action("review")
    truthy(asked and asked:find("2 pending comments were written on another commit", 1, true), asked)
    eq(0, #calls(REVIEWS))
    answer = 1
    stub_select(function(item)
      return item == "comment"
    end)
    review.action("review")
    vim.fn.confirm = confirm
    submit_float("")
    wait_for(function()
      return #calls(REVIEWS) > 0
    end, "first review")
    eq({
      commit_id = HEAD,
      event = "COMMENT",
      comments = { { body = "Note A", path = "src/app.lua", line = 5, side = "RIGHT" } },
    }, vim.json.decode(calls(REVIEWS)[1].stdin))
    wait_for(function()
      return #v.drafts == 2 and not v.loading
    end, "the older comments stay pending")

    -- What is left was written on the older head: it is sent against that commit.
    reset_log()
    stub_select(function(item)
      return item == "comment"
    end)
    review.action("review")
    submit_float("")
    wait_for(function()
      return #calls(REVIEWS) > 0
    end, "second review")
    eq({
      commit_id = OLD,
      event = "COMMENT",
      comments = {
        { body = "Note B", path = "src/app.lua", line = 4, side = "RIGHT" },
        { body = "Note C", path = "gone.lua", line = 9, side = "RIGHT" },
      },
    }, vim.json.decode(calls(REVIEWS)[1].stdin))
    wait_for(function()
      return #v.drafts == 0 and not v.loading
    end, "submitted")
    close_all_tabs()
  end)

  it("never drops drafts another view saved meanwhile", function()
    local key = "https://github.com/octo/app/pull/12"
    local v = fresh_pr()
    local row = find_row(buf_lines(v.diff_buf), "+  return x + step")
    add_draft(v, "Mine", row)
    -- Another editor adds one to the same pull request.
    local other = drafts.new({ path = "src/app.lua", line = 4, side = "RIGHT" }, "Theirs", HEAD)
    drafts.update(key, function(list)
      table.insert(list, other)
    end)
    vim.api.nvim_win_set_cursor(0, { find_row(buf_lines(v.diff_buf), "+function M.run(x, step)"), 0 })
    review.action("comment")
    submit_float("Mine too")
    eq(
      { "Mine", "Theirs", "Mine too" },
      vim.tbl_map(function(d)
        return d.body
      end, drafts.load(key))
    )
    eq(3, #v.drafts)
    drafts.save(key, {})
    close_all_tabs()
  end)

  it("approves with pending comments and no message", function()
    local v = fresh_pr()
    add_draft(v, "Nice", find_row(buf_lines(v.diff_buf), "+  return x + step"))
    reset_log()
    stub_select(function(item)
      return item == "approve"
    end)
    review.action("review")
    submit_float("")
    wait_for(function()
      return #calls(REVIEWS) > 0
    end, "review request")
    local payload = vim.json.decode(calls(REVIEWS)[1].stdin)
    eq("APPROVE", payload.event)
    eq(nil, payload.body)
    eq(1, #payload.comments)
    wait_for(function()
      return not v.loading
    end, "reload")
    close_all_tabs()
  end)
end)

describe("AI assistant", function()
  local function answered(key, n)
    wait_for(function()
      local conv = ai.get(key)
      return not conv.running and #calls("claude") >= n
    end, "claude answer")
  end

  it("keeps one session per pull request and sends the context once", function()
    ai._reset()
    local v = open_pr()
    local key = v.pr.key
    local row = find_row(buf_lines(v.diff_buf), "+  step = step or 1")
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    reset_log()
    review.action("skill:explain")
    answered(key, 1)
    local first = calls("claude")[1]
    truthy(has(first.args, "--session-id"))
    truthy(not has(first.args, "--resume"))
    truthy(first.stdin:find("# octo/app#12: Add step to run", 1, true), "context missing from the first message")
    truthy(first.stdin:find("About `src/app.lua`", 1, true))
    local session_id = first.args[vim.fn.index(first.args, "--session-id") + 2]

    local conv = ai.get(key)
    local text = {}
    for _, e in ipairs(conv.transcript) do
      text[#text + 1] = e.role .. ":" .. e.text
    end
    eq("assistant:Hello ", text[2])
    eq("tool:Read src/app.lua", text[3])
    eq("assistant:world", text[4])
    truthy(conv.session.established)

    -- A follow-up resumes the same session without resending the diff.
    review.action("skill:files")
    answered(key, 2)
    local second = calls("claude")[2]
    eq(session_id, second.args[vim.fn.index(second.args, "--resume") + 2])
    truthy(not second.stdin:find("## Diff", 1, true), "context was sent again")

    -- The chat window shows the conversation.
    local chat_buf = vim.fn.bufnr("prw://chat/octo/app#12")
    truthy(chat_buf ~= -1)
    wait_for(function()
      return has(buf_lines(chat_buf), "## Claude")
    end, "chat render")

    -- Flushing starts a new session with the full context again.
    ai.flush(key)
    review.action("skill:files")
    answered(key, 3)
    local third = calls("claude")[3]
    truthy(has(third.args, "--session-id"))
    truthy(third.args[vim.fn.index(third.args, "--session-id") + 2] ~= session_id)
    truthy(third.stdin:find("## Diff", 1, true))
    close_all_tabs()
  end)

  it("queues a question asked while an answer is running", function()
    ai._reset()
    ai.flush("https://github.com/octo/app/pull/12")
    local v = open_pr()
    reset_log()
    vim.env.PRW_FAKE_SLOW = "1"
    review.action("skill:files")
    wait_for(function()
      return #calls("claude") == 1
    end, "first call")
    vim.env.PRW_FAKE_SLOW = nil
    review.action("skill:files")
    local t = ai.get(v.pr.key).transcript
    truthy(t[#t].text:find("Queued (sent when the current answer is done): **files**", 1, true), t[#t].text)
    wait_for(function()
      return #calls("claude") == 2 and not ai.is_running(v.pr.key)
    end, "queued question sent", 10000)
    truthy(has(calls("claude")[2].args, "--resume"))
    close_all_tabs()
  end)

  it("persists the session and recovers when it is gone", function()
    ai._reset()
    local v = open_pr()
    local key = v.pr.key
    -- Reloaded from disk after the previous test.
    local conv = ai.get(key)
    truthy(conv.session and conv.session.established, "session not persisted")
    reset_log()
    local marker = vim.env.PRW_TEST_TMP .. "/missing"
    util.write_file(marker, "1")
    vim.env.PRW_FAKE_MISSING = marker
    review.action("skill:files")
    answered(key, 2)
    vim.env.PRW_FAKE_MISSING = nil
    local c = calls("claude")
    truthy(has(c[1].args, "--resume"))
    truthy(has(c[2].args, "--session-id"))
    truthy(c[2].stdin:find("## Diff", 1, true))
    eq(nil, ai.get(key).running)
    close_all_tabs()
  end)

  it("cancels an answer that is streaming and keeps the session", function()
    ai._reset()
    ai.flush("https://github.com/octo/app/pull/12")
    local v = open_pr()
    reset_log()
    vim.env.PRW_FAKE_SLOW = "1"
    review.action("skill:files")
    wait_for(function()
      local s = ai.get(v.pr.key).session
      return s and s.established
    end, "session started")
    review.action("skill:files") -- queued, must be dropped by the cancel
    ai.cancel(v.pr.key)
    wait_for(function()
      return not ai.is_running(v.pr.key)
    end, "cancel")
    vim.env.PRW_FAKE_SLOW = nil
    local t = ai.get(v.pr.key).transcript
    eq("Cancelled.", t[#t - 1].text)
    eq("1 queued question(s) not sent; ask again when ready.", t[#t].text)
    truthy(ai.get(v.pr.key).session, "an established session is kept")
    eq(1, #calls("claude"), "nothing else was sent after the cancel")
    close_all_tabs()
  end)

  it("cancels a running answer", function()
    ai._reset()
    ai.flush("https://github.com/octo/app/pull/12")
    local v = open_pr()
    -- Cancel before the provider reports the session: the id must not be reused.
    config.setup({ ai = { cmd = "sleep-claude" }, repos = { roots = {} } })
    review.action("skill:files")
    truthy(ai.is_running(v.pr.key))
    ai.cancel(v.pr.key)
    wait_for(function()
      return not ai.is_running(v.pr.key)
    end, "cancel")
    config.setup({ repos = { roots = {} } })
    local last = ai.get(v.pr.key).transcript
    eq("Cancelled.", last[#last].text)
    -- The half-created session is never resumed.
    eq(nil, ai.get(v.pr.key).session)
    close_all_tabs()
  end)

  it("reports a missing executable instead of raising", function()
    ai._reset()
    config.setup({ ai = { cmd = "definitely-not-claude" }, repos = { roots = {} } })
    local v = open_pr()
    review.action("skill:files")
    wait_for(function()
      return not ai.is_running(v.pr.key)
    end, "error")
    local t = ai.get(v.pr.key).transcript
    eq("error", t[#t].role)
    truthy(t[#t].text:find("definitely-not-claude", 1, true))
    config.setup({ repos = { roots = {} } })
    close_all_tabs()
  end)
end)

describe("command", function()
  it("dispatches subcommands and completes them", function()
    local items = require("pr-walkthrough").complete("", "PRWalkthrough ")
    truthy(has(items, "list") and has(items, "open") and has(items, "flush"))
    eq({ "explain" }, require("pr-walkthrough").complete("ex", "PRWalkthrough skill ex"))
    reset_log()
    vim.cmd("PRWalkthrough octo/app#12")
    local v = review.current()
    truthy(v and v.number == 12)
    wait_for(function()
      return v.pr ~= nil
    end, "load via command")
    close_all_tabs()
  end)
end)

describe("syntax highlighting", function()
  it("highlights code in the diff with tree-sitter when a parser exists", function()
    local v = open_pr()
    local row = find_row(buf_lines(v.diff_buf), "+  step = step or 1")
    local marks = vim.api.nvim_buf_get_extmarks(v.diff_buf, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })
    local groups = {}
    for _, m in ipairs(marks) do
      if m[4].hl_group then
        groups[#groups + 1] = m[4].hl_group
      end
    end
    truthy(
      vim.tbl_contains(groups, "@keyword.operator.lua") or vim.tbl_contains(groups, "@variable.lua"),
      "no lua captures: " .. vim.inspect(groups)
    )
    close_all_tabs()
  end)
end)
