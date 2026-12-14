-- ui/help.lua, the key list (<leader>v? by default): how a key is written,
-- how a section is laid out, which actions it lists, and its float.
local helpers = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = helpers.eq, helpers.expect_match, helpers.expect_no_match

local config = require("fathom.config")
local help = require("fathom.ui.help")

---The help as one string.
---@return string
local function help_text()
  return table.concat(help.lines(), "\n")
end

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      help.close()
      config.setup()
    end,
  },
})

T["key_label"] = MiniTest.new_set()

T["key_label"]["should write a key as it is when it has no angle brackets"] = function()
  for _, key in ipairs({ "x", "]n", "[F", "gx", "<leader" }) do
    eq(help.key_label(key), key)
  end
end

T["key_label"]["should take the angle brackets off when the key is a named key"] = function()
  eq(help.key_label("<CR>"), "CR")
  eq(help.key_label("<S-Tab>"), "S-Tab")
  eq(help.key_label("<Space>"), "Space")
end

T["key_label"]["should write a sequence as it is when every key in it is named"] = function()
  eq(help.key_label("<Space><Space>"), "<Space><Space>")
end

T["key_label"]["should write Ctrl- for C- when the key is a control key"] = function()
  eq(help.key_label("<C-s>"), "Ctrl-s")
  eq(help.key_label("<C-Down>"), "Ctrl-Down")
end

T["key_label"]["should keep the leader as written in any case when the key is the leader"] = function()
  eq(help.key_label("<Leader>"), "<Leader>")
  eq(help.key_label("<localleader>"), "<localleader>")
end

T["key_label"]["should keep the whole sequence when keys follow the leader"] = function()
  eq(help.key_label("<leader>v?"), "<leader>v?")
  eq(help.key_label("<LocalLeader>xa"), "<LocalLeader>xa")
end

T["key_label"]["should give an empty label when the key is empty"] = function()
  eq(help.key_label(""), "")
end

T["section_append"] = MiniTest.new_set()

T["section_append"]["should add a blank line, the indented title and one line per entry when there are entries"] = function()
  local lines = { "before" }
  help.section_append(lines, "Navigation", { { key = "]n", desc = "Next draft" }, { key = "[n", desc = "Previous draft" } }, 2)
  eq(lines, { "before", "", "  Navigation", "   ]n   Next draft", "   [n   Previous draft" })
end

T["section_append"]["should leave the lines as they were when the section has no entries"] = function()
  local lines = { "before" }
  help.section_append(lines, "Navigation", {}, 4)
  eq(lines, { "before" })
end

T["section_append"]["should start every description in one column when the keys differ in width"] = function()
  local lines = {}
  help.section_append(lines, "Comments", { { key = "x", desc = "first" }, { key = "Ctrl-Down", desc = "second" } }, 9)
  eq(lines[3]:find("first", 1, true), lines[4]:find("second", 1, true))
end

T["lines"] = MiniTest.new_set()

T["lines"]["should list the default review keys under Comments, Navigation and Actions when nothing is configured"] = function()
  local text = help_text()
  for _, title in ipairs({ "Comments", "Navigation", "Actions" }) do
    expect_match(text, "\n  " .. title .. "\n", true)
  end
  for _, key in ipairs({ "<leader>va", "<leader>vq", "<leader>v?", "]n", "[n", "]F", "[F" }) do
    expect_match(text, key, true)
  end
  expect_match(text, "Comment on the file", true)
end

T["lines"]["should leave an action out when its key is false"] = function()
  config.setup({ keymaps = { overview = false } })
  expect_no_match(help_text(), "PR overview", true)
end

T["lines"]["should list an action that is off by default when the user gives it a key"] = function()
  expect_no_match(help_text(), "Next hunk", true)
  config.setup({ keymaps = { next_hunk = "<leader>vj" } })
  expect_match(help_text(), "<leader>vj", true)
  expect_match(help_text(), "Next hunk", true)
end

T["lines"]["should show all the keys of an action when it has a list of keys"] = function()
  config.setup({ keymaps = { prev_file = { "[F", "<C-Up>" } } })
  expect_match(help_text(), "[F Ctrl-Up", true)
end

T["lines"]["should leave out a section when every action in it is off"] = function()
  local actions_off = {}
  for _, action in ipairs(require("fathom.keymaps").ACTIONS) do
    if action.section == "Actions" then
      actions_off[action.name] = false
    end
  end
  config.setup({ keymaps = actions_off })
  -- The unit runner has no codediff, so nothing of codediff's fills it.
  expect_no_match(help_text(), "  Actions", true)
end

T["toggle"] = MiniTest.new_set()

T["toggle"]["should open an editor float with the key list and focus it when the help is closed"] = function()
  local win_review = vim.api.nvim_get_current_win()
  help.toggle()
  local win_help = vim.api.nvim_get_current_win()
  eq(win_help == win_review, false)
  eq(vim.api.nvim_win_get_config(win_help).relative, "editor")
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), help.lines())
end

T["toggle"]["should close the float when the help is open"] = function()
  help.toggle()
  local win_help = vim.api.nvim_get_current_win()
  help.toggle()
  eq(vim.api.nvim_win_is_valid(win_help), false)
end

T["toggle"]["should open again when the float was closed with a window command"] = function()
  help.toggle()
  vim.cmd("close")
  help.toggle()
  eq(vim.api.nvim_win_get_config(0).relative, "editor")
end

T["toggle"]["should close the float when q is pressed in it"] = function()
  help.toggle()
  local win_help = vim.api.nvim_get_current_win()
  vim.api.nvim_feedkeys("q", "x", false)
  eq(vim.api.nvim_win_is_valid(win_help), false)
end

return T
