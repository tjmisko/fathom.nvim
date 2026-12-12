-- :Fathom note and friends on ordinary file buffers, no diff open: notes
-- are drawn where they are, follow the file as it is written, and belong to
-- the working tree's review like any other draft.
local helpers = dofile("tests/helpers.lua")
local eq, expect_match = helpers.eq, helpers.expect_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local CONFIG_COMMITTED = { "local config = {}", "", "function config.load(path)", "  return dofile(path)", "end", "", "return config" }
local CONFIG_EDITED = {
  "local config = {}",
  "",
  "function config.load(path)",
  "  local loaded, result = pcall(dofile, path)",
  "  if not loaded then",
  "    return {}",
  "  end",
  "  return result",
  "end",
  "",
  "return config",
}
local LOGGER = { "local logger = {}", "", 'logger.level = "info"', "", "return logger" }

---@type string the case's repository: config.lua edited, logger.lua not
local repo

---Write a note on the cursor's line (or the lines `:Fathom note` gets)
---through the compose float and wait until the cursor is back.
---@param text string
local function note_write(text)
  local count_before = child.lua_get([[require("fathom.drafts").count()]])
  child.cmd("Fathom note")
  E.wait_for(E.IN_POPUP, "the compose float")
  child.type_keys(text, "<C-s>")
  E.wait_for(string.format([[require("fathom.drafts").count() == %d]], count_before + 1), "the note saved")
  E.wait_for(E.BACK_IN_DIFF, "the cursor back in the file")
end

---Answer the next vim.ui.select with its first item, and list the drafts.
local function list_first_take()
  child.lua([[vim.ui.select = function(items, _, on_choice) on_choice(items[1], 1) end]])
  child.cmd("Fathom list")
end

local T = E.suite({
  start = function()
    repo = E.repo_with_changes({ ["config.lua"] = CONFIG_COMMITTED, ["logger.lua"] = LOGGER }, { ["config.lua"] = CONFIG_EDITED })
    return repo
  end,
})

T["should save an issue on the cursor's line and draw it when a note is written in a file buffer"] = function()
  child.cmd("edit config.lua")
  child.type_keys("3G")
  note_write("load could say which file failed")
  eq(child.lua_get(E.DRAFT_SUMMARY), "issue@config.lua:3")
  E.wait_for(E.MARK_COUNT .. " >= 1", "the note drawn")
end

T["should note the selected lines when the note is written from Visual mode"] = function()
  child.cmd("edit logger.lua")
  child.type_keys("V", "2j", ":Fathom note<CR>")
  E.wait_for(E.IN_POPUP, "the compose float")
  child.type_keys("one table for all the logger state", "<C-s>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "the note saved")
  eq(child.lua_get(E.DRAFT_SUMMARY), "issue@logger.lua:1-3")
end

T["should draw a note again when its file is opened again and not on another file"] = function()
  child.cmd("edit config.lua")
  child.type_keys("4G")
  note_write("pcall hides the error message")
  child.cmd("edit logger.lua")
  eq(child.lua_get(E.MARK_COUNT), 0)
  child.cmd("edit config.lua")
  E.wait_for(E.MARK_COUNT .. " >= 1", "the note drawn again")
end

T["should show a note in the working tree review and its export when the review opens"] = function()
  child.cmd("edit config.lua")
  child.type_keys("5G")
  note_write("an empty table hides a missing file")
  child.cmd("Fathom open")
  E.wait_ready("config.lua")
  E.wait_for(E.MARK_COUNT .. " >= 1", "the note on the modified pane")
  child.type_keys("\\vy")
  E.wait_for([[vim.bo.filetype == "markdown"]], "the export shown")
  expect_match(child.fn.getreg("+"), "**[ISSUE]** `config.lua:5` - an empty table hides a missing file", true)
end

T["should change a note's text and then archive it when edit and delete run on its line"] = function()
  child.cmd("edit config.lua")
  child.type_keys("4G")
  note_write("first thought")
  child.cmd("Fathom edit")
  E.wait_for(E.IN_POPUP, "the compose float, filled")
  -- Replace the text the float opens with.
  child.type_keys("<Esc>", "ggdG", "i", "second thought", "<C-s>")
  E.wait_for("(" .. E.DRAFTS .. "[1] or {}).body == 'second thought'", "the note changed")
  E.wait_for(E.BACK_IN_DIFF, "the cursor back in the file")
  -- Typed: :Fathom delete asks for confirmation, which a direct command call
  -- would wait on.
  child.type_keys(":Fathom delete<CR>", "1<CR>")
  E.wait_for([[require("fathom.drafts").count() == 0]], "the note deleted")
  E.wait_for(E.MARK_COUNT .. " == 0", "the note's sign gone")
end

T["should move a note with its line when lines are added above it and the file is written"] = function()
  child.cmd("edit config.lua")
  child.type_keys("3G")
  note_write("on the function line")
  child.type_keys("gg", "O", "-- configuration loading", "<Esc>")
  child.cmd("write")
  E.wait_for("((" .. E.DRAFTS .. ")[1] or { anchor = {} }).anchor.line == 4", "the note on line 4")
  eq(child.api.nvim_buf_get_lines(0, 3, 4, false), { "function config.load(path)" })
end

T["should open a note's file at its line when one is picked from the list and no review is open"] = function()
  child.cmd("edit logger.lua")
  child.type_keys("3G")
  note_write("make the level configurable")
  child.cmd("edit config.lua")
  list_first_take()
  E.wait_for([[vim.fn.expand("%:t") == "logger.lua" and vim.fn.line(".") == 3]], "logger.lua at line 3")
end

T["should show a picked draft's file and line in the review when one is picked from the list in a review"] = function()
  E.files_write(repo, { ["logger.lua"] = { "local logger = {}", "", 'logger.level = "debug"', "", "return logger" } })
  child.lua([[require("fathom.drafts").draft_add({ path = "logger.lua", line = 3, type = "question", body = "why debug" })]])
  child.cmd("Fathom open")
  E.wait_ready("config.lua")
  list_first_take()
  E.wait_ready("logger.lua")
  E.wait_for([[vim.fn.line(".") == 3]], "the cursor on line 3")
end

T["should put the cursor in the old pane when the picked draft is on the old side"] = function()
  child.lua([[require("fathom.drafts").draft_add({ path = "config.lua", line = 4, side = "LEFT", type = "note", body = "dofile raised before" })]])
  child.cmd("Fathom open")
  E.wait_ready("config.lua")
  list_first_take()
  E.wait_for([[(function()
    local win_old = require("codediff.ui.lifecycle").get_windows(vim.api.nvim_get_current_tabpage())
    return vim.api.nvim_get_current_win() == win_old and vim.fn.line(".") == 4
  end)()]], "the old pane at line 4")
end

T["should save nothing and say why when the file is outside the repository"] = function()
  local dir_outside = E.tempdir()
  E.files_write(dir_outside, { ["elsewhere.lua"] = { "return 'not in the repository'" } })
  child.cmd("edit " .. vim.fn.fnameescape(dir_outside .. "/elsewhere.lua"))
  child.cmd("Fathom note")
  E.wait_for([[vim.fn.execute("messages"):find("No file line under the cursor to comment on", 1, true) ~= nil]], "the refusal")
  eq(child.lua_get([[require("fathom.drafts").count()]]), 0)
  eq(child.lua_get([[vim.api.nvim_win_get_config(0).relative]]), "")
  vim.fn.delete(dir_outside, "rf")
end

return T
