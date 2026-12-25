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

---Where fathom keeps the last commit of a PR's base branch, once the branch
---is gone from the remote (a stacked PR's, after the one below merged).
---@param remote string
---@param number integer
---@return string
function M.base_ref(remote, number)
  return string.format("refs/fathom/%s/base/%d", remote, number)
end

---Where earlier versions of fathom kept it.
---@param remote string
---@param number integer
---@return string
function M.head_ref_old(remote, number)
  return string.format("refs/remotes/%s/pr/%d", remote, number)
end

---The branch fathom makes for a PR whose head branch it cannot use.
---@param number integer
---@return string
function M.name_own(number)
  return "pr-" .. number
end

---What marks a branch as made by fathom for one PR: branch.<name>.fathom-pr.
---@param slug string owner/name
---@param number integer
---@return string
function M.mark(slug, number)
  return slug .. "#" .. number
end

---@class FathomBranchSettings
---@field remote string|nil the remote it pulls from: a name, or a URL
---@field merge string|nil the ref it pulls there
---@field mark string|nil see M.mark

---@class FathomGitSettings
---@field branches table<string, FathomBranchSettings>
---@field remotes table<string, string> url by remote name

-- The settings settings_parse reads, for `git config -z --get-regexp`.
M.SETTINGS_PATTERN = "^(branch|remote)\\..*\\.(remote|merge|fathom-pr|url)$"

---Parse `git config -z --get-regexp`: "key\nvalue" records ending in NUL. A
---branch name may hold dots, so the key is split at its first and last.
---@param text string|nil
---@return FathomGitSettings
function M.settings_parse(text)
  local settings = { branches = {}, remotes = {} }
  for _, record in ipairs(vim.split(text or "", "\0", { plain = true, trimempty = true })) do
    local key, value = record:match("^([^\n]*)\n(.*)$")
    local section, name, field = (key or ""):match("^(%l+)%.(.+)%.([%l-]+)$")
    if section == "remote" and field == "url" then
      settings.remotes[name] = settings.remotes[name] or value
    elseif section == "branch" then
      local branch = settings.branches[name] or {}
      settings.branches[name] = branch
      branch[field == "fathom-pr" and "mark" or field] = value
    end
  end
  return settings
end

---Whether a branch's own settings name the PR: fathom's mark, the PR's ref
---(what `gh pr checkout` sets), or what an earlier fathom left it tracking.
---@param branch FathomBranchSettings
---@param repo FathomPrRepo
---@param number integer
---@return boolean
function M.names_pr(branch, repo, number)
  if branch.mark == M.mark(repo.slug, number) then
    return true
  end
  if branch.remote ~= repo.remote then
    return false
  end
  return branch.merge == "refs/pull/" .. number .. "/head" or branch.merge == "refs/heads/pr/" .. number
end

---Whether a branch pulls from the PR's head branch, in the repository that
---branch is in. Never when it is not known whose branch it is.
---@param branch FathomBranchSettings
---@param settings FathomGitSettings
---@param repo FathomPrRepo
---@param names FathomPrNames
---@return boolean
function M.tracks_head(branch, settings, repo, names)
  if names.head == "" or names.cross == nil or branch.merge ~= "refs/heads/" .. names.head then
    return false
  end
  local remote = branch.remote or ""
  if not names.cross and remote == repo.remote then
    return true
  end
  local head_slug = names.cross and names.head_repo or repo.slug
  local slug = require("fathom.pr").slug_of(settings.remotes[remote] or remote)
  return slug ~= nil and head_slug ~= nil and slug:lower() == head_slug:lower()
end

return M
