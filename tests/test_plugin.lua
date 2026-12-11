-- The :Fathom command from plugin/fathom.lua: its subcommands and completion.
local H = dofile("tests/helpers.lua")
local eq = H.eq

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      vim.g.loaded_fathom = nil
      vim.cmd("runtime! plugin/fathom.lua")
    end,
    post_case = function()
      vim.g.loaded_fathom = nil
      vim.cmd("runtime! plugin/fathom.lua")
    end,
  },
})

---@param subcommand string
---@return string[] notifications
local function run_capturing(subcommand)
  local messages = {}
  local saved = vim.notify
  vim.notify = function(msg)
    table.insert(messages, msg)
  end
  local ok, err = pcall(vim.cmd, "Fathom " .. subcommand)
  vim.notify = saved
  if not ok then
    error(err)
  end
  return messages
end

T["should complete the review subcommands when typing the first argument"] = function()
  local names = vim.fn.getcompletion("Fathom ", "cmdline")
  eq(vim.tbl_contains(names, "open"), true)
  eq(vim.tbl_contains(names, "forward"), true)
  eq(vim.tbl_contains(names, "overview"), true)
  eq(vim.tbl_contains(names, "pull"), true)
end

T["should not offer toggle when completing subcommands"] = function()
  eq(vim.fn.getcompletion("Fathom tog", "cmdline"), {})
end

T["should say no pull request review is open when :Fathom pull runs outside one"] = function()
  local messages = run_capturing("pull")
  eq(messages, { "Not in a pull request review" })
end

T["should not offer sidekick when completing subcommands"] = function()
  eq(vim.fn.getcompletion("Fathom sid", "cmdline"), {})
end

T["should say there is no such subcommand when :Fathom sidekick runs"] = function()
  local messages = run_capturing("sidekick")
  eq(#messages, 1)
  eq(messages[1]:find("No :Fathom subcommand sidekick", 1, true), 1)
end

T["should say there is no such subcommand when the word is punctuation"] = function()
  local messages = run_capturing("--")
  eq(messages[1]:find("No :Fathom subcommand --", 1, true), 1)
end

T["should define :Fathom when review.nvim's guard is already set"] = function()
  pcall(vim.api.nvim_del_user_command, "Fathom")
  vim.g.loaded_fathom = nil
  vim.g.loaded_review = true
  vim.cmd("runtime! plugin/fathom.lua")
  vim.g.loaded_review = nil
  eq(vim.fn.exists(":Fathom"), 2)
  eq(vim.g.loaded_fathom, true)
end

T["should not define :Fathom again when fathom's guard is set"] = function()
  pcall(vim.api.nvim_del_user_command, "Fathom")
  vim.g.loaded_fathom = true
  vim.cmd("runtime! plugin/fathom.lua")
  eq(vim.fn.exists(":Fathom"), 0)
end

return T
