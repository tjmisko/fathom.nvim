-- Which refs and which local branch belong to a pull request. A branch name
-- alone says nothing: a fork's PR may be called main, and two PRs may both be
-- called patch-1. Plain functions over what git printed; pr.lua runs git.
local M = {}

---Where fathom keeps a PR's head commit. Outside refs/remotes, so a
---`git fetch --prune` leaves it alone and no branch of the remote can have
---the same name.
---@param remote string
---@param number integer|string a PR number, or "*" for a refspec
---@return string
function M.head_ref(remote, number)
  return string.format("refs/fathom/%s/pr/%s", remote, number)
end

---Where earlier versions of fathom kept it.
---@param remote string
---@param number integer
---@return string
function M.head_ref_old(remote, number)
  return string.format("refs/remotes/%s/pr/%d", remote, number)
end

return M
