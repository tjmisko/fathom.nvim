-- The key list window (ui/help.lua): how keys read, how sections line up,
-- and that it lists exactly the enabled actions.
local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match

local config = require("fathom.config")
local help = require("fathom.ui.help")

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      help.close()
      config.setup({})
    end,
  },
})

T["key_label"] = MiniTest.new_set()

T["key_label"]["should pass a key through when it is plain"] = function()
  eq(help.key_label("i"), "i")
  eq(help.key_label("q"), "q")
  eq(help.key_label("]n"), "]n")
  eq(help.key_label("[n"), "[n")
end

T["key_label"]["should drop the angle brackets when the key is special"] = function()
  eq(help.key_label("<Tab>"), "Tab")
  eq(help.key_label("<S-Tab>"), "S-Tab")
  eq(help.key_label("<Esc>"), "Esc")
end

T["key_label"]["should spell out Ctrl when the key has the C- modifier"] = function()
  eq(help.key_label("<C-r>"), "Ctrl-r")
  eq(help.key_label("<C-s>"), "Ctrl-s")
end

T["key_label"]["should keep <leader> as written when the key is the leader alone"] = function()
  eq(help.key_label("<leader>"), "<leader>")
  eq(help.key_label("<LocalLeader>"), "<LocalLeader>")
end

T["key_label"]["should keep a leader sequence as written when keys follow the leader"] = function()
  eq(help.key_label("<localleader>cn"), "<localleader>cn")
  eq(help.key_label("<leader>va"), "<leader>va")
end

T["key_label"]["should give an empty label when the key is empty"] = function()
  eq(help.key_label(""), "")
end

T["section_append"] = MiniTest.new_set()

T["section_append"]["should add a blank line, the title and one line per entry when given entries"] = function()
  local lines = {}
  help.section_append(lines, "Comments", { { key = "i", desc = "Add comment" }, { key = "e", desc = "Edit comment" } }, 5)
  eq(#lines, 4)
  eq(lines[1], "")
  eq(lines[2], "  Comments")
  expect_match(lines[3], "^   i +Add comment$")
  expect_match(lines[4], "^   e +Edit comment$")
end

T["section_append"]["should add nothing when the section is empty"] = function()
  local lines = { "kept" }
  help.section_append(lines, "Empty", {}, 5)
  eq(lines, { "kept" })
end

T["section_append"]["should line up the descriptions when keys differ in width"] = function()
  local lines = {}
  help.section_append(lines, "Test", { { key = "i", desc = "Short" }, { key = "Ctrl-r", desc = "Long key" } }, 6)
  eq(lines[3]:find("Short"), lines[4]:find("Long key"))
end

T["lines"] = MiniTest.new_set()

T["lines"]["should list the enabled review actions by section when not configured"] = function()
  config.setup({})
  local text = table.concat(help.lines(), "\n")
  expect_match(text, "<leader>va", true)
  expect_match(text, "]n", true)
  expect_match(text, "  Comments", true)
  expect_match(text, "  Navigation", true)
  expect_match(text, "  Actions", true)
end

T["lines"]["should leave an action out when its key is false"] = function()
  config.setup({ keymaps = { thread_open = false } })
  eq(table.concat(help.lines(), "\n"):find("Thread or draft on this line", 1, true), nil)
end

T["lines"]["should show every key of an action when it is given a list"] = function()
  config.setup({ keymaps = { next_file = { "]F", "<C-Down>" } } })
  expect_match(table.concat(help.lines(), "\n"), "]F Ctrl-Down", true)
end

T["toggle"] = MiniTest.new_set()

T["toggle"]["should open a float the first time and close it the second time when toggled"] = function()
  local win_before = vim.api.nvim_get_current_win()
  help.toggle()
  local win_help = vim.api.nvim_get_current_win()
  eq(win_help ~= win_before, true)
  eq(vim.api.nvim_win_get_config(win_help).relative, "editor")
  help.toggle()
  eq(vim.api.nvim_win_is_valid(win_help), false)
end

T["toggle"]["should open again when the float was closed another way"] = function()
  help.toggle()
  vim.cmd("close")
  help.toggle()
  eq(vim.api.nvim_win_get_config(0).relative, "editor")
end

return T
