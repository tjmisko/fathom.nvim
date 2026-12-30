-- ui/picker.lua: the rows the pickers show, the revisions a range of
-- commits diffs, and the branch picker's keys.
local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match

local picker = require("fathom.ui.picker")
local repo = require("fathom.repo")

local T = MiniTest.new_set()

---@param hash string
---@return fathom.RepoCommit
local function commit(hash)
  return { hash = hash, hash_short = hash:sub(1, 3), author = "ann", date = "2 days ago", subject = "subject " .. hash }
end

T["branch_row"] = MiniTest.new_set()

T["branch_row"]["should mark the current branch and highlight its name and date"] = function()
  local row = picker.branch_row({ name = "feature", date = "1 hour ago", subject = "work", current = true })
  eq(row.text, "feature (current)  work (1 hour ago)")
  eq(row.spans[1], { 0, #"feature (current)", "FathomPickerHash" })
  eq(row.text:sub(row.spans[2][1] + 1, row.spans[2][2]), "(1 hour ago)")
end

T["branch_row"]["should show the name alone when the branch is not checked out"] = function()
  local row = picker.branch_row({ name = "main", date = "x", subject = "", current = false })
  eq(vim.startswith(row.text, "main  "), true)
end

T["commit_row"] = MiniTest.new_set()

T["commit_row"]["should tick the box and highlight it when the commit is selected"] = function()
  local row = picker.commit_row(commit("abcdef"), true)
  eq(row.text, "[x] abc subject abcdef (ann, 2 days ago)")
  eq(row.spans[1], { 0, 3, "FathomPickerSelected" })
  eq(row.text:sub(row.spans[2][1] + 1, row.spans[2][2]), "abc")
end

T["commit_row"]["should leave the box empty when the commit is not selected"] = function()
  local row = picker.commit_row(commit("abcdef"), false)
  eq(vim.startswith(row.text, "[ ] abc"), true)
  eq(#row.spans, 2)
end

T["commit_range_revisions"] = MiniTest.new_set()

T["commit_range_revisions"]["should diff from the oldest commit's parent to the newest when rows are given in either order"] = function()
  local commits = { commit("c3"), commit("c2"), commit("c1") } -- newest first
  eq({ picker.commit_range_revisions(commits, 1, 3) }, { "c1^", "c3" })
  eq({ picker.commit_range_revisions(commits, 3, 1) }, { "c1^", "c3" })
end

T["commit_range_revisions"]["should diff one commit against its parent when one row is picked"] = function()
  local commits = { commit("c3"), commit("c2") }
  eq({ picker.commit_range_revisions(commits, 2, 2) }, { "c2^", "c2" })
end

T["branch_pick"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      while vim.api.nvim_win_get_config(0).relative ~= "" do
        vim.cmd("close")
      end
    end,
  },
})

T["branch_pick"]["should hand over the branch under the cursor when <CR> is pressed"] = function()
  local root = repo.root()
  if not root or #repo.branches_list(root) == 0 then
    MiniTest.skip("needs the plugin's own checkout with a branch")
  end
  local picked = "unset"
  picker.branch_pick(function(branch)
    picked = branch
  end)
  eq(vim.api.nvim_win_get_config(0).relative, "editor")
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  eq(picked, repo.branches_list(root)[1].name)
  eq(vim.api.nvim_win_get_config(0).relative, "")
end

T["branch_pick"]["should hand over nil and close when q is pressed"] = function()
  local root = repo.root()
  if not root or #repo.branches_list(root) == 0 then
    MiniTest.skip("needs the plugin's own checkout with a branch")
  end
  local picked = "unset"
  picker.branch_pick(function(branch)
    picked = branch
  end)
  vim.api.nvim_feedkeys("q", "x", false)
  eq(picked, nil)
  eq(vim.api.nvim_win_get_config(0).relative, "")
end

T["branch_pick"]["should open nothing when the only branch is excluded"] = function()
  local root = repo.root()
  if not root then
    MiniTest.skip("needs the plugin's own checkout")
  end
  local saved = repo.branches_list
  repo.branches_list = function()
    return { { name = "main", date = "", subject = "", current = true } }
  end
  local messages = {}
  local notify = vim.notify
  vim.notify = function(message)
    table.insert(messages, message)
  end
  local called = false
  picker.branch_pick(function()
    called = true
  end, { exclude = "main" })
  vim.notify = notify
  repo.branches_list = saved
  eq(called, false)
  eq(messages, { "No branches available to use as a base" })
  eq(vim.api.nvim_win_get_config(0).relative, "")
end

T["base_pick"] = MiniTest.new_set()

local WHOLE = { hash = "aaa", hash_short = "aaa", subject = "before", author = "A", date = "2 days ago" }
local COMMITS = {
  { hash = "ccc", hash_short = "ccc", subject = "second", author = "B", date = "1 day ago" },
  { hash = "bbb", hash_short = "bbb", subject = "first", author = "B", date = "2 days ago" },
}

local function base_pick(opts, keys)
  local answers = {}
  picker.base_pick(vim.tbl_extend("keep", opts, { title = "Compare", commits = COMMITS }), function(commit)
    table.insert(answers, commit or "none")
  end)
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  vim.api.nvim_feedkeys(vim.keycode(keys), "x", false)
  vim.wait(1000, function()
    return #answers > 0
  end, 10)
  return answers, lines
end

T["base_pick"]["should offer the whole PR first and then its commits"] = function()
  local answers, lines = base_pick({ whole = WHOLE }, "<CR>")
  eq(answers, { "aaa" })
  expect_match(lines[1], "whole PR  aaa before (A, 2 days ago)", true)
  expect_match(lines[2], "since     ccc second", true)
  eq(#lines, 3)
end

T["base_pick"]["should hand over the commit under the cursor"] = function()
  eq(base_pick({ whole = WHOLE }, "jj<CR>"), { "bbb" })
end

T["base_pick"]["should start on the preferred commit"] = function()
  eq(base_pick({ whole = WHOLE, preferred = "ccc" }, "<CR>"), { "ccc" })
end

T["base_pick"]["should list only commits when where the PR began is unknown"] = function()
  local answers, lines = base_pick({}, "<CR>")
  eq(answers, { "ccc" })
  eq(#lines, 2)
end

T["base_pick"]["should answer nil once however it is closed without a choice"] = function()
  eq(base_pick({ whole = WHOLE }, "q"), { "none" })
  eq(base_pick({ whole = WHOLE }, "<Esc>"), { "none" })
  eq(base_pick({ whole = WHOLE }, ":q<CR>"), { "none" })
  eq(vim.api.nvim_win_get_config(0).relative, "")
end

T["revision_before"] = MiniTest.new_set()

T["revision_before"]["should give the parent, and the empty tree for a history's first commit"] = function()
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  H.git(root, "init", "-q", "--initial-branch=main")
  for _, name in ipairs({ "first", "second" }) do
    vim.fn.writefile({ name }, root .. "/a.txt")
    H.git(root, "add", ".")
    H.git(root, "commit", "-q", "-m", name)
  end
  local commits = repo.commits_list(root, 10)
  local empty_tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
  eq({ picker.commit_range_revisions(commits, 1, 1, root) }, { commits[1].hash .. "^", commits[1].hash })
  eq({ picker.commit_range_revisions(commits, 1, 2, root) }, { empty_tree, commits[1].hash })
  eq(picker.revision_before(root, "no-such-rev"), "no-such-rev^")
  vim.fn.delete(root, "rf")
end

return T
