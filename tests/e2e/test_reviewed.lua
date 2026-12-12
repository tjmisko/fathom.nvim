-- Reviewed marks in a real review: marking and moving on, ]F and [F
-- skipping marked files while codediff's file keys visit all, marks that lapse
-- when a side changes, the panel's count, hunk counts and pinned header,
-- the optional toggle keys, and marks in branch reviews.
local helpers = dofile("tests/helpers.lua")
local eq, expect_match = helpers.eq, helpers.expect_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local FILE_NAMES = { "alpha.lua", "beta.lua", "gamma.lua" }
local MODULE_COMMITTED = { "local mod = {}", "", "return mod" }
local MODULE_EDITED = { "local mod = {}", "", "mod.ready = true", "", "return mod" }
local CHECK_MARK = "✓"

-- Keys for the two reviewed actions that are off by default.
local KEY_TOGGLE_STAY, KEY_MARK_NEXT = "\\vs", "\\vn"
-- Keys for codediff's own file steps: its defaults are Vim's ]f and [f, which
-- a review leaves to Vim.
local KEY_FILE_NEXT, KEY_FILE_PREV = "\\fn", "\\fp"

---@type string the case's repository
local repo

---`lines` for every file in FILE_NAMES.
---@param lines string[]
---@return table<string, string[]>
local function every_file(lines)
  local files = {}
  for _, name in ipairs(FILE_NAMES) do
    files[name] = lines
  end
  return files
end

---A repository whose topic branch edits every file, with `checkout`
---checked out.
---@param checkout "topic"|"main"
---@return string dir
local function repo_with_topic(checkout)
  local dir = E.repo_with_changes(every_file(MODULE_COMMITTED))
  E.git(dir, "switch", "-q", "-c", "topic")
  E.files_write(dir, every_file(MODULE_EDITED))
  E.git(dir, "commit", "-q", "-am", "topic edits")
  E.git(dir, "switch", "-q", checkout)
  return dir
end

---Start the case over on `dir` instead of the suite's repository.
---@param dir string
local function repo_replace(dir)
  vim.fn.delete(repo, "rf")
  repo = dir
  E.restart(repo)
end

---The panel's row for `name`, "" when it has none.
---@param name string
---@return string
local function panel_row(name)
  for _, row in ipairs(vim.split(child.lua_get(E.EXPLORER_TEXT), "\n")) do
    if row:find(name, 1, true) then
      return row
    end
  end
  return ""
end

---The files whose panel row has a check mark, comma separated.
---@return string
local function files_marked()
  return table.concat(vim.tbl_filter(function(name)
    return panel_row(name):find(CHECK_MARK, 1, true) ~= nil
  end, FILE_NAMES), ",")
end

---@param present boolean
local function check_mark_wait(present)
  local test = present and "~= nil" or "== nil"
  E.wait_for(string.format("(%s):find(%q, 1, true) %s", E.EXPLORER_TEXT, CHECK_MARK, test), present and "a check mark" or "no check mark")
end

local PANEL = [[require("fathom.diff_tab").explorer(vim.api.nvim_get_current_tabpage())]]

---The panel row the panel's cursor is on.
---@return string
local function panel_cursor_row()
  return child.lua_get(string.format([[(function()
    local panel = %s
    local row = vim.api.nvim_win_get_cursor(panel.winid)[1]
    return vim.api.nvim_buf_get_lines(panel.bufnr, row - 1, row, false)[1]
  end)()]], PANEL))
end

---The panel's winbar as drawn.
---@return string
local function panel_winbar()
  return child.lua_get(string.format([[(function()
    local panel = %s
    return vim.api.nvim_eval_statusline(vim.wo[panel.winid].winbar, { winid = panel.winid, use_winbar = true }).str
  end)()]], PANEL))
end

---The panel window's { topline, cursor line }.
local PANEL_VIEW = string.format([[(function()
  local panel = %s
  return vim.api.nvim_win_call(panel.winid, function()
    local view = vim.fn.winsaveview()
    return { view.topline, view.lnum }
  end)
end)()]], PANEL)

---The file shown in the diff, as the panel has it.
---@return string
local function file_shown()
  return child.lua_get(PANEL .. ".data.current_file_path")
end

---@return integer
local function mark_count()
  return child.lua_get([[require("fathom.reviewed").count()]])
end

---Put the cursor in the panel on the row containing `text`.
---@param text string
local function panel_row_focus(text)
  child.lua(string.format([[
    local panel = %s
    vim.api.nvim_set_current_win(panel.winid)
    for row, line in ipairs(vim.api.nvim_buf_get_lines(panel.bufnr, 0, -1, false)) do
      if line:find(%q, 1, true) then
        vim.api.nvim_win_set_cursor(panel.winid, { row, 0 })
        return
      end
    end
    error("the panel has no row with " .. %q)
  ]], PANEL, text, text))
end

local function toggle_keys_map()
  child.lua(string.format([[
    local keymaps = require("fathom.config").get().keymaps
    keymaps.toggle_reviewed_stay = %q
    keymaps.mark_reviewed_next = %q
  ]], KEY_TOGGLE_STAY, KEY_MARK_NEXT))
end

local function codediff_file_keys_set()
  child.lua(string.format([[
    local view = require("codediff.config").options.keymaps.view
    view.next_file, view.prev_file = %q, %q
  ]], KEY_FILE_NEXT, KEY_FILE_PREV))
end

local function review_open()
  child.cmd("Fathom open")
  E.wait_ready("alpha.lua")
end

---Re-render the panel: codediff only redraws it when the file list
---changes, and a changed blob needs a draw to show.
local function panel_render()
  child.lua(PANEL .. ".tree:render()")
end

---Edit the first line of the file in the modified pane and write it.
---@param file string
local function file_edit_and_write(file)
  child.type_keys("ggI-- reviewed and tidied: ", "<Esc>", ":w<CR>")
  E.wait_for(string.format([[vim.fn.readfile(%q)[1]:find("tidied", 1, true) ~= nil]], file), file .. " written")
end

local T = E.suite({
  start = function()
    repo = E.repo_with_changes(every_file(MODULE_COMMITTED), every_file(MODULE_EDITED))
    return repo
  end,
})

T["marking"] = MiniTest.new_set()

T["marking"]["should check the file in the panel and open the next one when the mark key is pressed"] = function()
  review_open()
  child.type_keys("\\vr")
  E.wait_ready("beta.lua")
  check_mark_wait(true)
  eq(files_marked(), "alpha.lua")
end

T["marking"]["should skip marked files with F keys and visit every file with codediff's file keys"] = function()
  codediff_file_keys_set()
  review_open()
  child.type_keys(KEY_FILE_NEXT)
  E.wait_ready("beta.lua")
  child.type_keys("\\vr") -- beta is marked; gamma opens
  E.wait_ready("gamma.lua")
  child.type_keys(KEY_FILE_NEXT) -- around to alpha
  E.wait_ready("alpha.lua")

  child.type_keys("]F") -- past the marked beta
  E.wait_ready("gamma.lua")
  expect_match(panel_cursor_row(), "gamma.lua", true)

  child.type_keys("[F") -- back past the marked beta
  E.wait_ready("alpha.lua")
  child.type_keys(KEY_FILE_NEXT)
  E.wait_ready("beta.lua")
  eq(files_marked(), "beta.lua")
end

T["marking"]["should drop a mark when its file changes and forget it at the next mark"] = function()
  review_open()
  child.type_keys("\\vr")
  E.wait_ready("beta.lua")
  eq(files_marked(), "alpha.lua")

  E.files_write(repo, { ["alpha.lua"] = { "local mod = {}", "", "mod.ready = false", "", "return mod" } })
  panel_render()
  check_mark_wait(false)

  -- Saving beta's mark prunes alpha's, which is for blobs no longer there.
  child.type_keys("\\vr")
  E.wait_for([[require("fathom.reviewed").count() == 1]], "the lapsed mark pruned")
  eq(files_marked(), "beta.lua")
end

T["marking"]["should say every file is reviewed and stay when the last file is marked, and clear drops the marks"] = function()
  review_open()
  for _, next_name in ipairs({ "beta.lua", "gamma.lua" }) do
    child.type_keys("\\vr")
    E.wait_ready(next_name)
  end
  child.type_keys("\\vr")
  E.wait_for([[vim.fn.execute("messages"):find("Reviewed every file (3/3)", 1, true) ~= nil]], "the every-file message")
  eq(child.lua_get([[require("fathom.diff_tab").cursor_position()]]), "gamma.lua")
  eq(files_marked(), "alpha.lua,beta.lua,gamma.lua")

  child.cmd("Fathom clear")
  check_mark_wait(false)
  E.wait_for([[vim.fn.execute("messages"):find("Reviewed marks dropped", 1, true) ~= nil]], "the clear message")
end

T["marking"]["should clear the marks when x on the finish screen ends a review with no drafts"] = function()
  review_open()
  child.type_keys("\\vr")
  E.wait_ready("beta.lua")
  child.type_keys("\\vq")
  E.wait_for([[vim.bo.filetype == "fathom_finish"]], "the finish screen")
  child.type_keys("x")
  E.wait_for([[vim.fn.tabpagenr("$") == 1]], "the review ended")
  eq(mark_count(), 0)

  review_open()
  eq(files_marked(), "")
end

T["marking"]["should keep the marks when Neovim is restarted"] = function()
  review_open()
  child.type_keys("\\vr")
  E.wait_ready("beta.lua")
  E.restart(repo)
  child.cmd("Fathom open")
  E.wait_ready("beta.lua") -- the first unmarked file
  check_mark_wait(true)
  eq(files_marked(), "alpha.lua")
end

T["marking"]["should open the first unmarked file when a review with marks is resumed"] = function()
  review_open()
  child.type_keys("\\vr")
  E.wait_ready("beta.lua")
  child.cmd("tabclose")
  child.lua([[require("fathom.diff_tab").session_detach()]])
  child.cmd("Fathom open")
  E.wait_ready("beta.lua")
end

T["marking"]["should open the first file when a review without marks is resumed"] = function()
  review_open()
  child.type_keys("]F")
  E.wait_ready("beta.lua")
  child.cmd("tabclose")
  child.lua([[require("fathom.diff_tab").session_detach()]])
  child.cmd("Fathom open")
  E.wait_ready("alpha.lua")
end

T["marking"]["should move with every key of next_file and prev_file when they are lists"] = function()
  child.lua([[
    local keymaps = require("fathom.config").get().keymaps
    keymaps.next_file = { "]F", "<C-Down>" }
    keymaps.prev_file = { "[F", "<C-Up>" }
  ]])
  review_open()
  child.type_keys("<C-Down>")
  E.wait_ready("beta.lua")
  child.type_keys("]F")
  E.wait_ready("gamma.lua")
  child.type_keys("<C-Up>")
  E.wait_ready("beta.lua")
  child.type_keys("[F")
  E.wait_ready("alpha.lua")
end

T["panel"] = MiniTest.new_set()

T["panel"]["should show the marked count out of all files in the panel's winbar"] = function()
  review_open()
  E.wait_for(string.format("vim.wo[%s.winid].winbar:find('0/3', 1, true) ~= nil", PANEL), "0/3")
  child.type_keys("\\vr")
  E.wait_ready("beta.lua")
  E.wait_for(string.format("vim.wo[%s.winid].winbar:find('1/3', 1, true) ~= nil", PANEL), "1/3")
  expect_match(panel_winbar(), "^ Changes .*1/3   $")
end

T["panel"]["should keep the winbar when the panel is scrolled"] = function()
  review_open()
  child.lua(string.format([[vim.api.nvim_win_call(%s.winid, function() vim.fn.winrestview({ topline = 3 }) end)]], PANEL))
  expect_match(panel_winbar(), "0/3", true)
end

T["panel"]["should show each file's added and changed hunk counts in one column"] = function()
  E.files_write(repo, { ["gamma.lua"] = { "local mod = { name = 'gamma' }", "", "return mod", "", "-- gamma ends here" } })
  review_open()
  E.wait_for(string.format("(%s):find('+1', 1, true) ~= nil", E.EXPLORER_TEXT), "the hunk counts")
  -- alpha: one added hunk; gamma: a changed line and an added one.
  expect_match(panel_row("alpha.lua"), "%+1  ")
  expect_match(panel_row("gamma.lua"), "%+1 ~1  ")
  eq(panel_row("beta.lua"):find("+1", 1, true), panel_row("alpha.lua"):find("+1", 1, true))
end

T["panel"]["should keep the group row scrolled out of view when the header is pinned"] = function()
  review_open()
  E.wait_for(PANEL_VIEW .. "[1] == 2", "the group row out of view")
  child.lua(string.format("vim.api.nvim_set_current_win(%s.winid)", PANEL))
  child.type_keys("gg")
  E.wait_for(PANEL_VIEW .. "[1] == 2", "the group row out of view after gg")
  eq(child.lua_get(PANEL_VIEW), { 2, 2 })
end

T["toggle keys"] = MiniTest.new_set({
  hooks = {
    pre_case = toggle_keys_map,
  },
})

T["toggle keys"]["should mark and unmark the shown file and stay on it when the stay key is pressed in a diff pane"] = function()
  review_open()
  child.type_keys(KEY_TOGGLE_STAY)
  check_mark_wait(true)
  eq(files_marked(), "alpha.lua")
  eq(file_shown(), "alpha.lua")
  child.type_keys(KEY_TOGGLE_STAY)
  check_mark_wait(false)
  eq(file_shown(), "alpha.lua")
end

T["toggle keys"]["should mark and move on and never unmark when the mark-next key is pressed on a marked file"] = function()
  codediff_file_keys_set()
  review_open()
  child.type_keys(KEY_MARK_NEXT)
  E.wait_ready("beta.lua")
  eq(files_marked(), "alpha.lua")
  child.type_keys(KEY_FILE_PREV) -- codediff's key, onto the marked alpha
  E.wait_ready("alpha.lua")
  child.type_keys(KEY_MARK_NEXT)
  E.wait_ready("beta.lua")
  eq(files_marked(), "alpha.lua")
end

T["toggle keys"]["should toggle the row under the panel's cursor and keep the shown file when the stay key is pressed in the panel"] = function()
  review_open()
  panel_row_focus("gamma.lua")
  child.type_keys(KEY_TOGGLE_STAY)
  check_mark_wait(true)
  eq(files_marked(), "gamma.lua")
  eq(file_shown(), "alpha.lua")
  child.type_keys(KEY_TOGGLE_STAY)
  check_mark_wait(false)
end

T["toggle keys"]["should do nothing when the stay key is pressed on a group row"] = function()
  review_open()
  -- The first group row is scrolled out of view; the staged group's is not.
  panel_row_focus("Staged Changes")
  child.type_keys(KEY_TOGGLE_STAY)
  vim.uv.sleep(200)
  eq(files_marked(), "")
  eq(mark_count(), 0)
end

T["toggle keys"]["should mark the row under the panel's cursor and open the next unmarked file after it when mark-next is pressed in the panel"] = function()
  review_open()
  panel_row_focus("beta.lua")
  child.type_keys(KEY_MARK_NEXT)
  E.wait_for(PANEL .. [[.data.current_file_path == "gamma.lua"]], "gamma.lua shown")
  eq(files_marked(), "beta.lua")
end

T["toggle keys"]["should keep a mark when the marked file is edited and written in the review"] = function()
  review_open()
  E.wait_for(string.format([[vim.bo.modifiable and vim.fn.maparg(%q, "n") ~= ""]], KEY_TOGGLE_STAY), "the editable pane with the keys")
  child.type_keys(KEY_TOGGLE_STAY)
  check_mark_wait(true)
  file_edit_and_write("alpha.lua")
  panel_render()
  eq(files_marked(), "alpha.lua")
  eq(mark_count(), 1)
end

T["toggle keys"]["should leave an unmarked file unmarked when it is edited and written in the review"] = function()
  review_open()
  E.wait_for(string.format([[vim.bo.modifiable and vim.fn.maparg(%q, "n") ~= ""]], KEY_TOGGLE_STAY), "the editable pane with the keys")
  file_edit_and_write("alpha.lua")
  eq(files_marked(), "")
  eq(mark_count(), 0)
end

T["branch reviews"] = MiniTest.new_set()

T["branch reviews"]["should keep a mark when the checked-out branch's marked file is edited and written"] = function()
  repo_replace(repo_with_topic("topic"))
  toggle_keys_map()
  child.cmd("Fathom branch topic main")
  E.wait_ready("alpha.lua")
  E.wait_for([[vim.bo.modifiable]], "the editable pane")
  child.type_keys(KEY_TOGGLE_STAY)
  check_mark_wait(true)
  file_edit_and_write("alpha.lua")
  panel_render()
  eq(files_marked(), "alpha.lua")
  eq(mark_count(), 1)
end

T["branch reviews"]["should mark and move on with no message when mark-next is pressed again and again on a branch not checked out"] = function()
  repo_replace(repo_with_topic("main"))
  toggle_keys_map()
  child.cmd("Fathom branch topic main")
  E.wait_ready("alpha.lua")
  child.cmd("messages clear")
  child.type_keys(KEY_MARK_NEXT)
  E.wait_ready("beta.lua")
  child.type_keys(KEY_MARK_NEXT)
  E.wait_ready("gamma.lua")
  eq(files_marked(), "alpha.lua,beta.lua")
  -- With cmdheight=0 a message brings a hit-enter prompt that eats a key.
  eq(child.lua_get([[vim.trim(vim.fn.execute("messages"))]]), "")
end

for _, branch_case in ipairs({
  { checkout = "topic", what = "the branch is checked out (its new side is the working tree)" },
  { checkout = "main", what = "the branch is not checked out (its new side is a commit)" },
}) do
  T["branch reviews"]["should mark, then find nowhere else to go with F, when " .. branch_case.what] = function()
    repo_replace(repo_with_topic(branch_case.checkout))
    child.cmd("Fathom branch topic")
    E.wait_ready("alpha.lua")
    child.type_keys("\\vr")
    E.wait_ready("beta.lua")
    check_mark_wait(true)
    expect_match(panel_row("alpha.lua"), CHECK_MARK, true)
    child.type_keys("\\vr")
    E.wait_ready("gamma.lua")

    -- Every other file is marked.
    child.type_keys("]F")
    E.wait_for([[vim.fn.execute("messages"):find("Every other file is reviewed", 1, true) ~= nil]], "the nowhere-to-go message")
    eq(child.lua_get([[require("fathom.diff_tab").cursor_position()]]), "gamma.lua")
  end
end

return T
