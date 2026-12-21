-- Minimal test runner: nvim --headless --clean -l tests/run.lua [pattern]
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
package.path = root .. "/tests/?.lua;" .. package.path

-- Isolate every state, cache and data directory from the user's.
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.env.PRW_TEST_TMP = tmp
vim.env.PRW_TEST_LOG = tmp .. "/calls.log"
vim.env.PATH = root .. "/tests/bin:" .. vim.env.PATH
vim.env.HOME = tmp .. "/home"
vim.fn.mkdir(vim.env.HOME, "p")
vim.cmd("runtime plugin/pr-walkthrough.lua")

local results = { passed = 0, failed = 0, failures = {} }
local current = {}

_G.describe = function(name, fn)
  table.insert(current, name)
  fn()
  table.remove(current)
end

_G.it = function(name, fn)
  local full = table.concat(current, " › ") .. " › " .. name
  local filter = _G.arg and _G.arg[1]
  if filter and not full:find(filter, 1, true) then
    return
  end
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    results.passed = results.passed + 1
    io.stdout:write("  ok   " .. full .. "\n")
  else
    results.failed = results.failed + 1
    table.insert(results.failures, { name = full, err = err })
    io.stdout:write("  FAIL " .. full .. "\n")
  end
end

_G.eq = function(expected, actual, msg)
  if not vim.deep_equal(expected, actual) then
    error(("%sexpected %s, got %s"):format(msg and (msg .. ": ") or "", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

_G.truthy = function(value, msg)
  if not value then
    error(msg or "expected a truthy value", 2)
  end
end

_G.wait_for = function(cond, msg, timeout)
  local ok = vim.wait(timeout or 5000, cond, 10)
  if not ok then
    error("timed out: " .. (msg or "condition"), 2)
  end
end

local specs = vim.fn.glob(root .. "/tests/*_spec.lua", false, true)
table.sort(specs)
for _, spec in ipairs(specs) do
  io.stdout:write(vim.fn.fnamemodify(spec, ":t") .. "\n")
  local ok, err = xpcall(dofile, debug.traceback, spec)
  if not ok then
    results.failed = results.failed + 1
    table.insert(results.failures, { name = spec, err = err })
  end
end

for _, f in ipairs(results.failures) do
  io.stdout:write(("\nFAIL %s\n%s\n"):format(f.name, f.err))
end
io.stdout:write(("\n%d passed, %d failed\n"):format(results.passed, results.failed))
vim.fn.delete(tmp, "rf")
os.exit(results.failed == 0 and 0 or 1)
