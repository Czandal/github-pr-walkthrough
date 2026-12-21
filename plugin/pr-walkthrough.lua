if vim.g.loaded_pr_walkthrough then
  return
end
vim.g.loaded_pr_walkthrough = true

if vim.fn.has("nvim-0.10") ~= 1 then
  vim.notify("pr-walkthrough needs Neovim 0.10 or newer", vim.log.levels.ERROR)
  return
end

vim.api.nvim_create_user_command("PRWalkthrough", function(cmd)
  require("pr-walkthrough").command(cmd)
end, {
  nargs = "*",
  range = true,
  desc = "Browse and review GitHub pull requests",
  complete = function(arg_lead, line)
    return require("pr-walkthrough").complete(arg_lead, line)
  end,
})
