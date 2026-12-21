local M = {}

local function exe_version(cmd)
  local ok, res = pcall(function()
    return vim.system({ cmd, "--version" }, { text = true }):wait(5000)
  end)
  if ok and res.code == 0 then
    return vim.trim((res.stdout or ""):match("[^\n]*"))
  end
  return nil
end

function M.check()
  local config = require("pr-walkthrough.config").options
  vim.health.start("pr-walkthrough")
  if vim.fn.has("nvim-0.10") == 1 then
    vim.health.ok("Neovim 0.10 or newer")
  else
    vim.health.error("Neovim 0.10 or newer is required")
  end

  if vim.fn.executable(config.gh_cmd) == 1 then
    vim.health.ok(("%s found: %s"):format(config.gh_cmd, exe_version(config.gh_cmd) or "version unknown"))
    local auth = vim.system({ config.gh_cmd, "auth", "status" }, { text = true }):wait(10000)
    if auth.code == 0 then
      vim.health.ok("gh is authenticated")
    else
      vim.health.error("gh is not authenticated", { "Run `gh auth login`" })
    end
  else
    vim.health.error(("%s not found"):format(config.gh_cmd), { "Install the GitHub CLI: https://cli.github.com" })
  end

  vim.health.start("pr-walkthrough: AI")
  if vim.fn.executable(config.ai.cmd) == 1 then
    vim.health.ok(("%s found: %s"):format(config.ai.cmd, exe_version(config.ai.cmd) or "version unknown"))
  else
    vim.health.warn(
      ("%s not found; AI features are unavailable"):format(config.ai.cmd),
      { "Install Claude Code: https://docs.anthropic.com/claude-code" }
    )
  end
  vim.health.info("Model: " .. (config.ai.model or "Claude Code default"))

  vim.health.start("pr-walkthrough: local clones")
  local index = require("pr-walkthrough.repos").refresh()
  local count = vim.tbl_count(index)
  if count > 0 then
    vim.health.ok(("%d local clones found under repos.roots"):format(count))
  else
    vim.health.warn("No local clones found", { "Set repos.roots or repos.map so files can be opened locally" })
  end
  for name, path in pairs(config.repos.map) do
    if vim.fn.isdirectory(vim.fs.normalize(path)) == 1 then
      vim.health.ok(("repos.map %s → %s"):format(name, path))
    else
      vim.health.warn(("repos.map %s → %s does not exist"):format(name, path))
    end
  end
end

return M
