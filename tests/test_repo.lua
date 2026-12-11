-- repo.lua: the repository's root and paths, branches and commits.
local H = dofile("tests/helpers.lua")
local eq = H.eq

local repo = require("fathom.repo")

local function git(dir, ...)
  local cmd = { "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", ... }
  local out = vim.fn.system(cmd)
  if vim.v.shell_error ~= 0 then
    error("git failed: " .. table.concat(cmd, " ") .. "\n" .. out)
  end
  return out
end

-- Commits within a test land in the same second, so pin the committer date
-- to make "most recent first" deterministic.
local function commit(dir, name, date, message)
  vim.fn.writefile({ name }, dir .. "/" .. name)
  git(dir, "add", ".")
  vim.fn.setenv("GIT_COMMITTER_DATE", date or "2026-01-01T00:00:00")
  git(dir, "commit", "-q", "-m", message or name)
  vim.fn.setenv("GIT_COMMITTER_DATE", nil)
end

local dir

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      dir = vim.uv.fs_realpath(vim.fn.tempname()) or vim.fn.tempname()
      vim.fn.mkdir(dir, "p")
      dir = vim.uv.fs_realpath(dir)
      git(dir, "init", "-q", "--initial-branch=main")
      commit(dir, "base")
    end,
    post_case = function()
      vim.fn.delete(dir, "rf")
    end,
  },
})

T["path_clean"] = MiniTest.new_set()

T["path_clean"]["should drop a leading ./ and trailing slashes when the path has them"] = function()
  eq(repo.path_clean("./a/b.lua"), "a/b.lua")
  eq(repo.path_clean("a/dir//"), "a/dir")
  eq(repo.path_clean("a.lua"), "a.lua")
end

T["path_clean"]["should give nil when the path is nil and keep an empty path empty"] = function()
  eq(repo.path_clean(nil), nil)
  eq(repo.path_clean(""), "")
end

T["root"] = MiniTest.new_set()

T["root"]["should give the top of the work tree when asked from a subdirectory"] = function()
  vim.fn.mkdir(dir .. "/sub/deeper", "p")
  eq(repo.root(dir .. "/sub/deeper"), dir)
end

T["root"]["should give nil when the directory is in no repository"] = function()
  local outside = vim.fn.tempname()
  vim.fn.mkdir(outside, "p")
  eq(repo.root(outside), nil)
  vim.fn.delete(outside, "rf")
end

T["branch_current"] = MiniTest.new_set()

T["branch_current"]["should name the branch when one is checked out"] = function()
  eq(repo.branch_current(dir), "main")
end

T["branch_current"]["should give nil when HEAD is detached"] = function()
  git(dir, "checkout", "-q", "--detach")
  eq(repo.branch_current(dir), nil)
end

T["branch_is_checked_out"] = MiniTest.new_set()

T["branch_is_checked_out"]["should be true for the branch checked out and false for another"] = function()
  git(dir, "branch", "-q", "other")
  eq(repo.branch_is_checked_out("main", dir), true)
  eq(repo.branch_is_checked_out("other", dir), false)
end

T["branch_is_checked_out"]["should be true for the upstream of the branch checked out"] = function()
  local remote = vim.fn.tempname()
  git(dir, "clone", "-q", "--bare", dir, remote)
  git(dir, "remote", "add", "origin", remote)
  git(dir, "fetch", "-q", "origin")
  git(dir, "branch", "-q", "--set-upstream-to=origin/main")
  eq(repo.branch_is_checked_out("origin/main", dir), true)
  vim.fn.delete(remote, "rf")
end

T["ref_exists"] = MiniTest.new_set()

T["ref_exists"]["should tell a commit-ish from a name that names nothing"] = function()
  eq(repo.ref_exists("main", dir), true)
  eq(repo.ref_exists("HEAD", dir), true)
  eq(repo.ref_exists("no-such-branch", dir), false)
  eq(repo.ref_exists("--version", dir), false)
end

T["base_default"] = MiniTest.new_set()

T["base_default"]["should use the configured base when one is given"] = function()
  eq(repo.base_default("develop", dir), "develop")
end

T["base_default"]["should fall back to main when nothing is configured and there is no origin"] = function()
  eq(repo.base_default(nil, dir), "main")
  eq(repo.base_default("", dir), "main")
end

T["base_default"]["should use master when there is no main"] = function()
  git(dir, "branch", "-q", "-m", "main", "master")
  eq(repo.base_default(nil, dir), "master")
end

T["base_default"]["should give nil when there is neither origin/HEAD, main nor master"] = function()
  git(dir, "branch", "-q", "-m", "main", "trunk")
  eq(repo.base_default(nil, dir), nil)
end

T["branches_list"] = MiniTest.new_set()

T["branches_list"]["should put the checked-out branch first, then the others by recency"] = function()
  git(dir, "checkout", "-q", "-b", "feature")
  commit(dir, "feature-work", "2026-01-02T00:00:00")
  git(dir, "checkout", "-q", "-b", "topic/newest")
  commit(dir, "newest-work", "2026-01-03T00:00:00") -- most recent, sorts before main
  git(dir, "checkout", "-q", "feature")

  local branches = repo.branches_list(dir)
  eq(vim.tbl_map(function(b) return b.name end, branches), { "feature", "topic/newest", "main" })
  eq(vim.tbl_map(function(b) return b.current end, branches), { true, false, false })
end

T["branches_list"]["should carry the last commit's subject and a relative date"] = function()
  local branches = repo.branches_list(dir)
  eq(#branches, 1)
  eq(branches[1].name, "main")
  eq(branches[1].subject, "base")
  eq(branches[1].date ~= "", true)
end

T["branches_list"]["should keep a subject whole when it has pipes in it"] = function()
  commit(dir, "piped", nil, "a | b | c")
  eq(repo.branches_list(dir)[1].subject, "a | b | c")
end

T["branches_list"]["should skip the remote HEAD pointer"] = function()
  local remote = vim.fn.tempname()
  git(dir, "clone", "-q", "--bare", dir, remote)
  git(dir, "remote", "add", "origin", remote)
  git(dir, "fetch", "-q", "origin")
  git(dir, "remote", "set-head", "origin", "main")

  eq(vim.tbl_map(function(b) return b.name end, repo.branches_list(dir)), { "main", "origin/main" })
  vim.fn.delete(remote, "rf")
end

T["branches_list"]["should give no branches when the directory is in no repository"] = function()
  local outside = vim.fn.tempname()
  vim.fn.mkdir(outside, "p")
  eq(repo.branches_list(outside), {})
  vim.fn.delete(outside, "rf")
end

T["commits_list"] = MiniTest.new_set()

T["commits_list"]["should list commits newest first with their fields when asked"] = function()
  commit(dir, "second", "2026-01-02T00:00:00", "second | with a pipe")
  local commits = repo.commits_list(dir, 10)
  eq(#commits, 2)
  eq(commits[1].subject, "second | with a pipe")
  eq(commits[2].subject, "base")
  eq(commits[1].author, "t")
  eq(#commits[1].hash, 40)
  eq(vim.startswith(commits[1].hash, commits[1].hash_short), true)
end

T["commits_list"]["should stop at the limit when there are more commits"] = function()
  commit(dir, "second")
  commit(dir, "third")
  eq(#repo.commits_list(dir, 2), 2)
end

T["commits_list"]["should give no commits when the repository has none"] = function()
  local empty = vim.fn.tempname()
  vim.fn.mkdir(empty, "p")
  git(empty, "init", "-q")
  eq(repo.commits_list(empty, 10), {})
  vim.fn.delete(empty, "rf")
end

return T
