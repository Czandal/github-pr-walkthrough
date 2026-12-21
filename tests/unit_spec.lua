local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local config = require("pr-walkthrough.config")
local util = require("pr-walkthrough.util")
local diff = require("pr-walkthrough.diff")
local gh = require("pr-walkthrough.gh")
local render = require("pr-walkthrough.render")
local prompts = require("pr-walkthrough.ai.prompts")
local claude = require("pr-walkthrough.ai.claude")
local repos = require("pr-walkthrough.repos")

local function fixture(name)
  return util.read_file(root .. "/tests/fixtures/" .. name)
end

local function parsed_fixture()
  return diff.parse(fixture("pr.diff"))
end

describe("config", function()
  it("uses the defaults", function()
    local o = config.setup({})
    eq("gh", o.gh_cmd)
    eq("sonnet", o.ai.model)
    truthy(o.ai.skills.explain and o.ai.skills.bugs and o.ai.skills.files)
  end)

  it("replaces lists instead of merging them index by index", function()
    local o = config.setup({ ai = { allowed_tools = { "Read" } }, repos = { roots = { "/x" } } })
    eq({ "Read" }, o.ai.allowed_tools)
    eq({ "/x" }, o.repos.roots)
  end)

  it("accepts model = false and removes skills set to false", function()
    local o = config.setup({ ai = { model = false, skills = { bugs = false, mine = { prompt = "p" } } } })
    eq(false, o.ai.model)
    eq(nil, o.ai.skills.bugs)
    eq("selection", o.ai.skills.mine.scope)
  end)

  it("rejects invalid options", function()
    truthy(not pcall(config.setup, { ai = { provider = "other" } }))
    truthy(not pcall(config.setup, { list_limit = "5" }))
    truthy(not pcall(config.setup, { list_limit = 0 }))
    truthy(not pcall(config.setup, { ai = { skills = { x = { prompt = "p", scope = "weird" } } } }))
    truthy(not pcall(config.setup, { ai = { skills = { x = { scope = "pr" } } } }))
    config.setup({})
  end)
end)

describe("util", function()
  it("makes v4 uuids", function()
    local a, b = util.uuid(), util.uuid()
    truthy(a:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"), a)
    truthy(a ~= b)
  end)

  it("formats ages", function()
    local now = os.time({ year = 2026, month = 12, day = 21, hour = 12, min = 0, sec = 0, isdst = false })
    local ref = os.time()
    now = now + os.difftime(ref, os.time(os.date("!*t", ref)))
    eq("2h ago", util.age("2026-12-21T10:00:00Z", now))
    eq("3d ago", util.age("2026-12-18T12:00:00Z", now))
    eq("now", util.age("2026-12-21T12:00:00Z", now))
    eq("", util.age(nil, now))
  end)

  it("fits strings to a width", function()
    eq("", util.fit("abc", 0))
    eq("", util.fit("abc", -3))
    eq("abc  ", util.fit("abc", 5))
    eq("abcd…", util.fit("abcdefgh", 5))
    eq(5, vim.fn.strdisplaywidth(util.fit("zażółć gęślą", 5)))
  end)

  it("wraps text at word boundaries", function()
    eq({ "proof of", "concept", "abcdefghij", "kl" }, util.wrap("proof of concept abcdefghijkl", 10))
    eq({}, util.wrap("   ", 10))
  end)

  it("encodes api paths", function()
    eq("docs/new%20file.md", util.url_path("docs/new file.md"))
    eq("a/b%23c%3F.lua", util.url_path("a/b#c?.lua"))
  end)
end)

describe("diff.parse", function()
  local files = parsed_fixture()

  it("finds every file with its status", function()
    eq(5, #files)
    eq({ "src/app.lua", "modified" }, { files[1].path, files[1].status })
    eq({ "docs/new file.md", "added" }, { files[2].path, files[2].status })
    eq({ "old.txt", "deleted" }, { files[3].path, files[3].status })
    eq({ "lib/b.lua", "lib/a.lua", "renamed" }, { files[4].path, files[4].old_path, files[4].status })
    eq({ "img/logo.png", true }, { files[5].path, files[5].binary })
  end)

  it("numbers lines on both sides", function()
    local h = files[1].hunks[1]
    eq(9, #h.lines)
    eq({ " ", 1, 1 }, { h.lines[1].kind, h.lines[1].old, h.lines[1].new })
    eq({ "-", 3 }, { h.lines[3].kind, h.lines[3].old })
    eq(nil, h.lines[3].new)
    eq({ "+", 5 }, { h.lines[7].kind, h.lines[7].new })
    eq({ 21, 3 }, { files[1].hunks[2].new_start, files[1].hunks[2].new_count })
    eq({ 4, 2 }, { files[1].additions, files[1].deletions })
  end)

  it("keeps no-newline markers without numbering them", function()
    local lines = files[2].hunks[1].lines
    eq("\\", lines[3].kind)
    eq(nil, lines[3].new)
    eq(2, files[2].additions)
  end)

  it("handles quoted paths and empty input", function()
    local f = diff.parse(
      'diff --git "a/sp\\303\\263k.txt" "b/sp\\303\\263k.txt"\n--- "a/sp\\303\\263k.txt"\n+++ "b/sp\\303\\263k.txt"\n@@ -1 +1 @@\n-a\n+b\n'
    )
    eq("spók.txt", f[1].path)
    eq({}, diff.parse(""))
  end)

  it("builds files from the files API", function()
    local f = diff.from_api_files({
      { filename = "a.lua", status = "modified", patch = "@@ -1,1 +1,1 @@\n-x\n+y", additions = 1, deletions = 1 },
      { filename = "b.bin", status = "added", additions = 0, deletions = 0, changes = 0 },
      { filename = "n.lua", previous_filename = "o.lua", status = "renamed", changes = 0 },
    })
    eq({ 1, 1, 1 }, { #f[1].hunks, f[1].additions, f[1].deletions })
    eq({ true, "added" }, { f[2].binary, f[2].status })
    eq({ "renamed", "o.lua" }, { f[3].status, f[3].old_path })
  end)
end)

describe("gh", function()
  it("merges searches into one entry per pull request, by reason then recency", function()
    local items = gh.merge_search({
      review_requested = vim.json.decode(fixture("search_review.json")),
      assigned = vim.json.decode(fixture("search_assigned.json")),
      authored = vim.json.decode(fixture("search_authored.json")),
    })
    eq(4, #items)
    eq({ 12, "review_requested" }, { items[1].number, items[1].reason })
    truthy(items[1].reasons.assigned)
    eq({ 7, "assigned", true }, { items[2].number, items[2].reason, items[2].draft })
    eq({ 4, 3 }, { items[3].number, items[4].number })
    eq({ "enhancement" }, items[1].labels)
  end)

  it("parses pull request references", function()
    eq({ repo = "octo/app", number = 12 }, gh.parse_ref("octo/app#12"))
    eq({ repo = "octo/app", number = 12 }, gh.parse_ref("https://github.com/octo/app/pull/12/files"))
    eq({ repo = nil, number = 5 }, gh.parse_ref("#5"))
    eq(nil, gh.parse_ref("octo/app"))
    eq(nil, gh.parse_ref("12; rm -rf"))
    eq("octo/app", gh.repo_from_url("https://github.com/octo/app/pull/1"))
  end)

  it("refuses an empty message for comment and request changes", function()
    local got
    gh.review("octo/app", 12, "request_changes", "  ", function(err)
      got = err
    end)
    truthy(got and got:find("needs a message"))
    gh.review("octo/app", 12, "merge", "x", function(err)
      got = err
    end)
    truthy(got and got:find("unknown review event"))
  end)

  it("validates replies and thread changes before calling GitHub", function()
    local got
    gh.reply("octo/app", 12, 101, " \n ", function(err)
      got = err
    end)
    eq("reply is empty", got)
    gh.reply("octo/app", 12, 1.5, "hi", function(err)
      got = err
    end)
    truthy(got and got:find("invalid comment id"))
    gh.set_thread_resolved("", true, function(err)
      got = err
    end)
    eq("missing review thread id", got)
    gh.review_threads("not-a-repo", 12, function(err)
      got = err
    end)
    truthy(got and got:find("invalid repository"))
  end)
end)

describe("render", function()
  local files = parsed_fixture()
  local comments = {}
  for line in fixture("comments.ndjson"):gmatch("[^\n]+") do
    comments[#comments + 1] = util.json_decode(line)
  end
  local r = render.render(files, { comments = comments, viewed = { ["old.txt"] = true } })

  it("lays out file headers, hunks and lines", function()
    eq("M src/app.lua", r.lines[1])
    eq("file", r.rows[1].type)
    eq("hunk", r.rows[2].type)
    eq("R lib/a.lua → lib/b.lua", r.lines[r.file_rows[4]])
    eq("Binary file not shown", r.lines[r.file_rows[5] + 1])
    eq(5, #r.file_rows)
    eq(5, #r.hunk_rows)
    eq(#r.lines, #r.rows)
  end)

  it("attaches comment threads to their line and counts outdated ones", function()
    local row
    for i, info in ipairs(r.rows) do
      if info.dl and info.dl.new == 5 and info.file == 1 then
        row = i
      end
    end
    local found
    for _, m in ipairs(r.marks) do
      if m.row == row - 1 and m.opts.virt_lines then
        found = m.opts.virt_lines
      end
    end
    truthy(found, "no virtual lines on the commented row")
    truthy(found[1][1][1]:find("bob"))
    truthy(found[3][1][1]:find("alice"))
    eq(1, r.outdated[1])
  end)

  it("indexes threads by row and marks resolved ones", function()
    local states = { [101] = { id = "T1", resolved = false }, [104] = { id = "T4", resolved = true } }
    local rr = render.render(files, { comments = comments, threads = states })
    local row
    for i, info in ipairs(rr.rows) do
      if info.dl and info.dl.new == 5 and info.file == 1 then
        row = i
      end
    end
    eq(2, #rr.threads[row])
    eq(101, rr.threads[row][1][1].id)
    eq(102, rr.threads[row][1][2].id)
    eq(104, rr.threads[row][2][1].id)
    local heads = {}
    for _, m in ipairs(rr.marks) do
      if m.row == row - 1 and m.opts.virt_lines then
        for _, vl in ipairs(m.opts.virt_lines) do
          if vl[1][2] == "PrwCommentAuthor" then
            heads[#heads + 1] = vl
          end
        end
      end
    end
    eq(3, #heads)
    eq(1, #heads[1], "open thread has no resolved mark")
    eq(" · ✓ resolved", heads[3][2][1])
  end)

  it("marks viewed files", function()
    local header = r.file_rows[3]
    local marked = false
    for _, m in ipairs(r.marks) do
      if m.row == header - 1 and m.opts.virt_text then
        for _, chunk in ipairs(m.opts.virt_text) do
          marked = marked or chunk[1]:find("viewed") ~= nil
        end
      end
    end
    truthy(marked)
  end)

  it("finds comment targets", function()
    local add_row = r.file_rows[1] + 8 -- "+  return x + step"
    eq({ path = "src/app.lua", side = "RIGHT", line = 5 }, render.comment_target(r, files, add_row, add_row))
    local del_row = r.file_rows[1] + 4 -- "-function M.run(x)"
    eq({ path = "src/app.lua", side = "LEFT", line = 3 }, render.comment_target(r, files, del_row, del_row))
    eq(
      { path = "src/app.lua", side = "RIGHT", line = 5, start_side = "LEFT", start_line = 3 },
      render.comment_target(r, files, del_row, add_row)
    )
    -- From a context line down to a deleted line both ends go on the base side.
    local ctx_row = r.file_rows[1] + 3 -- " " (blank context line, old 2 / new 2)
    eq(
      { path = "src/app.lua", side = "LEFT", line = 3, start_side = "LEFT", start_line = 2 },
      render.comment_target(r, files, ctx_row, del_row)
    )
    -- From an added line down to a deleted line of a later block: start at the first base-side line.
    local mixed = diff.parse("diff --git a/m b/m\n--- a/m\n+++ b/m\n@@ -1,3 +1,3 @@\n-a\n+b\n ctx\n-c\n+d\n")
    local mr = render.render(mixed, {})
    local plus_b, minus_c = mr.file_rows[1] + 3, mr.file_rows[1] + 5
    eq(
      { path = "m", side = "LEFT", line = 3, start_side = "LEFT", start_line = 2 },
      render.comment_target(mr, mixed, plus_b, minus_c)
    )
    -- A selection starting on the hunk header snaps to the first code line.
    eq("RIGHT", render.comment_target(r, files, r.file_rows[1] + 1, add_row).side)
    local t, why = render.comment_target(r, files, r.file_rows[1] + 2, r.file_rows[2] + 2)
    eq(nil, t)
    truthy(why:find("one hunk"))
    t = render.comment_target(r, files, r.file_rows[1], r.file_rows[1])
    eq(nil, t)
  end)

  it("finds the hunk around a line", function()
    local first, last = render.hunk_range(r, r.file_rows[1] + 3)
    eq({ r.file_rows[1] + 1, r.file_rows[1] + 10 }, { first, last })
    eq(nil, (render.hunk_range(r, r.file_rows[1])))
  end)

  it("renders an empty pull request", function()
    local e = render.render({}, {})
    eq(1, #e.lines)
  end)
end)

describe("prompts", function()
  local files = parsed_fixture()
  local r = render.render(files, {})
  local pr = {
    key = "k",
    repo = "octo/app",
    number = 12,
    url = "https://github.com/octo/app/pull/12",
    title = "Add step",
    body = "Body text",
    author = "alice",
    base = "main",
    head = "feature",
    head_sha = "bbbbbbbbbbbbbbbb",
    files = files,
    raw_diff = "diff --git a/x b/x\n```inner```",
  }

  it("uses a fence longer than any backtick run", function()
    eq("```", prompts.fence("plain"))
    eq("````", prompts.fence("a ``` b"))
  end)

  it("includes the diff inline or points at the file", function()
    local inline = prompts.preamble(pr, { diff_file = "/tmp/pr.diff", inline = true })
    truthy(inline:find("# octo/app#12: Add step", 1, true))
    truthy(inline:find("````diff", 1, true))
    truthy(inline:find("No local clone", 1, true))
    truthy(inline:find("- M src/app.lua (+4 -2)", 1, true))
    local by_file = prompts.preamble(
      vim.tbl_extend("force", pr, { local_path = "/code/app" }),
      { diff_file = "/tmp/pr.diff", inline = false, updated = true }
    )
    truthy(by_file:find("/tmp/pr.diff", 1, true))
    truthy(by_file:find("was updated", 1, true))
    truthy(by_file:find("/code/app", 1, true))
    truthy(not by_file:find("inner", 1, true))
  end)

  it("describes selections", function()
    local first = r.file_rows[1] + 5
    local sel = prompts.selection(r, files, first, first + 2)
    eq("src/app.lua", sel.path)
    eq("lines 3-4 (head)", sel.side_label)
    eq({ "-  return x + 1", "+function M.run(x, step)", "+  step = step or 1" }, sel.lines)
    local del = prompts.selection(r, files, r.file_rows[3] + 2, r.file_rows[3] + 3)
    eq("deleted lines 1-2 (base)", del.side_label)
    eq(nil, prompts.selection(r, files, 99999, 99999))
    local q = prompts.question("Why?", sel)
    truthy(q:find("About `src/app.lua`, lines 3-4 (head)", 1, true))
    eq("Why?", q:sub(-4))
    eq("Plain", prompts.question("Plain", nil))
    eq("the whole file diff", prompts.file_selection(files[1]).side_label)
    truthy(prompts.file_selection(files[5]).lines[1]:find("binary"))
  end)
end)

describe("claude provider", function()
  it("creates a session first and resumes it later", function()
    config.setup({ ai = { extra_args = { "--effort", "low" } } })
    local first = claude.build_args({ session_id = "S", resume = false, cwd = "/", add_dirs = { "/d" }, message = "" })
    local s = table.concat(first, " ")
    truthy(s:find("-p --output-format stream-json --verbose --include-partial-messages", 1, true))
    truthy(s:find("--session-id S", 1, true))
    truthy(s:find("--model sonnet", 1, true))
    truthy(s:find("--allowedTools Read Grep Glob", 1, true))
    truthy(s:find("--disallowedTools Edit Write NotebookEdit Bash WebFetch WebSearch", 1, true))
    truthy(s:find("--permission-mode dontAsk", 1, true))
    truthy(s:find("--setting-sources user --strict-mcp-config", 1, true))
    truthy(not s:find("Bash(", 1, true), "no Bash rule is allowed by default")
    local suffix = "--add-dir /d --effort low"
    eq(suffix, s:sub(-#suffix))
    local again = claude.build_args({ session_id = "S", resume = true, cwd = "/", add_dirs = {}, message = "" })
    s = table.concat(again, " ")
    truthy(s:find("--resume S", 1, true) and not s:find("--session-id", 1, true) and not s:find("--add-dir", 1, true))
    config.setup({ ai = { model = false, stream = false } })
    s =
      table.concat(claude.build_args({ session_id = "S", resume = true, cwd = "/", add_dirs = {}, message = "" }), " ")
    truthy(not s:find("--model", 1, true) and not s:find("partial", 1, true))
    config.setup({ ai = { trust_project = true } })
    s =
      table.concat(claude.build_args({ session_id = "S", resume = true, cwd = "/", add_dirs = {}, message = "" }), " ")
    truthy(not s:find("--setting-sources", 1, true))
    config.setup({})
  end)

  it("parses streamed events", function()
    local text, tools, session = {}, {}, nil
    local handle, state = claude.parser({
      on_session = function(id)
        session = id
      end,
      on_text = function(t)
        text[#text + 1] = t
      end,
      on_tool = function(d)
        tools[#tools + 1] = d
      end,
    })
    handle('{"type":"system","subtype":"init","session_id":"abc"}')
    handle('{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}}')
    handle(
      '{"type":"stream_event","parent_tool_use_id":"x","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"no"}}}'
    )
    handle(
      '{"type":"assistant","message":{"content":[{"type":"text","text":"Hi"},{"type":"tool_use","name":"Grep","input":{"pattern":"foo"}}]}}'
    )
    handle("not json")
    handle('{"type":"result","is_error":false,"result":"Hi"}')
    eq("abc", session)
    eq({ "Hi" }, text)
    eq({ "Grep foo" }, tools)
    eq(true, state().saw_text)
    eq("Hi", state().result.result)
  end)

  it("describes tool calls briefly", function()
    eq("Bash git log -1…", claude.describe_tool({ name = "Bash", input = { command = "git log -1\nsecond" } }))
    eq("Task", claude.describe_tool({ name = "Task", input = { n = 1 } }))
  end)
end)

describe("repos", function()
  it("extracts owner/name from remote urls", function()
    eq("octo/app", repos.slug_from_url("git@github.com:octo/app.git"))
    eq("octo/app", repos.slug_from_url("https://github.com/Octo/App"))
    eq("octo/app", repos.slug_from_url("ssh://git@github.com/octo/app.git/"))
    eq(nil, repos.slug_from_url("not a url"))
  end)

  it("finds clones under roots, through worktrees and explicit maps", function()
    local base = vim.env.PRW_TEST_TMP .. "/roots"
    local function make_repo(dir, url)
      vim.fn.mkdir(dir .. "/.git", "p")
      util.write_file(dir .. "/.git/config", ('[core]\n\tbare = false\n[remote "origin"]\n\turl = %s\n'):format(url))
    end
    make_repo(base .. "/work/app", "git@github.com:octo/app.git")
    -- A worktree: .git is a file pointing into the main repository's .git/worktrees/x.
    make_repo(base .. "/main-lib", "https://github.com/octo/lib.git")
    vim.fn.mkdir(base .. "/main-lib/.git/worktrees/wt", "p")
    util.write_file(base .. "/main-lib/.git/worktrees/wt/commondir", "../..\n")
    vim.fn.mkdir(base .. "/deep/wt", "p")
    util.write_file(base .. "/deep/wt/.git", "gitdir: " .. base .. "/main-lib/.git/worktrees/wt\n")
    vim.fn.mkdir(base .. "/elsewhere", "p")
    config.setup({ repos = { roots = { base }, depth = 2, map = { ["Octo/Mapped"] = base .. "/elsewhere" } } })
    repos.reset()
    eq(base .. "/work/app", repos.find("octo/app"))
    eq("octo/lib", repos.slug_from_url(repos.remote_urls(base .. "/deep/wt")[1]))
    eq(base .. "/elsewhere", repos.find("octo/mapped"))
    eq(nil, repos.find("octo/none"))
    config.setup({})
    repos.reset()
  end)
end)

describe("chat format", function()
  it("renders the transcript as markdown", function()
    local chat = require("pr-walkthrough.ui.chat")
    local lines = chat.format({
      { role = "user", text = "Why?" },
      { role = "assistant", text = "Because" },
      { role = "tool", text = "Read a.lua" },
      { role = "assistant", text = "Done" },
      { role = "error", text = "boom" },
    }, true)
    eq({
      "## You",
      "Why?",
      "",
      "## Claude",
      "Because",
      "",
      "> ⚙ Read a.lua",
      "",
      "Done",
      "",
      "> **Error:** boom",
      "",
      "_thinking…_",
    }, lines)
  end)
end)

describe("list format", function()
  it("groups by reason with a header per group", function()
    local list = require("pr-walkthrough.ui.list")
    local items = gh.merge_search({
      review_requested = vim.json.decode(fixture("search_review.json")),
      assigned = vim.json.decode(fixture("search_assigned.json")),
      authored = vim.json.decode(fixture("search_authored.json")),
    })
    local lines, rows = list.format(items, 120)
    eq("Review requested (1)", lines[1])
    truthy(lines[2]:find("octo/app") and lines[2]:find("#12") and lines[2]:find("Add step to run"))
    truthy(lines[2]:find("assigned", 1, true))
    eq("Assigned to you (1)", lines[4])
    truthy(lines[5]:find("draft", 1, true))
    eq("Created by you (2)", lines[7])
    eq(12, rows[2].number)
    eq(nil, rows[1])
    local empty = list.format({}, 80)
    eq(1, #empty)
  end)
end)
