--- Claude Code CLI provider: one `claude -p` process per question, resumed by session id.
local config = require("pr-walkthrough.config")
local util = require("pr-walkthrough.util")

local M = {}

-- A single stdout line larger than this is dropped instead of growing the buffer without bound.
local MAX_LINE_BYTES = 16 * 1024 * 1024

---@class PrwAiRequest
---@field session_id string
---@field resume boolean      continue an existing session instead of creating it
---@field cwd string
---@field add_dirs string[]
---@field message string      sent on stdin

---@class PrwAiEvents
---@field on_session fun(session_id: string)|nil
---@field on_text fun(text: string)
---@field on_tool fun(description: string)
---@field on_done fun(result: PrwAiResult)

---@class PrwAiResult
---@field ok boolean
---@field error string|nil
---@field cost number|nil
---@field session_id string|nil
---@field missing_session boolean the provider does not know the session that was resumed

--- Command line for a request.
---@param req PrwAiRequest
---@return string[]
function M.build_args(req)
  local ai = config.options.ai
  local args = { ai.cmd, "-p", "--output-format", "stream-json", "--verbose" }
  if ai.stream then
    args[#args + 1] = "--include-partial-messages"
  end
  if ai.permission_mode then
    vim.list_extend(args, { "--permission-mode", ai.permission_mode })
  end
  if not ai.trust_project then
    -- The working directory is a clone that may hold the pull request's own .claude settings (hooks) and
    -- .mcp.json; print mode skips the trust prompt, so load only the user's settings and MCP servers.
    vim.list_extend(args, { "--setting-sources", "user", "--strict-mcp-config" })
  end
  if req.resume then
    vim.list_extend(args, { "--resume", req.session_id })
  else
    vim.list_extend(args, { "--session-id", req.session_id })
  end
  if ai.model then
    vim.list_extend(args, { "--model", ai.model })
  end
  if ai.system_prompt and ai.system_prompt ~= "" then
    vim.list_extend(args, { "--append-system-prompt", ai.system_prompt })
  end
  if #ai.allowed_tools > 0 then
    args[#args + 1] = "--allowedTools"
    vim.list_extend(args, ai.allowed_tools)
  end
  if #ai.disallowed_tools > 0 then
    args[#args + 1] = "--disallowedTools"
    vim.list_extend(args, ai.disallowed_tools)
  end
  if #req.add_dirs > 0 then
    args[#args + 1] = "--add-dir"
    vim.list_extend(args, req.add_dirs)
  end
  vim.list_extend(args, ai.extra_args)
  return args
end

--- Short description of a tool call for the transcript.
---@param block table tool_use content block
---@return string
function M.describe_tool(block)
  local input = type(block.input) == "table" and block.input or {}
  local detail = input.file_path or input.path or input.pattern or input.command or input.description or input.url
  if type(detail) ~= "string" then
    detail = ""
  end
  detail = detail:gsub("\n.*", "…")
  if #detail > 120 then
    detail = detail:sub(1, 117) .. "…"
  end
  return vim.trim((block.name or "tool") .. " " .. detail)
end

--- Stateful parser for stream-json lines.
---@param events PrwAiEvents
---@return fun(line: string), fun(): table
function M.parser(events)
  local state = { saw_text = false, result = nil, session_id = nil }
  local function handle(line)
    if line == "" then
      return
    end
    local ev = util.json_decode(line)
    if type(ev) ~= "table" then
      return
    end
    if ev.type == "system" and ev.subtype == "init" and ev.session_id then
      state.session_id = ev.session_id
      if events.on_session then
        events.on_session(ev.session_id)
      end
    elseif ev.type == "stream_event" then
      local e = ev.event or {}
      -- Text of subagents carries a parent_tool_use_id; only the main conversation is shown.
      if
        ev.parent_tool_use_id == nil
        and e.type == "content_block_delta"
        and e.delta
        and e.delta.type == "text_delta"
      then
        state.saw_text = true
        events.on_text(e.delta.text or "")
      end
    elseif ev.type == "assistant" and ev.parent_tool_use_id == nil then
      local content = ev.message and ev.message.content or {}
      for _, block in ipairs(content) do
        if block.type == "tool_use" then
          events.on_tool(M.describe_tool(block))
        elseif block.type == "text" and not config.options.ai.stream and block.text then
          state.saw_text = true
          events.on_text(block.text)
        end
      end
    elseif ev.type == "result" then
      state.result = ev
    end
  end
  return handle, function()
    return state
  end
end

--- Start a request. Returns a handle with cancel().
---@param req PrwAiRequest
---@param events PrwAiEvents
---@return {cancel: fun()}
function M.ask(req, events)
  local handle, get_state = M.parser(events)
  local pending = ""
  local dropped = false
  local stderr = {}
  local cancelled = false
  local timed_out = false
  local finished = false

  local function feed(data)
    pending = pending .. data
    while true do
      local nl = pending:find("\n", 1, true)
      if not nl then
        break
      end
      local line = pending:sub(1, nl - 1)
      pending = pending:sub(nl + 1)
      if dropped then
        dropped = false
      else
        handle(line)
      end
    end
    if #pending > MAX_LINE_BYTES then
      pending = ""
      dropped = true
    end
  end

  local function done(code)
    if finished then
      return
    end
    finished = true
    if pending ~= "" and not dropped then
      handle(pending)
      pending = ""
    end
    local st = get_state()
    local res = st.result
    local err_text = table.concat(stderr)
    local res_errors = res and type(res.errors) == "table" and table.concat(vim.tbl_map(tostring, res.errors), "; ")
      or ""
    local missing = (err_text .. res_errors .. (res and tostring(res.result or "") or "")):find(
      "No conversation found",
      1,
      true
    ) ~= nil
    if cancelled then
      return events.on_done({ ok = false, error = "cancelled", missing_session = false })
    end
    if timed_out then
      return events.on_done({
        ok = false,
        error = ("no answer within %d seconds; stopped"):format(config.options.ai.timeout_ms / 1000),
        missing_session = false,
      })
    end
    if res and not res.is_error then
      if not st.saw_text and type(res.result) == "string" and res.result ~= "" then
        events.on_text(res.result)
      end
      return events.on_done({
        ok = true,
        cost = res.total_cost_usd,
        session_id = res.session_id,
        missing_session = false,
      })
    end
    local msg
    if res then
      msg = type(res.result) == "string" and res.result ~= "" and res.result
        or (res_errors ~= "" and res_errors)
        or (res.subtype and ("claude stopped: " .. res.subtype))
    end
    if not msg or msg == "" then
      msg = util.first_error_line(err_text)
      if msg == "unknown error" then
        msg = ("claude exited with code %d"):format(code)
      end
    end
    events.on_done({ ok = false, error = msg, missing_session = missing })
  end

  local cmd = M.build_args(req)
  local exited = false
  local timer
  local ok, proc = pcall(vim.system, cmd, {
    cwd = req.cwd,
    stdin = req.message,
    stdout = function(_, data)
      if data then
        vim.schedule(function()
          if not finished then
            feed(data)
          end
        end)
      end
    end,
    stderr = function(_, data)
      if data and #stderr < 200 then
        stderr[#stderr + 1] = data
      end
    end,
  }, function(res)
    exited = true
    vim.schedule(function()
      if timer then
        timer:stop()
        timer:close()
        timer = nil
      end
      done(res.code)
    end)
  end)
  if not ok then
    vim.schedule(function()
      finished = true
      events.on_done({
        ok = false,
        error = ("cannot start %s: %s"):format(cmd[1], tostring(proc)),
        missing_session = false,
      })
    end)
    return { cancel = function() end }
  end

  --- SIGTERM, then SIGKILL if the process is still alive a few seconds later.
  local function stop()
    pcall(function()
      proc:kill(15)
    end)
    vim.defer_fn(function()
      if not exited then
        pcall(function()
          proc:kill(9)
        end)
      end
    end, 3000)
  end

  timer = vim.uv.new_timer()
  timer:start(
    config.options.ai.timeout_ms,
    0,
    vim.schedule_wrap(function()
      if not exited and not cancelled then
        timed_out = true
        stop()
      end
    end)
  )

  return {
    cancel = function()
      -- Once the process has exited its answer is complete; do not relabel it as cancelled.
      if finished or exited then
        return
      end
      cancelled = true
      stop()
    end,
  }
end

return M
