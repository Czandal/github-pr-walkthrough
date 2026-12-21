--- AI sessions: one assistant conversation per pull request, resumed for every question so the
--- pull request context is sent once. Flushing starts a new conversation.
local config = require("pr-walkthrough.config")
local util = require("pr-walkthrough.util")
local prompts = require("pr-walkthrough.ai.prompts")

local M = {}

---@class PrwTranscriptEntry
---@field role "user"|"assistant"|"tool"|"error"|"info"
---@field text string

---@class PrwSession
---@field id string
---@field cwd string
---@field established boolean the provider has stored the conversation, so it can be resumed
---@field head_sha string|nil head commit the context was sent for
---@field cost number

---@class PrwConversation
---@field key string
---@field session PrwSession|nil
---@field transcript PrwTranscriptEntry[]
---@field running {cancel: fun()}|nil
---@field queue {pr: PrwPr, display: string, message: string}[]|nil questions waiting for the running answer
---@field generation integer|nil bumped on every request and flush; stale callbacks are ignored

-- Questions asked while an answer is running wait here, at most this many per pull request.
local MAX_QUEUE = 5

---@type table<string, PrwConversation>
local conversations = {}
local listeners = {}

local function provider()
  return require("pr-walkthrough.ai." .. config.options.ai.provider)
end

local function slug(key)
  return vim.fn.sha256(key):sub(1, 24)
end

--- Directory holding the diff file of a pull request (and the working directory without a local clone).
---@param key string
---@return string
function M.work_dir(key)
  return vim.fs.joinpath(vim.fn.stdpath("cache") --[[@as string]], "pr-walkthrough", "ai", slug(key))
end

local function state_file(key)
  return vim.fs.joinpath(vim.fn.stdpath("state") --[[@as string]], "pr-walkthrough", "sessions", slug(key) .. ".json")
end

local function save(conv)
  if not config.options.ai.persist then
    return
  end
  local ok, data = pcall(vim.json.encode, { key = conv.key, session = conv.session, transcript = conv.transcript })
  if ok then
    local wrote, err = util.write_file(state_file(conv.key), data)
    if not wrote then
      util.warn("could not save the AI session: " .. tostring(err))
    end
  end
end

local function load(key)
  if not config.options.ai.persist then
    return nil
  end
  local text = util.read_file(state_file(key))
  if not text then
    return nil
  end
  local data = util.json_decode(text)
  if type(data) ~= "table" or data.key ~= key or type(data.transcript) ~= "table" then
    return nil
  end
  local s = data.session
  if type(s) == "table" and type(s.id) == "string" and type(s.cwd) == "string" then
    s.cost = tonumber(s.cost) or 0
  else
    s = nil
  end
  return { key = key, session = s, transcript = data.transcript }
end

local function emit(key)
  for _, fn in ipairs(listeners) do
    pcall(fn, key)
  end
end

--- Register a function called with the pull request key whenever a conversation changes.
---@param fn fun(key: string)
function M.on_change(fn)
  listeners[#listeners + 1] = fn
end

---@param key string
---@return PrwConversation
function M.get(key)
  local conv = conversations[key]
  if not conv then
    conv = load(key) or { key = key, transcript = {} }
    conversations[key] = conv
  end
  return conv
end

---@param key string
---@return boolean
function M.is_running(key)
  return M.get(key).running ~= nil
end

local function append(conv, role, text)
  local last = conv.transcript[#conv.transcript]
  if role == "assistant" and last and last.role == "assistant" then
    last.text = last.text .. text
  else
    conv.transcript[#conv.transcript + 1] = { role = role, text = text }
  end
  emit(conv.key)
end

--- Write the diff where the assistant can read it, and pick the working directory.
---@param pr PrwPr
---@return string diff_file, string work_dir
local function prepare_files(pr)
  local dir = M.work_dir(pr.key)
  local diff_file = vim.fs.joinpath(dir, "pr.diff")
  local ok, err = util.write_file(diff_file, pr.raw_diff or "")
  if not ok then
    util.warn("could not write the diff for the assistant: " .. tostring(err))
  end
  return diff_file, dir
end

---@param pr PrwPr
---@param conv PrwConversation
---@param message string
---@param retried boolean
local send

--- Send the next queued question, if any.
local function next_in_queue(conv)
  local item = conv.queue and table.remove(conv.queue, 1)
  if item then
    append(conv, "user", item.display)
    send(item.pr, conv, item.message, false)
  end
end

function send(pr, conv, message, retried)
  local diff_file, dir = prepare_files(pr)
  local session = conv.session
  local first = false
  if not session or vim.fn.isdirectory(session.cwd) == 0 then
    session = { id = util.uuid(), cwd = pr.local_path or dir, established = false, cost = 0 }
    conv.session = session
    first = true
  end
  local full = message
  if first or not session.established then
    local inline = #(pr.raw_diff or "") <= config.options.ai.max_inline_diff_chars
    full = prompts.preamble(pr, { diff_file = diff_file, inline = inline }) .. "\n\n---\n\n" .. message
  elseif session.head_sha and pr.head_sha and session.head_sha ~= pr.head_sha then
    local inline = #(pr.raw_diff or "") <= config.options.ai.max_inline_diff_chars
    full = prompts.preamble(pr, { diff_file = diff_file, inline = inline, updated = true }) .. "\n\n---\n\n" .. message
    append(conv, "info", "Pull request changed since the last question; sent the updated diff.")
  end

  local add_dirs = {}
  if session.cwd ~= dir then
    add_dirs[1] = dir
  end
  local req = {
    session_id = session.id,
    resume = session.established,
    cwd = session.cwd,
    add_dirs = add_dirs,
    message = full,
  }
  local fresh_text = true
  local gen = (conv.generation or 0) + 1
  conv.generation = gen
  conv.running = provider().ask(req, {
    on_session = function()
      session.established = true
    end,
    on_text = function(text)
      if conv.generation ~= gen then
        return
      end
      if fresh_text then
        -- Start a new assistant paragraph after a tool call.
        local last = conv.transcript[#conv.transcript]
        if last and last.role ~= "assistant" then
          conv.transcript[#conv.transcript + 1] = { role = "assistant", text = "" }
        end
        fresh_text = false
      end
      append(conv, "assistant", text)
    end,
    on_tool = function(desc)
      if conv.generation ~= gen then
        return
      end
      fresh_text = true
      append(conv, "tool", desc)
    end,
    on_done = function(res)
      if conv.generation ~= gen then
        return -- flushed or superseded while running
      end
      conv.running = nil
      if res.ok then
        session.established = true
        session.head_sha = pr.head_sha
        session.cost = (session.cost or 0) + (tonumber(res.cost) or 0)
        save(conv)
        emit(conv.key)
        return next_in_queue(conv)
      end
      if res.missing_session and not retried then
        -- The provider lost the conversation (deleted or other machine): start over with full context.
        conv.session = nil
        append(conv, "info", "The previous AI session is gone; starting a new one with the pull request context.")
        return send(pr, conv, message, true)
      end
      if not session.established then
        -- The id may be half-registered; never reuse it.
        conv.session = nil
      end
      if res.error == "cancelled" then
        append(conv, "info", "Cancelled.")
      else
        append(conv, "error", res.error or "unknown error")
      end
      -- After a cancel or an error, do not spend on queued questions; they stay in the transcript.
      if conv.queue and #conv.queue > 0 then
        append(conv, "info", ("%d queued question(s) not sent; ask again when ready."):format(#conv.queue))
        conv.queue = nil
      end
      save(conv)
    end,
  })
end

--- Ask a question about the pull request in its conversation.
---@param pr PrwPr
---@param display string what the transcript shows as the question
---@param message string what is sent
---@return boolean accepted
function M.ask(pr, display, message)
  local conv = M.get(pr.key)
  if conv.running then
    conv.queue = conv.queue or {}
    if #conv.queue >= MAX_QUEUE then
      util.warn("Too many questions waiting; wait for the current answer or cancel it.")
      return false
    end
    table.insert(conv.queue, { pr = pr, display = display, message = message })
    local preview = display:gsub("%s+", " ")
    if vim.fn.strchars(preview) > 80 then
      preview = vim.fn.strcharpart(preview, 0, 79) .. "…"
    end
    append(conv, "info", "Queued (sent when the current answer is done): " .. preview)
    return true
  end
  append(conv, "user", display)
  send(pr, conv, message, false)
  emit(conv.key)
  return true
end

--- Cancel the running request of a pull request.
---@param key string
function M.cancel(key)
  local conv = M.get(key)
  if conv.running then
    conv.running.cancel()
  end
end

--- Forget the conversation: the next question starts a new session with fresh context.
---@param key string
function M.flush(key)
  local conv = M.get(key)
  if conv.running then
    conv.running.cancel()
    conv.running = nil
  end
  conv.session = nil
  conv.queue = nil
  conv.generation = (conv.generation or 0) + 1
  conv.transcript = { { role = "info", text = "Session flushed. The next question starts a new conversation." } }
  if config.options.ai.persist then
    os.remove(state_file(key))
  end
  emit(key)
end

--- Cancel every running request.
function M.cancel_all()
  for _, conv in pairs(conversations) do
    if conv.running then
      conv.running.cancel()
    end
  end
end

-- Do not leave assistant processes behind when Neovim exits.
vim.api.nvim_create_autocmd("VimLeavePre", {
  group = vim.api.nvim_create_augroup("pr-walkthrough-ai", { clear = true }),
  callback = M.cancel_all,
})

--- Forget in-memory conversations (tests); listeners stay registered.
function M._reset()
  M.cancel_all()
  conversations = {}
end

return M
