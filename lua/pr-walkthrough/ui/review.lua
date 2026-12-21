--- Pull request view: a tab with the changed files on the left and the whole diff on the right.
local config = require("pr-walkthrough.config")
local util = require("pr-walkthrough.util")
local gh = require("pr-walkthrough.gh")
local drafts = require("pr-walkthrough.drafts")
local render = require("pr-walkthrough.render")
local repos = require("pr-walkthrough.repos")
local prompts = require("pr-walkthrough.ai.prompts")
local chat = require("pr-walkthrough.ui.chat")
local float = require("pr-walkthrough.ui.float")

local M = {}

local NS = vim.api.nvim_create_namespace("pr-walkthrough-diff")
local NS_FILES = vim.api.nvim_create_namespace("pr-walkthrough-files")

---@class PrwView
---@field repo string
---@field number integer
---@field tab integer
---@field diff_buf integer
---@field files_buf integer
---@field data table|nil gh pr view JSON
---@field pr PrwPr|nil
---@field files PrwFile[]
---@field comments table[]
---@field threads table<integer, PrwThreadState> review thread states by the id of each thread's first comment
---@field threads_err string|nil why the thread states could not be loaded
---@field resolving table<integer, boolean>|nil first comment ids of threads being resolved or unresolved
---@field rendered PrwRendered|nil
---@field viewed table<string, boolean>
---@field viewed_sync table<string, PrwViewedSync> toggles GitHub's answer may not reflect yet
---@field sync_errors table<"load"|"save", string> last viewed-sync errors shown, so a repeat stays quiet
---@field file_rows table<integer, integer> files panel line -> file index
---@field merge_base string|nil
---@field loading boolean
---@field load_gen integer|nil
---@field rendered_files PrwFile[]|nil files the current rendering was built from
---@field drafts PrwDraft[]|nil comments of the pending review, not yet sent to GitHub
---@field drafts_key string|nil pull request the drafts were loaded for

---@class PrwViewedSync
---@field want boolean state wanted on GitHub
---@field busy boolean a call is running
---@field saved_gen integer|nil load_gen when the call for `want` succeeded; loads started later include it

---@type table<integer, PrwView> keyed by diff and files buffer
local views = {}

--- Pull requests (drafts keys) whose review with pending comments is being sent, across all views.
---@type table<string, boolean>
local submitting = {}

---@return PrwView|nil
function M.current()
  return views[vim.api.nvim_get_current_buf()]
end

--- View of a buffer (for foldexpr and tests).
---@param buf integer
---@return PrwView|nil
function M.view_of(buf)
  return views[buf]
end

local function win_of(buf)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(win) == buf then
      return win
    end
  end
  return nil
end

---@param lnum integer
---@return string
function M.foldexpr(lnum)
  local v = views[vim.api.nvim_get_current_buf()]
  local info = v and v.rendered and v.rendered.rows[lnum]
  if not info then
    return "0"
  end
  if info.type == "file" then
    return ">1"
  elseif info.type == "blank" then
    return "0"
  end
  return "1"
end

-- Files panel ---------------------------------------------------------------

local function draw_files(v)
  local buf = v.files_buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local width = config.options.ui.files_width - 1
  local lines, hls = {}, {}
  local function add(text, hl)
    lines[#lines + 1] = text
    if hl then
      hls[#hls + 1] = { #lines - 1, hl }
    end
  end
  v.file_rows = {}
  local d = v.data
  if not d then
    add(("%s#%d"):format(v.repo or "?", v.number), "PrwTitle")
    add(v.loading and "Loading…" or "Not loaded", "PrwMeta")
    util.set_lines(buf, lines)
    return
  end
  add(util.fit(("%s#%d"):format(v.repo, v.number), width), "PrwRepo")
  -- Wrap the title at word boundaries over at most three lines.
  local wrapped = util.wrap(d.title or "", width)
  for i = 1, math.min(3, #wrapped) do
    local part = wrapped[i]
    if i == 3 and #wrapped > 3 then
      part = util.fit(table.concat(vim.list_slice(wrapped, 3), " "), width)
    end
    add(part, "PrwTitle")
  end
  add(util.fit(("@%s%s"):format(d.author and d.author.login or "?", d.isDraft and " · draft" or ""), width), "PrwMeta")
  add(util.fit(("%s ← %s"):format(d.baseRefName or "?", d.headRefName or "?"), width), "PrwMeta")
  local decision = ({
    APPROVED = "✓ approved",
    CHANGES_REQUESTED = "✗ changes requested",
    REVIEW_REQUIRED = "review required",
  })[d.reviewDecision or ""] or "no review decision"
  add(
    decision,
    d.reviewDecision == "APPROVED" and "PrwAddText"
      or d.reviewDecision == "CHANGES_REQUESTED" and "PrwDeleteText"
      or "PrwMeta"
  )
  local local_path = v.pr and v.pr.local_path
  add(
    util.fit("local: " .. (local_path and vim.fn.fnamemodify(local_path, ":~") or "not found"), width),
    local_path and "PrwMeta" or "PrwInfo"
  )
  local pending, older = v.drafts and #v.drafts or 0, 0
  for _, dr in ipairs(v.drafts or {}) do
    if v.pr and dr.commit_id ~= v.pr.head_sha then
      older = older + 1
    end
  end
  if pending > 0 then
    local key = config.options.keymaps.pr.review
    add(
      util.fit(
        ("✎ %d pending comment%s · %s submits"):format(
          pending,
          pending == 1 and "" or "s",
          key or ":PRWalkthrough review"
        ),
        width
      ),
      "PrwPending"
    )
    if older > 0 then
      add(util.fit(("  %d on an older commit"):format(older), width), "PrwPending")
    end
  end
  add("")
  local adds, dels = 0, 0
  for _, f in ipairs(v.files) do
    adds, dels = adds + f.additions, dels + f.deletions
  end
  add(("Files (%d)  +%d -%d"):format(#v.files, adds, dels), "PrwSection")
  for i, f in ipairs(v.files) do
    local mark = v.viewed[f.path] and "✓" or " "
    local stats = (" +%d -%d"):format(f.additions, f.deletions)
    local icon = render.STATUS_ICON[f.status] or "M"
    local path_w = math.max(8, width - 4 - #stats)
    local path = f.path
    if vim.fn.strdisplaywidth(path) > path_w then
      path = "…" .. vim.fn.strcharpart(path, vim.fn.strchars(path) - path_w + 1)
    end
    add(("%s %s %s%s"):format(mark, icon, util.fit(path, path_w), stats))
    v.file_rows[#lines] = i
    hls[#hls + 1] = { #lines - 1, v.viewed[f.path] and "PrwViewed" or ("PrwStatus" .. icon) }
  end
  util.set_lines(buf, lines)
  vim.api.nvim_buf_clear_namespace(buf, NS_FILES, 0, -1)
  for _, h in ipairs(hls) do
    vim.api.nvim_buf_set_extmark(buf, NS_FILES, h[1], 0, { line_hl_group = h[2] })
  end
end

-- Diff buffer ---------------------------------------------------------------

---@param v PrwView
---@param reopen string|nil path of a file whose fold must be opened
local function draw_diff(v, reopen)
  local buf = v.diff_buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if not v.data then
    util.set_lines(buf, { v.loading and "Loading pull request…" or "" })
    return
  end
  local win = win_of(buf)
  local cursor = win and vim.api.nvim_win_get_cursor(win)
  -- Remember which files the user folded, by path, so a redraw keeps them folded.
  local folded = {}
  if win and v.rendered and v.rendered_files then
    vim.api.nvim_win_call(win, function()
      for i, f in ipairs(v.rendered_files) do
        local row = v.rendered.file_rows[i]
        if row and vim.fn.foldclosed(row) ~= -1 then
          folded[f.path] = true
        end
      end
    end)
  end
  if reopen then
    folded[reopen] = nil
  end
  local r = render.render(v.files, {
    comments = config.options.ui.show_comments and v.comments or nil,
    threads = v.threads,
    pending = v.drafts,
    head = v.pr and v.pr.head_sha,
    viewed = v.viewed,
    age = util.age,
  })
  v.rendered = r
  v.rendered_files = v.files
  util.set_lines(buf, r.lines)
  vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
  for _, m in ipairs(r.marks) do
    pcall(vim.api.nvim_buf_set_extmark, buf, NS, m.row, 0, m.opts)
  end
  if config.options.ui.syntax then
    local ok, err = pcall(require("pr-walkthrough.ui.syntax").apply, buf, NS, r, v.files)
    if not ok then
      util.warn("Syntax highlighting failed: " .. tostring(err))
    end
  end
  if win then
    vim.api.nvim_win_call(win, function()
      vim.cmd("normal! zX")
      for i, f in ipairs(v.files) do
        if (v.viewed[f.path] or folded[f.path]) and r.file_rows[i] then
          pcall(vim.cmd, r.file_rows[i] .. "foldclose")
        end
      end
    end)
    if cursor then
      cursor[1] = math.min(cursor[1], #r.lines)
      pcall(vim.api.nvim_win_set_cursor, win, cursor)
    end
  end
end

local function redraw(v)
  draw_files(v)
  draw_diff(v)
end

-- Selection helpers -----------------------------------------------------------

--- Visual range in the current window, then leave visual mode.
local function visual_range()
  local a, b = vim.fn.line("v"), vim.fn.line(".")
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  if a > b then
    a, b = b, a
  end
  return a, b
end

--- File index under the cursor of either panel.
local function file_under_cursor(v)
  local buf = vim.api.nvim_get_current_buf()
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  if buf == v.files_buf then
    return v.file_rows[lnum]
  end
  return v.rendered and render.file_at(v.rendered, lnum)
end

--- What a question is about: the visual range, else the hunk under the cursor, else the file.
---@param v PrwView
---@param range {integer, integer}|nil
---@return PrwSelection|nil
local function resolve_selection(v, range)
  if not v.rendered then
    return nil
  end
  if vim.api.nvim_get_current_buf() == v.diff_buf then
    if range then
      return prompts.selection(v.rendered, v.files, range[1], range[2])
    end
    local lnum = vim.api.nvim_win_get_cursor(0)[1]
    local first, last = render.hunk_range(v.rendered, lnum)
    if first then
      return prompts.selection(v.rendered, v.files, first, last)
    end
  end
  local fi = file_under_cursor(v)
  if fi then
    return prompts.file_selection(v.files[fi])
  end
  return nil
end

local function ready(v)
  if not v or not v.pr then
    util.warn("The pull request is still loading")
    return false
  end
  return true
end

-- Actions -------------------------------------------------------------------

local actions = {}

function actions.jump(v)
  local fi = file_under_cursor(v)
  if not fi or not v.rendered then
    return
  end
  local win = win_of(v.diff_buf)
  if win then
    vim.api.nvim_set_current_win(win)
    local row = v.rendered.file_rows[fi]
    vim.api.nvim_win_set_cursor(win, { row, 0 })
    pcall(vim.cmd, row .. "foldopen")
    vim.cmd("normal! zt")
  end
end

local function jump_rows(rows, forward)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local target
  if forward then
    for _, r in ipairs(rows) do
      if r > lnum then
        target = r
        break
      end
    end
  else
    for i = #rows, 1, -1 do
      if rows[i] < lnum then
        target = rows[i]
        break
      end
    end
  end
  if target then
    vim.api.nvim_win_set_cursor(0, { target, 0 })
  end
end

local function file_row_list(v)
  local rows = {}
  for i = 1, #v.files do
    rows[#rows + 1] = v.rendered.file_rows[i]
  end
  return rows
end

function actions.next_file(v)
  if v.rendered and vim.api.nvim_get_current_buf() == v.diff_buf then
    jump_rows(file_row_list(v), true)
    vim.cmd("normal! zt")
  end
end

function actions.prev_file(v)
  if v.rendered and vim.api.nvim_get_current_buf() == v.diff_buf then
    jump_rows(file_row_list(v), false)
    vim.cmd("normal! zt")
  end
end

function actions.next_hunk(v)
  if v.rendered and vim.api.nvim_get_current_buf() == v.diff_buf then
    jump_rows(v.rendered.hunk_rows, true)
  end
end

function actions.prev_hunk(v)
  if v.rendered and vim.api.nvim_get_current_buf() == v.diff_buf then
    jump_rows(v.rendered.hunk_rows, false)
  end
end

local SYNC_FAILED = {
  load = "Could not load viewed files from GitHub",
  save = "Could not save viewed files on GitHub (kept in this session)",
}

--- Report a failed viewed sync once; the same error again (offline, missing scope) stays quiet.
---@param v PrwView
---@param kind "load"|"save"
---@param err string
local function sync_failed(v, kind, err)
  if views[v.diff_buf] ~= v or v.sync_errors[kind] == err then
    return -- closed, or already shown
  end
  v.sync_errors[kind] = err
  util.warn(SYNC_FAILED[kind] .. ": " .. err)
end

--- Save the viewed state of a file on GitHub. One call per file at a time: a toggle made while a call
--- runs is sent when it ends, so GitHub ends up with the last state. The entry stays in viewed_sync,
--- so the local state wins over a load's answer, until a load that started after the save succeeded
--- (see load). After a failure it stays until the file is toggled again.
---@param v PrwView
---@param path string
local function sync_viewed(v, path)
  local s = v.viewed_sync[path]
  if not s or s.busy then
    return
  end
  local want = s.want
  s.busy = true
  gh.set_viewed(v.data and v.data.id, path, want, function(err)
    s.busy = false
    if v.viewed_sync[path] ~= s then
      return
    end
    if s.want ~= want then
      return sync_viewed(v, path)
    end
    if err then
      return sync_failed(v, "save", err)
    end
    v.sync_errors.save = nil
    s.saved_gen = v.load_gen or 0
  end)
end

function actions.toggle_viewed(v)
  local fi = file_under_cursor(v)
  if not fi then
    return
  end
  local path = v.files[fi].path
  v.viewed[path] = not v.viewed[path] or nil
  local s = v.viewed_sync[path] or { busy = false }
  s.want, s.saved_gen = v.viewed[path] == true, nil
  v.viewed_sync[path] = s
  sync_viewed(v, path)
  draw_files(v)
  draw_diff(v, not v.viewed[path] and path or nil)
  if v.viewed[path] and vim.api.nvim_get_current_buf() == v.diff_buf then
    -- Move on to the next file, like the "Viewed" checkbox on GitHub.
    local next_row = v.rendered.file_rows[fi + 1]
    if next_row then
      vim.api.nvim_win_set_cursor(0, { next_row, 0 })
    end
  end
end

--- Head-side line to open for the cursor position.
local function head_line_at(v)
  if vim.api.nvim_get_current_buf() ~= v.diff_buf then
    return 1
  end
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local info = v.rendered.rows[lnum]
  if not info or not info.hunk then
    return 1
  end
  local hunk = v.files[info.file].hunks[info.hunk]
  if info.dl and info.dl.new then
    return info.dl.new
  end
  -- Deleted line or hunk header: the next head-side line of the hunk.
  local seen = info.type == "hunk"
  for _, dl in ipairs(hunk.lines) do
    if dl == info.dl then
      seen = true
    elseif seen and dl.new then
      return dl.new
    end
  end
  return math.max(1, hunk.new_start)
end

local function open_scratch_file(name, path, content)
  local buf = util.scratch(name)
  util.set_lines(buf, vim.split((content or ""):gsub("\n$", ""), "\n", { plain = true }))
  vim.bo[buf].readonly = true
  local ft = vim.filetype.match({ filename = path, buf = buf })
  if ft then
    vim.bo[buf].filetype = ft
  end
  return buf
end

--- Content of a file at a commit, from the local clone when it has the commit, else from GitHub.
local function fetch_content(v, sha, path, cb)
  local local_path = v.pr.local_path
  local function remote()
    gh.file_content(v.repo, sha, path, cb)
  end
  if not local_path then
    return remote()
  end
  util.system({ "git", "-C", local_path, "show", sha .. ":" .. path }, nil, function(res)
    if res.code == 0 then
      return cb(nil, res.stdout)
    end
    remote()
  end)
end

function actions.open_local(v)
  if not ready(v) then
    return
  end
  local fi = file_under_cursor(v)
  if not fi then
    return util.warn("Put the cursor on a file")
  end
  local f = v.files[fi]
  local line = head_line_at(v)
  local local_path = v.pr.local_path
  if f.status == "deleted" then
    return util.warn(("%s is deleted in this pull request; use gd to see its old content"):format(f.path))
  end
  local abs = local_path and vim.fs.joinpath(local_path, f.path)
  if abs and not vim.uv.fs_stat(abs) then
    util.notify(("%s is not in the local clone (it may be on another branch); fetching it from GitHub"):format(f.path))
    abs = nil
  end
  if abs then
    vim.cmd.tabedit(vim.fn.fnameescape(abs))
    pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
    vim.cmd("normal! zz")
    local head = vim.system({ "git", "-C", local_path, "rev-parse", "HEAD" }, { text = true }):wait()
    if head.code == 0 and vim.trim(head.stdout) ~= v.pr.head_sha then
      util.warn(
        "The local clone is not at the pull request's head commit; its content can differ from the diff. "
          .. "Use :PRWalkthrough checkout to check the pull request out."
      )
    end
    return
  end
  if not local_path then
    util.notify(("No local clone of %s; fetching %s from GitHub"):format(v.repo, f.path))
  end
  gh.file_content(v.repo, v.pr.head_sha, f.path, function(err, content)
    if err then
      return util.error("Could not fetch " .. f.path .. ": " .. err)
    end
    vim.cmd.tabnew()
    local name = ("prw://%s@%s/%s"):format(v.repo, v.pr.head_sha:sub(1, 7), f.path)
    local buf = open_scratch_file(name, f.path, content)
    vim.api.nvim_win_set_buf(0, buf)
    pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
  end)
end

function actions.side_by_side(v)
  if not ready(v) then
    return
  end
  local fi = file_under_cursor(v)
  if not fi then
    return util.warn("Put the cursor on a file")
  end
  local f = v.files[fi]
  local function with_base(cb)
    if v.merge_base then
      return cb(v.merge_base)
    end
    gh.merge_base(v.repo, v.data.baseRefOid, v.data.headRefOid, function(err, sha)
      if err then
        util.warn("Could not find the merge base (" .. err .. "); comparing with the base branch head")
        sha = v.data.baseRefOid
      end
      v.merge_base = sha
      cb(sha)
    end)
  end
  with_base(function(base_sha)
    local results, pending = {}, 2
    local function finish()
      pending = pending - 1
      if pending > 0 then
        return
      end
      if results.err then
        return util.error("Could not load file content: " .. results.err)
      end
      vim.cmd.tabnew()
      local old_buf =
        open_scratch_file(("prw://%s@%s/%s"):format(v.repo, base_sha:sub(1, 7), f.old_path), f.old_path, results.old)
      vim.api.nvim_win_set_buf(0, old_buf)
      vim.cmd.diffthis()
      vim.cmd("rightbelow vsplit")
      local new_buf =
        open_scratch_file(("prw://%s@%s/%s"):format(v.repo, v.pr.head_sha:sub(1, 7), f.path), f.path, results.new)
      vim.api.nvim_win_set_buf(0, new_buf)
      vim.cmd.diffthis()
      pcall(vim.api.nvim_win_set_cursor, 0, { head_line_at(v), 0 })
    end
    local function load(side, sha, path, skip)
      if skip then
        results[side] = ""
        return finish()
      end
      fetch_content(v, sha, path, function(err, content)
        if err then
          results.err = results.err or err
        end
        results[side] = content or ""
        finish()
      end)
    end
    load("old", base_sha, f.old_path, f.status == "added")
    load("new", v.pr.head_sha, f.path, f.status == "deleted")
  end)
end

local load

local function plural(n, word)
  return ("%d %s%s"):format(n, word, n == 1 and "" or "s")
end

--- Change the pending comments of a pull request. The file on disk is the source of truth: it is read
--- again and the change is applied to it, so two views (or two editors) never drop each other's drafts.
---@param v PrwView
---@param fn fun(list: PrwDraft[])
---@return boolean saved
local function change_drafts(v, fn)
  local list, ok, err = drafts.update(v.drafts_key, fn)
  v.drafts = list
  if not ok then
    util.warn("Could not save the pending comments: " .. tostring(err))
  end
  redraw(v)
  return ok
end

local function remove_draft_ids(list, ids)
  for i = #list, 1, -1 do
    if ids[list[i].id] then
      table.remove(list, i)
    end
  end
end

local function review_hint()
  local key = config.options.keymaps.pr.review
  return key and (key .. " submits the review") or ":PRWalkthrough review submits it"
end

local function busy(v)
  if submitting[v.drafts_key or ""] then
    util.warn("A review is being submitted; try again when it is done")
    return true
  end
  return false
end

--- Post a comment on its own, right away.
local function post_single(v, target, where, ctx)
  -- The line numbers belong to the diff on screen; post them against that commit even after a reload.
  local commit_id = v.pr.head_sha
  float.input({
    title = "Comment on " .. where,
    context = ctx,
    on_submit = function(text, reopen)
      if text == "" then
        return util.warn("Empty comment not posted")
      end
      gh.add_comment(v.repo, v.number, commit_id, target, text, function(err)
        if err then
          return reopen("Comment not posted: " .. err)
        end
        util.notify("Comment posted on " .. where)
        -- A full reload supersedes any reload in flight that fetched comments before this one.
        load(v)
      end)
    end,
  })
end

--- Add a comment to the pending review.
local function add_draft(v, target, where, ctx)
  -- Like a posted comment, a draft refers to the diff on screen when it was written.
  local commit_id, files = v.pr.head_sha, v.files
  float.input({
    title = "Pending comment on " .. where,
    context = ctx,
    on_submit = function(text, reopen)
      if text == "" then
        return util.warn("Empty comment not added")
      end
      local saved = change_drafts(v, function(list)
        table.insert(list, drafts.new(target, text, commit_id, files))
      end)
      if not saved then
        return reopen()
      end
      util.notify(
        ("Pending comment added on %s (%s; %s)"):format(where, plural(#v.drafts, "pending comment"), review_hint())
      )
    end,
  })
end

local function delete_draft(v, id)
  if busy(v) then
    return
  end
  local before = #drafts.load(v.drafts_key)
  change_drafts(v, function(list)
    remove_draft_ids(list, { [id] = true })
  end)
  if #v.drafts < before then
    util.notify("Pending comment deleted")
  end
end

--- Change the text of a pending comment; an empty text deletes it.
local function edit_draft(v, draft, ctx)
  if busy(v) then
    return
  end
  float.input({
    title = ("Edit pending comment on %s (empty deletes it)"):format(drafts.where(draft)),
    context = ctx,
    initial = draft.body,
    on_submit = function(text, reopen)
      if submitting[v.drafts_key] then
        return reopen("A review is being submitted; try again when it is done")
      end
      if text == "" then
        return delete_draft(v, draft.id)
      end
      local found = false
      change_drafts(v, function(list)
        for _, d in ipairs(list) do
          if d.id == draft.id then
            d.body, found = text, true
          end
        end
      end)
      if not found then
        -- Submitted or discarded meanwhile: keep the text as a new pending comment rather than losing it.
        change_drafts(v, function(list)
          local d = vim.deepcopy(draft)
          d.id, d.body = util.uuid(), text
          table.insert(list, d)
        end)
        util.warn(
          "That pending comment was already sent with a review (or discarded); your text is kept as a new pending "
            .. "comment, which would be posted again: delete it if the posted one is enough"
        )
      end
    end,
  })
end

local function snippet(text)
  local first = vim.split(text, "\n", { plain = true })[1]
  if vim.fn.strchars(first) > 50 then
    return vim.fn.strcharpart(first, 0, 49) .. "…"
  end
  return first
end

local function draft_label(v, d)
  local old = v.pr and d.commit_id ~= v.pr.head_sha and " (older commit)" or ""
  return ("%s · %s%s"):format(drafts.where(d), snippet(d.body), old)
end

--- Edit or delete one pending comment.
local function draft_menu(v, d, ctx)
  vim.ui.select({ "edit", "delete" }, {
    prompt = draft_label(v, d),
    format_item = function(item)
      return item == "edit" and "Edit" or "Delete"
    end,
  }, function(choice)
    if choice == "edit" then
      edit_draft(v, d, ctx)
    elseif choice == "delete" then
      delete_draft(v, d.id)
    end
  end)
end

--- Every pending comment, including those not on a line of the current diff.
local function manage_drafts(v)
  vim.ui.select(v.drafts, {
    prompt = "Pending comments",
    format_item = function(d)
      return draft_label(v, d)
    end,
  }, function(d)
    if d then
      draft_menu(v, d, nil)
    end
  end)
end

local function comment(v, range)
  if not ready(v) then
    return
  end
  if vim.api.nvim_get_current_buf() ~= v.diff_buf then
    return util.warn("Comment from the diff window")
  end
  local first, last
  if range then
    first, last = range[1], range[2]
  else
    first = vim.api.nvim_win_get_cursor(0)[1]
    last = first
  end
  local target, why = render.comment_target(v.rendered, v.files, first, last)
  if not target then
    return util.warn(why or "cannot comment here")
  end
  local where = drafts.where(target)
  local ctx = {}
  for l = first, last do
    ctx[#ctx + 1] = v.rendered.lines[l]
  end
  if config.options.review.comment_mode == "single" then
    return post_single(v, target, where, ctx)
  end
  local existing = not range and v.rendered.pending_rows[first]
  if not existing or #existing == 0 then
    return add_draft(v, target, where, ctx)
  end
  -- The line already has pending comments: edit or delete one of them, or add another.
  local items = {}
  for _, d in ipairs(existing) do
    items[#items + 1] = { kind = "edit", draft = d }
    items[#items + 1] = { kind = "delete", draft = d }
  end
  items[#items + 1] = { kind = "new" }
  vim.ui.select(items, {
    prompt = "Pending comment on " .. where,
    format_item = function(item)
      if item.kind == "new" then
        return "Add another comment"
      end
      return ("%s: %s"):format(item.kind == "edit" and "Edit" or "Delete", snippet(item.draft.body))
    end,
  }, function(item)
    if not item then
      return
    elseif item.kind == "new" then
      add_draft(v, target, where, ctx)
    elseif item.kind == "edit" then
      edit_draft(v, item.draft, ctx)
    else
      delete_draft(v, item.draft.id)
    end
  end)
end

function actions.comment(v)
  comment(v, nil)
end

-- Review threads ----------------------------------------------------------------

local function thread_where(root)
  if root.subject_type == "file" or root.line == nil then
    return root.path or "?"
  end
  return ("%s:%d"):format(root.path or "?", root.line)
end

local function thread_label(v, thread)
  local root = thread[1]
  local first = vim.split(vim.trim(root.body or ""), "\r?\n")[1] or ""
  local state = v.threads and v.threads[root.id]
  return ("@%s: %s · %d comment%s%s"):format(
    root.user and root.user.login or "?",
    (util.fit(first, 50):gsub("%s+$", "")),
    #thread,
    #thread == 1 and "" or "s",
    state and state.resolved and " · resolved" or ""
  )
end

--- The thread's comments as read-only context above the editor, newest last.
local function thread_context(thread)
  local lines = {}
  for _, c in ipairs(thread) do
    lines[#lines + 1] = ("@%s · %s"):format(c.user and c.user.login or "?", util.age(c.created_at))
    for _, l in ipairs(vim.split(vim.trim(c.body or ""), "\r?\n")) do
      lines[#lines + 1] = "  " .. l
    end
  end
  return lines
end

--- Call cb with the review thread under the cursor, asking which one when the line has several.
---@param v PrwView
---@param prompt string
---@param cb fun(thread: table[])
local function with_thread(v, prompt, cb)
  if not ready(v) then
    return
  end
  if not config.options.ui.show_comments then
    return util.warn("Review comments are hidden (ui.show_comments = false)")
  end
  if vim.api.nvim_get_current_buf() ~= v.diff_buf then
    return util.warn("Put the cursor in the diff, on a line with review comments under it")
  end
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local threads = v.rendered and v.rendered.threads[lnum]
  if not threads or #threads == 0 then
    return util.warn("No review thread on this line; put the cursor on a line with comments under it")
  end
  if #threads == 1 then
    return cb(threads[1])
  end
  vim.ui.select(threads, {
    prompt = prompt,
    format_item = function(thread)
      return thread_label(v, thread)
    end,
  }, function(choice)
    if choice then
      cb(choice)
    end
  end)
end

function actions.reply(v)
  with_thread(v, "Reply to which thread?", function(thread)
    local root = thread[1]
    local state = v.threads and v.threads[root.id]
    if state and not state.can_reply then
      return util.warn("You cannot reply to this thread (it may be locked)")
    end
    local where = thread_where(root)
    float.input({
      title = ("Reply to @%s on %s"):format(root.user and root.user.login or "?", where),
      context = thread_context(thread),
      -- Comments are prose; the latest ones, which the reply answers, matter most.
      context_wrap = true,
      context_tail = true,
      on_submit = function(text, reopen)
        if text == "" then
          return util.warn("Empty reply not posted")
        end
        gh.reply(v.repo, v.number, root.id, text, function(err)
          if err then
            return reopen("Reply not posted: " .. err)
          end
          util.notify("Reply posted on " .. where)
          load(v)
        end)
      end,
    })
  end)
end

function actions.resolve(v)
  with_thread(v, "Resolve or unresolve which thread?", function(thread)
    local root = thread[1]
    local state = v.threads and v.threads[root.id]
    if not state then
      if v.threads_err then
        return util.warn("The state of review threads could not be loaded: " .. v.threads_err)
      end
      return util.warn("This thread is not known yet; reload the pull request and try again")
    end
    local resolve = not state.resolved
    local verb = resolve and "resolve" or "unresolve"
    if (resolve and not state.can_resolve) or (not resolve and not state.can_unresolve) then
      return util.warn(("You do not have permission to %s this thread"):format(verb))
    end
    local where = thread_where(root)
    v.resolving = v.resolving or {}
    if v.resolving[root.id] then
      return util.notify(("The thread on %s is already being updated"):format(where))
    end
    v.resolving[root.id] = true
    gh.set_thread_resolved(state.id, resolve, function(err, new_state)
      v.resolving[root.id] = nil
      if err then
        return util.error(("Could not %s the thread on %s: %s"):format(verb, where, err))
      end
      util.notify(("Thread on %s %s"):format(where, new_state.resolved and "resolved" or "unresolved"))
      -- A load may have finished meanwhile and replaced the table. The permissions change with the
      -- resolved state (GitHub allows resolving only unresolved threads and vice versa), so take them all.
      v.threads[root.id] = new_state
      if v.loading then
        -- The load in flight may have fetched the old state; a new one supersedes it.
        return load(v)
      end
      draw_diff(v)
    end)
  end)
end

function load(v)
  -- Every load builds into locals and swaps them in at once; a newer load makes older ones stale.
  v.load_gen = (v.load_gen or 0) + 1
  local gen = v.load_gen
  v.loading = true
  redraw(v)
  gh.view(v.repo, v.number, function(err, data)
    if gen ~= v.load_gen then
      return
    end
    if err then
      v.loading = false
      if v.data then
        util.error("Could not reload the pull request: " .. err)
      else
        util.set_lines(v.diff_buf, { "Could not load the pull request: " .. err })
      end
      return
    end
    local repo = gh.repo_from_url(data.url) or v.repo
    local files, raw, comments = {}, "", v.comments
    local remote_viewed
    local threads, threads_err = v.threads, v.threads_err
    local show_comments = config.options.ui.show_comments
    -- diff and viewed state, plus review comments and threads when they are shown
    local pending = show_comments and 4 or 2
    local function finish()
      pending = pending - 1
      if pending > 0 or gen ~= v.load_gen then
        return
      end
      if v.repo ~= repo then
        v.repo = repo
        pcall(vim.api.nvim_buf_set_name, v.diff_buf, ("prw://pr/%s/%d"):format(repo, v.number))
      end
      v.loading = false
      v.data, v.files, v.raw_diff, v.comments = data, files, raw, comments
      if remote_viewed then
        -- GitHub's state, except files toggled here that this answer may predate: not saved yet, or
        -- saved after this load started.
        for path, s in pairs(v.viewed_sync) do
          if s.saved_gen and s.saved_gen < gen then
            v.viewed_sync[path] = nil
          else
            remote_viewed[path] = s.want or nil
          end
        end
        v.viewed = remote_viewed
      end
      v.threads, v.threads_err = threads, threads_err
      local drafts_key = data.url or ("%s#%d"):format(repo, v.number)
      local first_load = v.drafts_key ~= drafts_key
      v.drafts_key = drafts_key
      v.drafts = drafts.load(drafts_key)
      local head = data.headRefOid or ""
      for _, d in ipairs(v.drafts) do
        if d.commit_id ~= head then
          -- New commits: keep the drafts whose lines did not change on the new head.
          v.drafts = drafts.update(drafts_key, function(list)
            drafts.reanchor(list, head, files)
          end)
          break
        end
      end
      if first_load then
        if #v.drafts > 0 then
          util.notify(
            ("%s restored from an earlier session; %s"):format(plural(#v.drafts, "pending comment"), review_hint())
          )
        end
      end
      v.pr = {
        key = data.url,
        repo = repo,
        number = v.number,
        url = data.url,
        title = data.title or "",
        body = data.body or "",
        author = data.author and data.author.login or "",
        base = data.baseRefName or "",
        head = data.headRefName or "",
        head_sha = data.headRefOid or "",
        files = files,
        raw_diff = raw,
        local_path = repos.find(repo),
      }
      chat.update_pr(v.pr)
      redraw(v)
    end
    gh.diff(repo, v.number, function(derr, f, r)
      if derr then
        util.error("Could not load the diff: " .. derr)
      else
        files, raw = f or {}, r or ""
      end
      finish()
    end)
    gh.viewed_files(data.id, function(verr, viewed)
      if gen ~= v.load_gen then
        return
      elseif verr then
        sync_failed(v, "load", verr)
      else
        v.sync_errors.load = nil
        remote_viewed = viewed
      end
      finish()
    end)
    if show_comments then
      gh.review_comments(repo, v.number, function(cerr, c)
        if cerr then
          util.warn("Could not load review comments: " .. cerr)
        else
          comments = c or {}
        end
        finish()
      end)
      gh.review_threads(repo, v.number, function(terr, t)
        if terr then
          threads_err = terr
          util.warn("Could not load the resolved state of review threads: " .. terr)
        else
          threads, threads_err = t or {}, nil
        end
        finish()
      end)
    end
  end)
end

function actions.refresh(v)
  v.merge_base = nil
  load(v)
end

--- Submit a review without pending comments.
local function submit_plain(v, choice)
  local ev = gh.REVIEW_EVENTS[choice]
  float.input({
    title = ("%s %s#%d%s"):format(ev.label, v.repo, v.number, ev.body_required and "" or " (message optional)"),
    on_submit = function(text, reopen)
      if ev.body_required and text == "" then
        return util.warn(ev.label .. " needs a message; review not submitted")
      end
      gh.review(v.repo, v.number, choice, text, function(err)
        if err then
          return reopen("Review not submitted: " .. err)
        end
        util.notify(("Review submitted: %s"):format(ev.label))
        load(v)
      end)
    end,
  })
end

--- The pending comments that can go into one review: one review refers to one commit. Those on the head
--- commit when there are any, else those of the commit of the newest draft.
---@return PrwDraft[] batch, integer left number of drafts that stay pending
local function review_batch(v, list)
  local commit
  for _, d in ipairs(list) do
    if d.commit_id == v.pr.head_sha then
      commit = d.commit_id
      break
    end
  end
  if not commit then
    local newest
    for _, d in ipairs(list) do
      if not newest or d.created_at >= newest.created_at then
        newest = d
      end
    end
    commit = newest and newest.commit_id
  end
  local batch = vim.tbl_filter(function(d)
    return d.commit_id == commit
  end, list)
  return batch, #list - #batch
end

--- Submit a review together with the pending comments, in one request.
local function submit_with_drafts(v, choice)
  local ev = gh.REVIEW_EVENTS[choice]
  local batch, left = review_batch(v, v.drafts)
  if left > 0 then
    local msg = (
      "%s written on another commit, on lines that changed since. A review refers to one commit: "
      .. "send the other %s now and keep %s pending?"
    ):format(
      left == 1 and "1 pending comment was" or ("%d pending comments were"):format(left),
      plural(#batch, "comment"),
      left == 1 and "that one" or "those"
    )
    if vim.fn.confirm(msg, "&Send\n&Cancel", 2) ~= 1 then
      return
    end
  end
  local needs_body = choice == "request_changes"
  float.input({
    title = ("%s %s#%d with %s%s"):format(
      ev.label,
      v.repo,
      v.number,
      plural(#batch, "pending comment"),
      needs_body and "" or " (message optional)"
    ),
    on_submit = function(text, reopen)
      if needs_body and text == "" then
        return util.warn(ev.label .. " needs a message; review not submitted")
      end
      local key = v.drafts_key
      if submitting[key] then
        return reopen("A review is already being submitted")
      end
      -- Send what is on disk now, in case another view changed it while the editor was open.
      v.drafts = drafts.load(key)
      local sent = review_batch(v, v.drafts)
      if #sent ~= #batch then
        util.notify(("The pending comments changed meanwhile; sending %s"):format(plural(#sent, "comment")))
      end
      submitting[key] = true
      local commit_id = sent[1] and sent[1].commit_id or v.pr.head_sha
      gh.submit_review(v.repo, v.number, commit_id, choice, text, sent, function(serr)
        submitting[key] = nil
        if serr then
          return reopen("Review not submitted: " .. serr)
        end
        local ids = {}
        for _, d in ipairs(sent) do
          ids[d.id] = true
        end
        change_drafts(v, function(list)
          remove_draft_ids(list, ids)
        end)
        local still = #v.drafts > 0 and (" (%s still pending)"):format(plural(#v.drafts, "comment")) or ""
        util.notify(("Review submitted: %s with %s%s"):format(ev.label, plural(#sent, "comment"), still))
        load(v)
      end)
    end,
  })
end

function actions.review(v)
  if not ready(v) or busy(v) then
    return
  end
  local pending = v.drafts and #v.drafts or 0
  local choices = { "approve", "comment", "request_changes" }
  if pending > 0 then
    vim.list_extend(choices, { "manage", "discard" })
  end
  vim.ui.select(choices, {
    prompt = pending > 0 and ("Review %s#%d with %s"):format(v.repo, v.number, plural(pending, "pending comment"))
      or ("Review %s#%d"):format(v.repo, v.number),
    format_item = function(item)
      if item == "manage" then
        return "Pending comments…"
      elseif item == "discard" then
        return "Discard the pending comments"
      end
      return gh.REVIEW_EVENTS[item].label
    end,
  }, function(choice)
    if not choice then
      return
    elseif choice == "manage" then
      manage_drafts(v)
    elseif choice == "discard" then
      local n = #v.drafts
      if n > 0 and vim.fn.confirm(("Discard %s?"):format(plural(n, "pending comment")), "&Discard\n&Keep", 2) == 1 then
        local ids = {}
        for _, d in ipairs(v.drafts) do
          ids[d.id] = true
        end
        change_drafts(v, function(list)
          remove_draft_ids(list, ids)
        end)
        util.notify(("Discarded %s"):format(plural(n, "pending comment")))
      end
    elseif #v.drafts > 0 then
      submit_with_drafts(v, choice)
    else
      submit_plain(v, choice)
    end
  end)
end

function actions.merge(v)
  if not ready(v) then
    return
  end
  local state = v.data and v.data.state or "OPEN"
  if state ~= "OPEN" then
    return util.warn(("%s#%d is %s, not open"):format(v.repo, v.number, state:lower()))
  end
  if v.data and v.data.isDraft then
    return util.warn(("%s#%d is a draft; mark it ready for review first"):format(v.repo, v.number))
  end
  local methods = { "squash", "merge", "rebase" }
  vim.ui.select(methods, {
    prompt = ("Merge %s#%d"):format(v.repo, v.number),
    format_item = function(item)
      return gh.MERGE_METHODS[item].label
    end,
  }, function(method)
    if not method then
      return
    end
    local msg = ("%s %s#%d (%s into %s)?\nDelete the source branch %s afterwards?"):format(
      gh.MERGE_METHODS[method].label,
      v.repo,
      v.number,
      v.pr.head,
      v.pr.base,
      v.pr.head
    )
    local answer = vim.fn.confirm(msg, "&Merge and delete branch\nMerge and &keep branch\n&Cancel", 3)
    if answer ~= 1 and answer ~= 2 then
      return
    end
    gh.merge(v.repo, v.number, method, { delete_branch = answer == 1, head_sha = v.pr.head_sha }, function(err)
      if err then
        return util.error("Merge failed: " .. err)
      end
      util.notify(("Merged %s#%d (%s)%s"):format(v.repo, v.number, method, answer == 1 and ", branch deleted" or ""))
      load(v)
    end)
  end)
end

function actions.overview(v)
  if not ready(v) then
    return
  end
  local d = v.data
  local lines = {
    ("# %s"):format(d.title or ""),
    "",
    ("**%s#%d** by @%s · `%s` ← `%s` · %s%s"):format(
      v.repo,
      v.number,
      d.author and d.author.login or "?",
      d.baseRefName or "",
      d.headRefName or "",
      (d.state or ""):lower(),
      d.isDraft and " (draft)" or ""
    ),
    ("+%d -%d in %d files · opened %s · updated %s"):format(
      d.additions or 0,
      d.deletions or 0,
      d.changedFiles or #v.files,
      util.age(d.createdAt),
      util.age(d.updatedAt)
    ),
  }
  if d.labels and #d.labels > 0 then
    local names = {}
    for _, l in ipairs(d.labels) do
      names[#names + 1] = "`" .. l.name .. "`"
    end
    lines[#lines + 1] = "Labels: " .. table.concat(names, " ")
  end
  lines[#lines + 1] = ""
  vim.list_extend(lines, vim.split(vim.trim(d.body or "") ~= "" and d.body:gsub("\r", "") or "_No description._", "\n"))
  -- Conversation: issue comments and review summaries, oldest first.
  local events = {}
  for _, c in ipairs(d.comments or {}) do
    events[#events + 1] =
      { at = c.createdAt or "", who = c.author and c.author.login or "?", what = "commented", body = c.body }
  end
  for _, r in ipairs(d.reviews or {}) do
    local what = ({
      APPROVED = "approved",
      CHANGES_REQUESTED = "requested changes",
      COMMENTED = "reviewed",
      DISMISSED = "review dismissed",
    })[r.state] or (r.state or ""):lower()
    events[#events + 1] =
      { at = r.submittedAt or "", who = r.author and r.author.login or "?", what = what, body = r.body }
  end
  table.sort(events, function(a, b)
    return a.at < b.at
  end)
  if #events > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Conversation"
    for _, e in ipairs(events) do
      lines[#lines + 1] = ""
      lines[#lines + 1] = ("**@%s** %s · %s"):format(e.who, e.what, util.age(e.at))
      if vim.trim(e.body or "") ~= "" then
        vim.list_extend(lines, vim.split(e.body:gsub("\r", ""), "\n"))
      end
    end
  end
  float.view(("%s#%d"):format(v.repo, v.number), lines)
end

function actions.browser(v)
  if v.data and v.data.url then
    vim.ui.open(v.data.url)
  end
end

function actions.close(v)
  if #vim.api.nvim_list_tabpages() > 1 then
    vim.cmd.tabclose()
  else
    local list_win = vim.api.nvim_get_current_win()
    vim.cmd.only()
    require("pr-walkthrough.ui.list").open()
    for _, buf in ipairs({ v.diff_buf, v.files_buf }) do
      if vim.api.nvim_buf_is_valid(buf) and vim.fn.bufwinid(buf) == -1 then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    pcall(vim.api.nvim_set_current_win, list_win)
  end
end

-- AI actions ------------------------------------------------------------------

local function run_skill(v, name, range)
  if not ready(v) then
    return
  end
  local skill = config.options.ai.skills[name]
  if not skill then
    return util.warn("Unknown skill: " .. tostring(name))
  end
  if skill.scope == "pr" then
    return chat.send(v.pr, ("**%s**: %s"):format(name, skill.desc), skill.prompt)
  end
  local sel = resolve_selection(v, range)
  if not sel then
    return util.warn("Select code in the diff, or put the cursor on a hunk or file")
  end
  chat.send(v.pr, ("**%s** · `%s`, %s"):format(name, sel.path, sel.side_label), prompts.question(skill.prompt, sel))
end

local function ask(v, range)
  if not ready(v) then
    return
  end
  local sel = nil
  if range or vim.api.nvim_get_current_buf() == v.diff_buf or v.file_rows[vim.api.nvim_win_get_cursor(0)[1]] then
    sel = resolve_selection(v, range)
  end
  chat.ask(v.pr, sel)
end

function actions.ai_ask(v)
  ask(v, nil)
end

function actions.ai_explain(v)
  run_skill(v, "explain", nil)
end

function actions.ai_bugs(v)
  run_skill(v, "bugs", nil)
end

function actions.ai_files(v)
  run_skill(v, "files", nil)
end

local function pick_skill(v, range)
  if not ready(v) then
    return
  end
  local names = vim.tbl_keys(config.options.ai.skills)
  table.sort(names)
  vim.ui.select(names, {
    prompt = "AI skill",
    format_item = function(n)
      return ("%s — %s"):format(n, config.options.ai.skills[n].desc)
    end,
  }, function(choice)
    if choice then
      run_skill(v, choice, range)
    end
  end)
end

function actions.ai_skill(v)
  pick_skill(v, nil)
end

function actions.ai_chat(v)
  if ready(v) then
    chat.toggle(v.pr)
  end
end

function actions.ai_flush(v)
  if ready(v) then
    chat.flush(v.pr.key)
  end
end

local function show_help()
  local keys = config.options.keymaps.pr
  local docs = {
    { "jump", "Files panel: jump to the file" },
    { "next_file", "Next file" },
    { "prev_file", "Previous file" },
    { "next_hunk", "Next hunk" },
    { "prev_hunk", "Previous hunk" },
    { "toggle_viewed", "Mark the file as viewed here and on GitHub (folds it)" },
    { "open_local", "Open the file at this line in the local clone" },
    { "side_by_side", "Side-by-side diff of the file" },
    {
      "comment",
      config.options.review.comment_mode == "single" and "Comment on the line or selection"
        or "Add a pending comment on the line or selection (sent with the review)",
    },
    { "reply", "Reply to the review thread on this line (posted at once)" },
    { "resolve", "Resolve or unresolve the review thread on this line" },
    { "review", "Approve, comment or request changes (sends the pending comments)" },
    { "merge", "Merge: squash, merge commit or rebase" },
    { "overview", "Description and conversation" },
    { "browser", "Open in the browser" },
    { "refresh", "Reload the pull request" },
    { "close", "Close the pull request" },
    { "ai_ask", "Ask the AI about the selection, hunk or file" },
    { "ai_explain", "AI: explain the selection or hunk" },
    { "ai_bugs", "AI: look for bugs in the selection or hunk" },
    { "ai_files", "AI: explain briefly what every file does" },
    { "ai_skill", "AI: pick a skill" },
    { "ai_chat", "Toggle the AI chat" },
    { "ai_flush", "Flush the AI session" },
  }
  local lines = { "# Pull request view", "" }
  for _, d in ipairs(docs) do
    if keys[d[1]] then
      lines[#lines + 1] = ("- `%s` %s"):format(keys[d[1]], d[2])
    end
  end
  vim.list_extend(
    lines,
    { "", "`za` folds a file. In the chat window: `i` ask, `<C-c>` cancel, `X` flush, `q` close." }
  )
  float.view("Help", lines)
end

local VISUAL = { ai_ask = ask, ai_explain = true, ai_bugs = true, ai_skill = pick_skill, comment = comment }

local function set_keymaps(v, buf)
  local keys = config.options.keymaps.pr
  for name, lhs in pairs(keys) do
    -- <CR> jumps from the files panel only; in the diff it keeps its usual meaning.
    if lhs and not (name == "jump" and buf == v.diff_buf) then
      local fn = name == "help" and show_help or actions[name]
      if fn then
        vim.keymap.set("n", lhs, function()
          if name == "help" then
            return show_help()
          end
          fn(v)
        end, { buffer = buf, nowait = true, desc = "pr-walkthrough: " .. name })
      end
      local visual = VISUAL[name]
      if visual and buf == v.diff_buf then
        vim.keymap.set("x", lhs, function()
          local a, b = visual_range()
          if visual == true then
            run_skill(v, name:sub(4), { a, b })
          else
            visual(v, { a, b })
          end
        end, { buffer = buf, nowait = true, desc = "pr-walkthrough: " .. name })
      end
    end
  end
end

local function update_winbar(v)
  local win = win_of(v.diff_buf)
  if not win or not v.rendered then
    return
  end
  local fi = render.file_at(v.rendered, vim.api.nvim_win_get_cursor(win)[1])
  local f = fi and v.files[fi]
  local text = f and (" %s  +%d -%d"):format(render.file_title(f), f.additions, f.deletions) or ""
  vim.wo[win].winbar = text:gsub("%%", "%%%%")
end

--- Run an action by name on the view of the current buffer (used by commands).
---@param name string
---@param range {integer, integer}|nil
function M.action(name, range)
  local v = M.current()
  if not v then
    return util.warn("Not in a pull request view")
  end
  if name == "comment" then
    return comment(v, range)
  elseif name == "ask" then
    return ask(v, range)
  elseif name == "skill_picker" then
    return pick_skill(v, range)
  elseif name:match("^skill:") then
    return run_skill(v, name:sub(7), range)
  end
  local fn = actions[name]
  if not fn then
    return util.warn("Unknown action: " .. name)
  end
  fn(v)
end

--- Open a pull request in a new tab (or focus its tab).
---@param repo string|nil owner/name; nil resolves the number in the current directory's repository
---@param number integer
function M.open(repo, number)
  for _, v in pairs(views) do
    if
      v.number == number
      and repo
      and v.repo
      and v.repo:lower() == repo:lower()
      and vim.api.nvim_tabpage_is_valid(v.tab)
    then
      vim.api.nvim_set_current_tabpage(v.tab)
      return v
    end
  end
  vim.cmd.tabnew()
  local tab = vim.api.nvim_get_current_tabpage()
  local diff_win = vim.api.nvim_get_current_win()
  local diff_buf = util.scratch(("prw://pr/%s/%d"):format(repo or "current", number), "prw-diff")
  local files_buf = util.scratch(("prw://files/%s/%d"):format(repo or "current", number), "prw-files")
  vim.api.nvim_win_set_buf(diff_win, diff_buf)

  ---@type PrwView
  local v = {
    repo = repo,
    number = number,
    tab = tab,
    diff_buf = diff_buf,
    files_buf = files_buf,
    files = {},
    comments = {},
    viewed = {},
    viewed_sync = {},
    sync_errors = {},
    file_rows = {},
    loading = true,
  }
  views[diff_buf], views[files_buf] = v, v

  vim.wo[diff_win].number = false
  vim.wo[diff_win].relativenumber = false
  vim.wo[diff_win].signcolumn = "no"
  vim.wo[diff_win].wrap = false
  vim.wo[diff_win].cursorline = true
  vim.wo[diff_win].foldmethod = "expr"
  vim.wo[diff_win].foldexpr = "v:lua.require'pr-walkthrough.ui.review'.foldexpr(v:lnum)"
  vim.wo[diff_win].foldtext = ""
  vim.wo[diff_win].foldlevel = 99
  vim.wo[diff_win].foldenable = true

  vim.cmd("topleft vsplit")
  local files_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(files_win, files_buf)
  vim.api.nvim_win_set_width(files_win, config.options.ui.files_width)
  vim.wo[files_win].winfixwidth = true
  vim.wo[files_win].number = false
  vim.wo[files_win].relativenumber = false
  vim.wo[files_win].signcolumn = "no"
  vim.wo[files_win].wrap = false
  vim.wo[files_win].cursorline = true
  vim.wo[files_win].foldenable = false
  vim.api.nvim_set_current_win(diff_win)

  set_keymaps(v, diff_buf)
  set_keymaps(v, files_buf)
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = diff_buf,
    callback = function()
      update_winbar(v)
    end,
  })
  for _, buf in ipairs({ diff_buf, files_buf }) do
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = buf,
      once = true,
      callback = function()
        views[buf] = nil
      end,
    })
  end
  load(v)
  return v
end

--- Check out the pull request in its local clone, after confirmation.
function M.checkout()
  local v = M.current()
  if not v or not ready(v) then
    return
  end
  local path = v.pr.local_path
  if not path then
    return util.warn(("No local clone of %s found; set repos.map or repos.roots"):format(v.repo))
  end
  local msg = ("Run `gh pr checkout %d` in %s? This switches the branch of that clone."):format(v.number, path)
  if vim.fn.confirm(msg, "&Checkout\n&Cancel", 2) ~= 1 then
    return
  end
  gh.checkout(v.repo, v.number, path, function(err)
    if err then
      return util.error("Checkout failed: " .. err)
    end
    util.notify(("Checked out %s#%d in %s"):format(v.repo, v.number, path))
  end)
end

return M
