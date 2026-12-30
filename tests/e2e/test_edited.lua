-- Drafts in a local review while its files are edited in the diff: a comment
-- goes on the code the cursor is on, written or not, and stays on it. The PR
-- side of this, where lines are a commit's, is in test_threads.lua.
local E = dofile("tests/e2e/helpers.lua")()
local child, eq, expect_match = E.child, E.eq, E.expect_match

---@param edited boolean
---@return string[]
local function numbered_lines(edited)
  local lines = {}
  for number = 1, 30 do
    lines[number] = string.format("local x%d = %d", number, number)
  end
  if edited then
    lines[15] = "local x15 = 'changed'"
  end
  return lines
end

---@type string the case's repository: api.lua with line 15 edited
local repo

local T = E.suite({
  start = function()
    repo = E.repo_with_changes({ ["api.lua"] = numbered_lines(false) }, { ["api.lua"] = numbered_lines(true) })
    return repo
  end,
  before = function()
    child.lua([[
      _G.notes = {}
      vim.notify = function(message) table.insert(_G.notes, message) end
    ]])
  end,
})

---Lines with a sign, and their text: "16 local x15 = 'changed'".
local SIGNED = [[(function()
  local out = {}
  local ns = require("fathom.ui.signs").namespace
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
    if mark[4].sign_text then
      table.insert(out, (mark[2] + 1) .. " " .. vim.api.nvim_buf_get_lines(0, mark[2], mark[2] + 1, false)[1])
    end
  end
  return out
end)()]]

local function signed_wait(expected, what)
  E.wait_for(string.format("vim.deep_equal(%s, %s)", SIGNED, vim.inspect(expected, { newline = " ", indent = "" })), what)
end

local function review_open()
  child.cmd("Fathom open")
  E.wait_ready("api.lua")
end

---Comment on a line through the float.
local function comment(line, text)
  local count = child.lua_get([[require("fathom.drafts").count()]])
  child.type_keys(line .. "G", ":lua require('fathom.drafts').add_at_cursor()<CR>")
  E.wait_for(E.IN_POPUP, "the compose float")
  child.type_keys(text, "<C-s>")
  E.wait_for(string.format([[require("fathom.drafts").count() == %d]], count + 1), "the comment saved")
  E.wait_for(E.BACK_IN_DIFF, "the cursor back")
end

local function lines_stored()
  return child.lua_get([[vim.tbl_map(function(draft) return draft.anchor.line end, ]] .. E.DRAFTS .. ")")
end

T["should keep a draft on its line when lines are added above it in the diff and written"] = function()
  review_open()
  comment(15, "about x15")
  signed_wait({ "15 local x15 = 'changed'" }, "the sign")
  child.type_keys("gg", "O-- new<Esc>", ":w<CR>")
  E.wait_for([[vim.deep_equal(]] .. E.DRAFTS .. [[[1].anchor.line, 16)]], "the draft moved")
  child.lua([[require("fathom.ui.signs").refresh()]])
  eq(child.lua_get(SIGNED), { "16 local x15 = 'changed'" })
end

T["should keep every note on its code when a second one is made before the file is written"] = function()
  child.cmd("edit api.lua")
  comment(15, "about x15")
  child.type_keys("gg", "O-- a<CR>-- b<Esc>")
  signed_wait({ "17 local x15 = 'changed'" }, "the sign moved with the text")
  comment(22, "about x20")
  signed_wait({ "17 local x15 = 'changed'", "22 local x20 = 20" }, "both signs on their code")
  -- Stored on the file as it is on disk.
  eq(lines_stored(), { 15, 20 })
  child.type_keys(":w<CR>")
  E.wait_for([[vim.deep_equal(vim.tbl_map(function(d) return d.anchor.line end, ]] .. E.DRAFTS .. [[), { 17, 22 })]], "both moved")
  eq(child.lua_get(SIGNED), { "17 local x15 = 'changed'", "22 local x20 = 20" })
end

T["should say to write the file when the cursor is on a line that is not on disk"] = function()
  child.cmd("edit api.lua")
  child.type_keys("gg", "O-- a<Esc>")
  child.lua([[require("fathom.drafts").add_at_cursor()]])
  expect_match(child.lua_get([[_G.notes[#_G.notes] ]]), "Line 1 changed since the file was written: :w it, then comment", true)
  eq(child.lua_get([[vim.api.nvim_win_get_config(0).relative]]), "")
end

T["should find the draft under the cursor when the file is edited and not written"] = function()
  child.cmd("edit api.lua")
  comment(15, "about x15")
  child.type_keys("gg", "O-- a<CR>-- b<Esc>", "17G")
  eq(child.lua_get([[(require("fathom.drafts").draft_under_cursor() or {}).body]]), "about x15")
  child.type_keys("15G")
  eq(child.lua_get([[require("fathom.drafts").draft_under_cursor() == nil]]), true)
  child.type_keys("1G", ":lua require('fathom.drafts').goto_next()<CR>")
  eq(child.fn.line("."), 17)
end

T["should save a comment on its line when :wqa writes the edited file first"] = function()
  child.cmd("edit api.lua")
  child.type_keys("gg", "O-- a<CR>-- b<Esc>", "17G", ":Fathom note<CR>")
  E.wait_for(E.IN_POPUP, "the compose float")
  child.type_keys("about x15", "<Esc>", ":wall<CR>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "the comment saved")
  eq(lines_stored(), { 17 })
end

T["should keep the notes where they were when the edits are thrown away with :e!"] = function()
  child.cmd("edit api.lua")
  comment(15, "about x15")
  child.type_keys("gg", "O-- a<CR>-- b<Esc>", ":e!<CR>")
  signed_wait({ "15 local x15 = 'changed'" }, "the sign back")
  child.type_keys(":w<CR>")
  eq(lines_stored(), { 15 })
end

T["should comment on the disk's line when the pane shows the staged version"] = function()
  E.git(repo, "add", "api.lua")
  local lines = numbered_lines(true)
  table.insert(lines, 1, "-- on disk only")
  vim.fn.writefile(lines, repo .. "/api.lua")
  review_open()
  -- The staged entry: HEAD against the index.
  child.lua([[
    local explorer = require("fathom.diff_tab").explorer(vim.api.nvim_get_current_tabpage())
    for _, node in ipairs(require("codediff.ui.explorer.tree").get_all_files(explorer.tree)) do
      if node.data.group == "staged" then explorer.on_file_select(node.data) end
    end
  ]])
  E.wait_for([[(function()
    local _, buf = require("fathom.diff_tab").buffers()
    return buf ~= nil and vim.api.nvim_buf_get_name(buf):find(":0/", 1, true) ~= nil and vim.api.nvim_buf_line_count(buf) == 30
  end)()]], "the index in the new pane")
  child.lua([[
    local _, win = require("fathom.diff_tab").windows(vim.api.nvim_get_current_tabpage())
    vim.api.nvim_set_current_win(win)
  ]])
  comment(15, "about x15")
  eq(lines_stored(), { 16 })
end

return T
