-- Text typed in the comment float is never lost: a write saves it at once, a
-- write that fails leaves it on screen, and text left unsaved comes back
-- where it was written.
local E = dofile("tests/e2e/helpers.lua")()
local child, eq, expect_match = E.child, E.eq, E.expect_match

---@type string the case's repository: api.lua with line 2 edited
local repo

local T = E.suite({
  start = function()
    repo = E.repo_with_changes({ ["api.lua"] = { "one", "two", "three", "four" } }, { ["api.lua"] = { "one", "TWO", "three", "four" } })
    return repo
  end,
  before = function()
    child.lua([[
      _G.notes = {}
      vim.notify = function(message) table.insert(_G.notes, message) end
    ]])
  end,
})

local NOTES = [[table.concat(_G.notes, "\n")]]
local IN_COMMENT = [[vim.api.nvim_buf_get_name(0):find("fathom://comment/", 1, true) ~= nil]]

local function review_open()
  child.cmd("Fathom open")
  E.wait_ready("api.lua")
end

---Open the float on `line` of the file shown.
local function float_open(line)
  child.type_keys(line .. "G", ":lua require('fathom.drafts').add_at_cursor()<CR>")
  E.wait_for(E.IN_POPUP, "the compose float")
end

local function float_lines()
  return child.api.nvim_buf_get_lines(0, 0, -1, false)
end

local function bodies()
  return child.lua_get("vim.tbl_map(function(draft) return draft.body end, " .. E.DRAFTS .. ")")
end

T["should save the comment when :wqa in the float quits Neovim"] = function()
  review_open()
  float_open(2)
  child.type_keys("typed", "<Esc>")
  -- The child quits, which cuts the call off.
  pcall(child.type_keys, ":wqa<CR>")
  vim.uv.sleep(300)
  E.restart(repo)
  eq(bodies(), { "typed" })
end

T["should keep the float open with the text when the comment cannot be saved"] = function()
  review_open()
  float_open(2)
  child.lua([[
    local core_review = require("fathom.core.review")
    _G.save_real = core_review.review_save
    core_review.review_save = function() return nil, "disk full" end
  ]])
  child.type_keys("typed", "<C-s>", "<Esc>")
  eq(child.lua_get(IN_COMMENT), true)
  -- <Esc> closes nothing here: it only left Insert mode.
  pcall(child.type_keys, ":wq<CR>")
  eq(child.lua_get(IN_COMMENT), true)
  eq(float_lines(), { "typed" })
  expect_match(child.lua_get(NOTES), "Could not save the draft: disk full. The text is still here", true)
  child.lua([[require("fathom.core.review").review_save = _G.save_real]])
  child.type_keys(":wq<CR>")
  E.wait_for(E.BACK_IN_DIFF, "the float closed")
  eq(bodies(), { "typed" })
end

T["should not open the float when a submit has frozen the drafts"] = function()
  review_open()
  child.lua([[
    local drafts, core_review = require("fathom.drafts"), require("fathom.core.review")
    assert(drafts.draft_add({ path = "api.lua", line = 1, body = "first" }))
    local review = drafts.review_current()
    assert(core_review.review_submission_begin(review))
    assert(core_review.review_save(review))
  ]])
  for _, action in ipairs({ "add_at_cursor", "file_comment" }) do
    child.type_keys("2G")
    child.lua("_G.notes = {}")
    child.lua(string.format("require('fathom.drafts').%s()", action))
    expect_match(child.lua_get(NOTES), "A submit of this review has not finished", true)
    eq(child.lua_get([[vim.api.nvim_win_get_config(0).relative]]), "")
  end
  child.type_keys("1G", "\\ve")
  eq(child.lua_get([[vim.api.nvim_win_get_config(0).relative]]), "")
end

T["should put text back, with its type, when the float was cancelled and opens on the same line again"] = function()
  review_open()
  float_open(2)
  child.type_keys("<Tab>", "half a thought", "<Esc>", "<Esc>")
  E.wait_for(E.BACK_IN_DIFF, "the float closed")
  eq(bodies(), {})
  expect_match(child.lua_get(NOTES), "Not saved; the text comes back when you write here again", true)
  float_open(3)
  eq(float_lines(), { "" })
  child.type_keys("<Esc>", "q")
  float_open(2)
  eq(float_lines(), { "half a thought" })
  expect_match(child.lua_get(NOTES), "The text you left unsaved here is back", true)
  child.type_keys("<C-s>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "the comment saved")
  eq(child.lua_get(E.DRAFT_SUMMARY), "suggestion@api.lua:2")
  -- Saved text does not come back.
  child.type_keys(":Fathom delete<CR>", "1<CR>")
  E.wait_for([[require("fathom.drafts").count() == 0]], "the draft deleted")
  float_open(2)
  eq(float_lines(), { "" })
end

T["should drop text put back when it is undone and the float is closed"] = function()
  review_open()
  float_open(2)
  child.type_keys("no", "<Esc>", ":q!<CR>")
  E.wait_for(E.BACK_IN_DIFF, "the float closed")
  float_open(2)
  child.type_keys("<Esc>", "u")
  eq(float_lines(), { "" })
  child.type_keys(":q<CR>")
  E.wait_for(E.BACK_IN_DIFF, "the float closed")
  float_open(2)
  eq(float_lines(), { "" })
end

T["should keep the text when the tab under the float is closed"] = function()
  review_open()
  float_open(2)
  child.type_keys("stranded", "<Esc>", ":tabclose!<CR>")
  E.wait_for([[require("fathom.review_local").session == nil]], "the review gone")
  review_open()
  float_open(2)
  eq(float_lines(), { "stranded" })
end

T["should keep the edit of a draft that was left unsaved"] = function()
  review_open()
  child.lua([[assert(require("fathom.drafts").draft_add({ path = "api.lua", line = 2, body = "as saved" }))]])
  child.type_keys("2G", "\\ve")
  E.wait_for(E.IN_POPUP, "the draft to edit")
  child.type_keys("<Esc>", "A, and more", "<Esc>", "q")
  E.wait_for(E.BACK_IN_DIFF, "the float closed")
  eq(bodies(), { "as saved" })
  child.type_keys("\\ve")
  E.wait_for(E.IN_POPUP, "the draft to edit")
  eq(float_lines(), { "as saved, and more" })
end

T["should keep the text window when the row of types is closed, and never give that row the cursor"] = function()
  review_open()
  float_open(2)
  child.type_keys("typed", "<Esc>", "<C-w>w")
  local type_win = child.lua_get([[(function()
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local config = vim.api.nvim_win_get_config(win)
      if config.relative ~= "" and config.focusable == false then return win end
    end
    return -1
  end)()]])
  eq(type_win ~= -1 and type_win ~= child.api.nvim_get_current_win(), true)
  child.lua([[vim.api.nvim_win_close(...,  true)]], { type_win })
  child.lua([[for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then vim.api.nvim_set_current_win(win) end
  end]])
  vim.uv.sleep(100)
  eq(float_lines(), { "typed" })
  child.type_keys(":wq<CR>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "the comment saved")
end

T["should give the thread float the cursor back after e edits its draft"] = function()
  review_open()
  child.lua([[assert(require("fathom.drafts").draft_add({ path = "api.lua", line = 2, body = "as saved" }))]])
  child.type_keys("2G", "\\vt")
  E.wait_for([[vim.bo.filetype == "fathom_thread"]], "the thread float")
  child.type_keys("e")
  E.wait_for(E.IN_POPUP, "the draft to edit")
  child.type_keys("<Esc>", "A!", "<C-s>")
  E.wait_for([[vim.bo.filetype == "fathom_thread"]], "the thread float again")
  vim.uv.sleep(100)
  eq(child.lua_get([[{ vim.bo.filetype, vim.fn.mode() }]]), { "fathom_thread", "n" })
  eq(bodies(), { "as saved!" })
end

return T
