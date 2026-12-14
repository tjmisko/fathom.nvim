-- The commit a PR review compares against. Read once when the review opens
-- and kept, so the base branch moving (the PR being merged, above all) never
-- changes a diff under review. A merged PR's commits are in its base branch,
-- where the merge base is the PR's own head and the diff would be empty: its
-- base is read from before the merge.
local M = {}

local git = require("fathom.git")

---@param root string
---@param a string
---@param b string
---@param callback fun(commit: string|nil)
local function merge_base(root, a, b, callback)
  git.git_run(root, { "merge-base", a, b }, nil, function(err, out)
    local commit = not err and vim.trim(out or "") or ""
    callback(commit ~= "" and commit or nil)
  end)
end

---Where `head` left the base branch before the merge: what the commit that
---merged it had as its first parent. nil after a fast-forward or a rebase,
---which leave no merge commit.
---@param root string
---@param base_ref string
---@param head string
---@param callback fun(commit: string|nil)
local function before_merge(root, base_ref, head, callback)
  local range = head .. ".." .. base_ref
  git.git_run(root, { "rev-list", "--first-parent", "--ancestry-path", range }, nil, function(err, out)
    -- Newest first: the last is the one that brought `head` in.
    local merge = not err and vim.trim(out or ""):match("(%x+)$") or nil
    if not merge then
      callback(nil)
      return
    end
    merge_base(root, merge .. "^1", head, function(commit)
      callback(commit ~= head and commit or nil)
    end)
  end)
end

---The commit the whole PR is compared against, and whether the base branch
---already has the PR's head. nil when it does and nothing here says where
---the PR began.
---@param root string
---@param base_ref string e.g. origin/main
---@param head string the PR's head commit
---@param base_oid string|nil the base GitHub names; for a merged PR, the branch before the merge
---@param callback fun(commit: string|nil, contained: boolean)
function M.find(root, base_ref, head, base_oid, callback)
  merge_base(root, base_ref, head, function(commit)
    if commit ~= head then
      callback(commit, false)
      return
    end
    before_merge(root, base_ref, head, function(commit_before)
      if commit_before or type(base_oid) ~= "string" or base_oid == "" then
        callback(commit_before, true)
        return
      end
      merge_base(root, base_oid, head, function(commit_github)
        callback(commit_github ~= head and commit_github or nil, true)
      end)
    end)
  end)
end

---Is `base` a commit, as a review opened with a pinned base records it, and
---not a branch?
---@param base any
---@return boolean
function M.is_commit(base)
  return type(base) == "string" and base:match("^%x+$") ~= nil and #base >= 40
end

return M
