local M = {}

local TITLE = "pr-walkthrough"

---@param msg string
---@param level integer|nil
function M.notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = TITLE })
end

---@param msg string
function M.error(msg)
  M.notify(msg, vim.log.levels.ERROR)
end

---@param msg string
function M.warn(msg)
  M.notify(msg, vim.log.levels.WARN)
end

--- Last non-empty line of a command's stderr, trimmed, for short error messages.
---@param stderr string|nil
---@return string
function M.first_error_line(stderr)
  local lines = vim.split(vim.trim(stderr or ""), "\n", { trimempty = true })
  for _, line in ipairs(lines) do
    if line:lower():find("error") or line:lower():find("could not") then
      return vim.trim(line)
    end
  end
  return lines[#lines] and vim.trim(lines[#lines]) or "unknown error"
end

---@class PrwSystemResult
---@field code integer
---@field stdout string
---@field stderr string

--- Run a command asynchronously; the callback runs on the main loop.
--- A missing executable is reported as code 127 instead of raising.
---@param cmd string[]
---@param opts table|nil vim.system options (cwd, stdin, env, timeout)
---@param cb fun(res: PrwSystemResult)
function M.system(cmd, opts, cb)
  opts = vim.tbl_extend("force", { text = true }, opts or {})
  local ok, err = pcall(vim.system, cmd, opts, function(res)
    vim.schedule(function()
      cb({ code = res.code, stdout = res.stdout or "", stderr = res.stderr or "" })
    end)
  end)
  if not ok then
    vim.schedule(function()
      cb({ code = 127, stdout = "", stderr = tostring(err) })
    end)
  end
end

--- Decode JSON, returning nil and an error instead of raising.
---@param text string
---@return any, string|nil
function M.json_decode(text)
  local ok, value = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  if not ok then
    return nil, tostring(value)
  end
  return value, nil
end

--- Random RFC 4122 version 4 UUID.
---@return string
local seeded = false
function M.uuid()
  if not seeded then
    math.randomseed(tonumber(tostring(vim.uv.hrtime()):sub(-9)) + vim.uv.getpid())
    seeded = true
  end
  local bytes = {}
  for i = 1, 16 do
    bytes[i] = math.random(0, 255)
  end
  bytes[7] = bit.bor(bit.band(bytes[7], 0x0f), 0x40)
  bytes[9] = bit.bor(bit.band(bytes[9], 0x3f), 0x80)
  local hex = {}
  for i = 1, 16 do
    hex[i] = string.format("%02x", bytes[i])
  end
  local s = table.concat(hex)
  return ("%s-%s-%s-%s-%s"):format(s:sub(1, 8), s:sub(9, 12), s:sub(13, 16), s:sub(17, 20), s:sub(21, 32))
end

--- "3h ago" style age for an ISO 8601 UTC timestamp.
---@param iso string|nil
---@param now integer|nil seconds since epoch (for tests)
---@return string
function M.age(iso, now)
  if type(iso) ~= "string" then
    return ""
  end
  local y, mo, d, h, mi, s = iso:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then
    return ""
  end
  -- os.time interprets the table as local time; correct by the local UTC offset.
  local t = os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s, isdst = false })
  local ref = os.time()
  local offset = os.difftime(ref, os.time(os.date("!*t", ref) --[[@as osdate]]))
  t = t + offset
  local diff = math.max(0, (now or os.time()) - t)
  if diff < 60 then
    return "now"
  elseif diff < 3600 then
    return ("%dm ago"):format(diff / 60)
  elseif diff < 86400 then
    return ("%dh ago"):format(diff / 3600)
  elseif diff < 86400 * 30 then
    return ("%dd ago"):format(diff / 86400)
  elseif diff < 86400 * 365 then
    return ("%dmo ago"):format(diff / (86400 * 30))
  end
  return ("%dy ago"):format(diff / (86400 * 365))
end

--- Pad or cut a string to a display width.
---@param s string
---@param width integer
---@return string
function M.fit(s, width)
  if width <= 0 then
    return ""
  end
  local w = vim.fn.strdisplaywidth(s)
  if w <= width then
    return s .. string.rep(" ", width - w)
  end
  local out = vim.fn.strcharpart(s, 0, math.max(0, width - 1))
  while vim.fn.strdisplaywidth(out) > width - 1 do
    out = vim.fn.strcharpart(out, 0, vim.fn.strchars(out) - 1)
  end
  return out .. "…" .. string.rep(" ", width - 1 - vim.fn.strdisplaywidth(out))
end

--- Split text into lines of at most width display cells, breaking at spaces when possible.
---@param text string
---@param width integer
---@return string[]
function M.wrap(text, width)
  local lines, cur = {}, ""
  for word in vim.trim(text):gmatch("%S+") do
    while vim.fn.strdisplaywidth(word) > width do
      if cur ~= "" then
        lines[#lines + 1] = cur
        cur = ""
      end
      lines[#lines + 1] = vim.fn.strcharpart(word, 0, width)
      word = vim.fn.strcharpart(word, width)
    end
    if cur == "" then
      cur = word
    elseif vim.fn.strdisplaywidth(cur .. " " .. word) <= width then
      cur = cur .. " " .. word
    else
      lines[#lines + 1] = cur
      cur = word
    end
  end
  if cur ~= "" then
    lines[#lines + 1] = cur
  end
  return lines
end

--- Create a scratch buffer.
---@param name string|nil unique buffer name
---@param filetype string|nil
---@return integer
function M.scratch(name, filetype)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  if name then
    -- Never take over another buffer's name: suffix a counter instead.
    local candidate, n = name, 1
    while vim.fn.bufexists(candidate) == 1 and n < 100 do
      n = n + 1
      candidate = ("%s (%d)"):format(name, n)
    end
    pcall(vim.api.nvim_buf_set_name, buf, candidate)
  end
  if filetype then
    vim.bo[buf].filetype = filetype
  end
  return buf
end

--- Replace the lines of a non-modifiable buffer.
---@param buf integer
---@param lines string[]
function M.set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

--- Set buffer-local keymaps from a { key = string|false } config table.
---@param buf integer
---@param keys table<string, string|false>
---@param actions table<string, {fn: function, desc: string, mode: string|string[]|nil}>
function M.map(buf, keys, actions)
  for name, action in pairs(actions) do
    local lhs = keys[name]
    if lhs then
      vim.keymap.set(action.mode or "n", lhs, action.fn, { buffer = buf, nowait = true, desc = action.desc })
    end
  end
end

--- Close a window if it is still valid and not the last one.
---@param win integer|nil
function M.close_win(win)
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
end

--- Read a whole file, or nil.
---@param path string
---@return string|nil
function M.read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

--- Write a file atomically (temp file and rename), creating parent directories.
---@param path string
---@param data string
---@return boolean, string|nil
function M.write_file(path, data)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local tmp = path .. ".tmp" .. tostring(vim.uv.getpid())
  local f, err = io.open(tmp, "wb")
  if not f then
    return false, err
  end
  f:write(data)
  f:close()
  local ok, rerr = os.rename(tmp, path)
  if not ok then
    os.remove(tmp)
    return false, rerr
  end
  return true, nil
end

--- Percent-encode each segment of a repository path for use in an API URL.
---@param path string
---@return string
function M.url_path(path)
  return (path:gsub("[^%w%-%._~/]", function(c)
    return ("%%%02X"):format(c:byte())
  end))
end

return M
