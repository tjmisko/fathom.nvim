-- ui/picker.lua: the rows the pickers show, the revisions a range of
-- commits diffs, and the branch picker's keys.
local H = dofile("tests/helpers.lua")
local eq = H.eq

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

return T
