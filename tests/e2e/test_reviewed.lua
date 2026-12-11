-- Marking files as reviewed: r marks and moves on, <Tab> skips reviewed files,
-- ]f still visits every file, and a mark drops when the file changes.
local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local sandbox = E.sandbox()

local FILES = { "a.lua", "b.lua", "c.lua" }

local function make_repo()
  local dir = E.tempdir()
  for _, name in ipairs(FILES) do
    vim.fn.writefile({ "local M = {}", "", "return M" }, dir .. "/" .. name)
  end
  E.git(dir, "init", "-q", "--initial-branch=main")
  E.git(dir, "add", ".")
  E.git(dir, "commit", "-q", "-m", "init")
  for _, name in ipairs(FILES) do
    vim.fn.writefile({ "local M = {}", "", "M.changed = true", "", "return M" }, dir .. "/" .. name)
  end
  return dir
end

---The explorer row for `name`, so tests can look for the check mark on it.
local function row(name)
  for _, line in ipairs(vim.split(child.lua_get(E.EXPLORER_TEXT), "\n")) do
    if line:find(name, 1, true) then
      return line
    end
  end
  return ""
end

local function reviewed_rows()
  local rows = {}
  for _, name in ipairs(FILES) do
    if row(name):find("✓", 1, true) then
      table.insert(rows, name)
    end
  end
  return table.concat(rows, ",")
end

---The explorer row under the explorer window's cursor.
local function explorer_cursor_row()
  return child.lua_get([[(function()
    local e = require("fathom.hooks").get_explorer(vim.api.nvim_get_current_tabpage())
    local line = vim.api.nvim_win_get_cursor(e.winid)[1]
    return vim.api.nvim_buf_get_lines(e.bufnr, line - 1, line, false)[1]
  end)()]])
end

local repo

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      vim.fn.delete(sandbox .. "/data/nvim/fathom", "rf")
      repo = make_repo()
      E.restart(repo)
    end,
    post_case = function()
      if repo then
        vim.fn.delete(repo, "rf")
      end
    end,
    post_once = function()
      child.stop()
      vim.fn.delete(sandbox, "rf")
    end,
  },
})

local function open_review()
  child.cmd("Fathom open")
  E.wait_ready("a.lua")
end

T["r marks the file and moves to the next one"] = function()
  open_review()
  child.type_keys("r")
  E.wait_ready("b.lua")
  E.wait_for(string.format([[(%s):find("✓", 1, true) ~= nil]], E.EXPLORER_TEXT), "check mark")
  eq(reviewed_rows(), "a.lua")
end

T["<Tab> skips reviewed files and ]f does not"] = function()
  open_review()
  child.type_keys("]f")
  E.wait_ready("b.lua")
  child.type_keys("r") -- marks b.lua, moves to c.lua
  E.wait_ready("c.lua")
  child.type_keys("]f")
  E.wait_ready("a.lua")

  child.type_keys("<Tab>")
  E.wait_ready("c.lua")
  expect_match(explorer_cursor_row(), "c%.lua")

  child.type_keys("]f") -- wraps to a.lua
  E.wait_ready("a.lua")
  child.type_keys("]f")
  E.wait_ready("b.lua")
  eq(reviewed_rows(), "b.lua")
end

T["a mark drops when the file changes"] = function()
  open_review()
  child.type_keys("r")
  E.wait_ready("b.lua")
  eq(reviewed_rows(), "a.lua")

  vim.fn.writefile({ "local M = {}", "", "M.changed = 2", "", "return M" }, repo .. "/a.lua")
  -- codediff only re-renders when the file list changes; any render picks up the new blobs
  child.lua([[require("fathom.hooks").get_explorer(vim.api.nvim_get_current_tabpage()).tree:render()]])
  E.wait_for(string.format([[(%s):find("✓", 1, true) == nil]], E.EXPLORER_TEXT), "check mark gone")

  -- The next save drops the stale mark of a.lua
  child.type_keys("r")
  E.wait_for([[require("fathom.reviewed").count() == 1]], "stale mark pruned")
  eq(reviewed_rows(), "b.lua")
end

---The explorer window's winbar, evaluated.
local function winbar_text()
  return child.lua_get([[(function()
    local e = require("fathom.hooks").get_explorer(vim.api.nvim_get_current_tabpage())
    return vim.api.nvim_eval_statusline(vim.wo[e.winid].winbar, { winid = e.winid, use_winbar = true }).str
  end)()]])
end

T["should pin the reviewed count in the panel's winbar when a file is marked"] = function()
  open_review()
  E.wait_for(string.format([[(%s):find("0/3", 1, true) ~= nil]], "vim.wo[require('fathom.hooks').get_explorer(vim.api.nvim_get_current_tabpage()).winid].winbar"), "0/3")
  child.type_keys("r")
  E.wait_ready("b.lua")
  E.wait_for(string.format([[(%s):find("1/3", 1, true) ~= nil]], "vim.wo[require('fathom.hooks').get_explorer(vim.api.nvim_get_current_tabpage()).winid].winbar"), "1/3")
  expect_match(winbar_text(), "^ Changes .*1/3   $")
end

T["should keep the winbar header visible when the panel scrolls"] = function()
  open_review()
  child.lua([[(function()
    local e = require("fathom.hooks").get_explorer(vim.api.nvim_get_current_tabpage())
    vim.api.nvim_win_call(e.winid, function() vim.fn.winrestview({ topline = 3 }) end)
  end)()]])
  expect_match(winbar_text(), "0/3")
end

T["should show each file's hunk counts on its row when the file has changes"] = function()
  vim.fn.writefile({ "local M = { x = 1 }", "", "return M", "", "-- end" }, repo .. "/c.lua")
  open_review()
  -- a.lua: one added hunk; c.lua: one changed line and lines added at the end
  E.wait_for(string.format([[(%s):find("+1", 1, true) ~= nil]], E.EXPLORER_TEXT), "hunk counts")
  expect_match(row("a.lua"), "%+1  ")
  expect_match(row("c.lua"), "%+1 ~1  ")
  local a_col = row("a.lua"):find("+1", 1, true)
  eq(row("b.lua"):find("+1", 1, true), a_col)
end

T["should open the first unreviewed file when a review with marks is resumed"] = function()
  open_review()
  child.type_keys("r") -- marks a.lua
  E.wait_ready("b.lua")
  child.cmd("tabclose")
  child.lua([[require("fathom.hooks").on_session_closed()]])
  child.cmd("Fathom open")
  E.wait_ready("b.lua")
  eq(child.lua_get([[require("fathom.hooks").get_cursor_position()]]), "b.lua")
end

T["should open the first file when a resumed review has no marks"] = function()
  open_review()
  child.cmd("tabclose")
  child.lua([[require("fathom.hooks").on_session_closed()]])
  child.cmd("Fathom open")
  E.wait_ready("a.lua")
end

local EXPLORER_VIEW = [[(function()
  local e = require("fathom.hooks").get_explorer(vim.api.nvim_get_current_tabpage())
  return vim.api.nvim_win_call(e.winid, function()
    local view = vim.fn.winsaveview()
    return { view.topline, view.lnum }
  end)
end)()]]

T["should keep the group row out of view when the panel has a pinned header"] = function()
  open_review()
  E.wait_for(EXPLORER_VIEW .. "[1] == 2", "group row scrolled out")
  -- Moving onto it in the panel scrolls it out again
  child.lua([[(function()
    local e = require("fathom.hooks").get_explorer(vim.api.nvim_get_current_tabpage())
    vim.api.nvim_set_current_win(e.winid)
  end)()]])
  child.type_keys("gg")
  E.wait_for(EXPLORER_VIEW .. "[1] == 2", "group row scrolled out after gg")
  eq(child.lua_get(EXPLORER_VIEW), { 2, 2 })
end

T["should move between files with every key when next_file and prev_file are lists"] = function()
  child.lua([[
    local km = require("fathom.config").get().keymaps
    km.next_file, km.prev_file = { "<Tab>", "<C-Down>" }, { "<S-Tab>", "<C-Up>" }
  ]])
  open_review()
  child.type_keys("<C-Down>")
  E.wait_ready("b.lua")
  child.type_keys("<C-Down>")
  E.wait_ready("c.lua")
  child.type_keys("<C-Up>")
  E.wait_ready("b.lua")
  child.type_keys("<Tab>")
  E.wait_ready("c.lua")
end

T["r on the last file says all files are reviewed, and :Fathom clear drops the marks"] = function()
  open_review()
  child.type_keys("r")
  E.wait_ready("b.lua")
  child.type_keys("r")
  E.wait_ready("c.lua")
  child.type_keys("r")
  E.wait_for([[vim.fn.execute("messages"):find("All files reviewed (3/3)", 1, true) ~= nil]], "all reviewed message")
  eq(child.lua_get([[require("fathom.hooks").get_cursor_position()]]), "c.lua")
  eq(reviewed_rows(), "a.lua,b.lua,c.lua")

  child.cmd("Fathom clear")
  E.wait_for(string.format([[(%s):find("✓", 1, true) == nil]], E.EXPLORER_TEXT), "marks cleared")
  E.wait_for([[vim.fn.execute("messages"):find("Reviewed marks cleared", 1, true) ~= nil]], "clear message")
end

T["x on the finish screen clears the marks even with no comments"] = function()
  open_review()
  child.type_keys("r")
  E.wait_ready("b.lua")
  child.type_keys("q")
  E.wait_for([[vim.bo.filetype == "fathom_finish"]], "the finish screen")
  child.type_keys("x")
  E.wait_for([[vim.fn.tabpagenr("$") == 1]], "review closed")
  eq(child.lua_get([[require("fathom.reviewed").count()]]), 0)

  open_review()
  eq(reviewed_rows(), "")
end

T["marks persist across restarts"] = function()
  open_review()
  child.type_keys("r")
  E.wait_ready("b.lua")
  E.restart(repo)
  child.cmd("Fathom open")
  E.wait_ready("b.lua") -- resumes on the first unreviewed file
  E.wait_for(string.format([[(%s):find("✓", 1, true) ~= nil]], E.EXPLORER_TEXT), "check mark after restart")
  eq(reviewed_rows(), "a.lua")
end

local function map_toggles()
  child.lua([[
    local km = require("fathom.config").get().keymaps
    km.toggle_reviewed_stay = "<Space><Space>"
    km.mark_reviewed_next = "<C-CR>"
  ]])
end

---Focus the file panel with its cursor on the row for `name`.
local function focus_explorer_row(name)
  child.lua(string.format([[
    local e = require("fathom.hooks").get_explorer(vim.api.nvim_get_current_tabpage())
    vim.api.nvim_set_current_win(e.winid)
    for line, text in ipairs(vim.api.nvim_buf_get_lines(e.bufnr, 0, -1, false)) do
      if text:find(%q, 1, true) then
        vim.api.nvim_win_set_cursor(e.winid, { line, 0 })
        return
      end
    end
    error("no explorer row for " .. %q)
  ]], name, name))
end

local OPEN_FILE = [[require("fathom.hooks").get_explorer(vim.api.nvim_get_current_tabpage()).data.current_file_path]]

local function open_file()
  return child.lua_get(OPEN_FILE)
end

T["should toggle the open file and stay on it when toggle_reviewed_stay is pressed in a diff pane"] = function()
  map_toggles()
  open_review()
  child.type_keys("<Space><Space>")
  E.wait_for(string.format([[(%s):find("✓", 1, true) ~= nil]], E.EXPLORER_TEXT), "check mark")
  eq(reviewed_rows(), "a.lua")
  eq(open_file(), "a.lua")

  child.type_keys("<Space><Space>")
  E.wait_for(string.format([[(%s):find("✓", 1, true) == nil]], E.EXPLORER_TEXT), "check mark gone")
  eq(open_file(), "a.lua")
end

T["should never unmark and should move to the next unreviewed file when mark_reviewed_next is pressed"] = function()
  map_toggles()
  open_review()
  child.type_keys("<C-CR>")
  E.wait_ready("b.lua")
  eq(reviewed_rows(), "a.lua")

  child.type_keys("[f") -- back to the reviewed a.lua
  E.wait_ready("a.lua")
  child.type_keys("<C-CR>")
  E.wait_ready("b.lua")
  eq(reviewed_rows(), "a.lua")
end

T["should toggle the row under the cursor and keep the open file when toggle_reviewed_stay is pressed in the file panel"] = function()
  map_toggles()
  open_review()
  focus_explorer_row("c.lua")
  child.type_keys("<Space><Space>")
  E.wait_for(string.format([[(%s):find("✓", 1, true) ~= nil]], E.EXPLORER_TEXT), "check mark")
  eq(reviewed_rows(), "c.lua")
  eq(open_file(), "a.lua")

  child.type_keys("<Space><Space>")
  E.wait_for(string.format([[(%s):find("✓", 1, true) == nil]], E.EXPLORER_TEXT), "check mark gone")
end

T["should ignore group rows when toggle_reviewed_stay is pressed on them in the file panel"] = function()
  map_toggles()
  open_review()
  -- The first group row is scrolled out of view; the staged one stays
  focus_explorer_row("Staged Changes")
  child.type_keys("<Space><Space>")
  vim.uv.sleep(200)
  eq(reviewed_rows(), "")
  eq(child.lua_get([[require("fathom.reviewed").count()]]), 0)
end

T["should mark the row under the cursor and open the next unreviewed file after it when mark_reviewed_next is pressed in the file panel"] = function()
  map_toggles()
  open_review()
  focus_explorer_row("b.lua")
  child.type_keys("<C-CR>")
  E.wait_for(OPEN_FILE .. [[ == "c.lua"]], "c.lua open")
  eq(reviewed_rows(), "b.lua")
end

T["should keep working on each file and print nothing when mark_reviewed_next is pressed repeatedly in branch mode"] = function()
  vim.fn.delete(repo, "rf")
  repo = E.tempdir()
  E.git(repo, "init", "-q", "--initial-branch=main")
  for _, name in ipairs(FILES) do
    vim.fn.writefile({ "local M = {}", "", "return M" }, repo .. "/" .. name)
  end
  E.git(repo, "add", ".")
  E.git(repo, "commit", "-q", "-m", "base")
  E.git(repo, "checkout", "-q", "-b", "feature")
  for _, name in ipairs(FILES) do
    vim.fn.writefile({ "local M = {}", "", "M.x = 2", "", "return M" }, repo .. "/" .. name)
  end
  E.git(repo, "commit", "-q", "-am", "feature work")
  E.git(repo, "checkout", "-q", "main")
  E.restart(repo)
  map_toggles()
  child.cmd("Fathom branch feature main")
  E.wait_ready("a.lua")
  child.cmd("messages clear")

  child.type_keys("<C-CR>")
  E.wait_ready("b.lua")
  child.type_keys("<C-CR>")
  E.wait_ready("c.lua")
  eq(reviewed_rows(), "a.lua,b.lua")
  -- With cmdheight=0 any message raises a hit-enter prompt that eats the next key.
  eq(child.lua_get([[vim.trim(vim.fn.execute("messages"))]]), "")
end

local function editable()
  child.lua([[require("fathom.config").get().codediff.readonly = false]])
end

local function open_editable_review()
  child.cmd("Fathom open")
  E.wait_for([[require("fathom.hooks").get_cursor_position() == "a.lua"]], "a.lua open", 15000)
  E.wait_for([[vim.bo.modifiable and vim.fn.maparg("<Space><Space>", "n") ~= ""]], "editable right pane", 15000)
end

local function mark_count()
  return child.lua_get([[require("fathom.reviewed").count()]])
end

T["should keep the mark when a reviewed file is edited and written in the review"] = function()
  map_toggles()
  editable()
  open_editable_review()
  child.type_keys("<Space><Space>")
  E.wait_for(string.format([[(%s):find("✓", 1, true) ~= nil]], E.EXPLORER_TEXT), "check mark")

  child.type_keys("ggI-- tidy ", "<Esc>", ":w<CR>")
  E.wait_for([[vim.fn.readfile("a.lua")[1]:find("tidy", 1, true) ~= nil]], "file written")
  child.lua([[require("fathom.hooks").get_explorer(vim.api.nvim_get_current_tabpage()).tree:render()]])
  eq(reviewed_rows(), "a.lua")
  eq(mark_count(), 1)
end

T["should leave an unreviewed file unreviewed when it is edited and written"] = function()
  map_toggles()
  editable()
  open_editable_review()
  child.type_keys("ggI-- tidy ", "<Esc>", ":w<CR>")
  E.wait_for([[vim.fn.readfile("a.lua")[1]:find("tidy", 1, true) ~= nil]], "file written")
  eq(reviewed_rows(), "")
  eq(mark_count(), 0)
end

T["should keep the mark on own edits when reviewing the checked-out branch against its base"] = function()
  vim.fn.delete(repo, "rf")
  repo = E.tempdir()
  E.git(repo, "init", "-q", "--initial-branch=main")
  for _, name in ipairs(FILES) do
    vim.fn.writefile({ "local M = {}", "", "return M" }, repo .. "/" .. name)
  end
  E.git(repo, "add", ".")
  E.git(repo, "commit", "-q", "-m", "base")
  E.git(repo, "checkout", "-q", "-b", "feature")
  for _, name in ipairs(FILES) do
    vim.fn.writefile({ "local M = {}", "", "M.x = 2", "", "return M" }, repo .. "/" .. name)
  end
  E.git(repo, "commit", "-q", "-am", "feature work")
  E.restart(repo)
  map_toggles()
  editable()
  child.cmd("Fathom branch feature main")
  E.wait_for([[require("fathom.hooks").get_cursor_position() == "a.lua"]], "a.lua open", 15000)
  E.wait_for([[vim.bo.modifiable]], "editable right pane", 15000)

  child.type_keys("<Space><Space>")
  E.wait_for(string.format([[(%s):find("✓", 1, true) ~= nil]], E.EXPLORER_TEXT), "check mark")
  child.type_keys("ggI-- tidy ", "<Esc>", ":w<CR>")
  E.wait_for([[vim.fn.readfile("a.lua")[1]:find("tidy", 1, true) ~= nil]], "file written")
  child.lua([[require("fathom.hooks").get_explorer(vim.api.nvim_get_current_tabpage()).tree:render()]])
  eq(reviewed_rows(), "a.lua")
  eq(mark_count(), 1)
end

-- Revision mode: the old side comes from the base commit and the new side from
-- the target commit or the working tree.
local function make_branch_repo()
  local dir = E.tempdir()
  E.git(dir, "init", "-q", "--initial-branch=main")
  vim.fn.writefile({ "local M = {}", "", "return M" }, dir .. "/api.lua")
  vim.fn.writefile({ "local M = {}", "", "return M" }, dir .. "/utils.lua")
  E.git(dir, "add", ".")
  E.git(dir, "commit", "-q", "-m", "base")
  E.git(dir, "checkout", "-q", "-b", "feature")
  vim.fn.writefile({ "local M = {}", "", "M.x = 2", "", "return M" }, dir .. "/api.lua")
  vim.fn.writefile({ "local M = {}", "", "M.x = 2", "", "return M" }, dir .. "/utils.lua")
  E.git(dir, "commit", "-q", "-am", "feature work")
  return dir
end

for _, case in ipairs({
  { name = "current branch (working tree side)", checkout = "feature" },
  { name = "another branch (commit side)", checkout = "main" },
}) do
  T["revision mode marks and skips: " .. case.name] = function()
    vim.fn.delete(repo, "rf")
    repo = make_branch_repo()
    E.git(repo, "checkout", "-q", case.checkout)
    E.restart(repo)
    child.cmd("Fathom branch feature")
    E.wait_ready("api.lua")
    child.type_keys("r")
    E.wait_ready("utils.lua")
    E.wait_for(string.format([[(%s):find("✓", 1, true) ~= nil]], E.EXPLORER_TEXT), "check mark")
    expect_match(row("api.lua"), "✓")

    child.type_keys("<Tab>") -- api.lua is reviewed, so there is nowhere else to go
    E.wait_for([[vim.fn.execute("messages"):find("No other unreviewed files", 1, true) ~= nil]], "nowhere to go")
    eq(child.lua_get([[require("fathom.hooks").get_cursor_position()]]), "utils.lua")
  end
end

return T
