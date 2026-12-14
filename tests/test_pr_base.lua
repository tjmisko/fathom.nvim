-- lua/fathom/pr_base.lua: the commit a PR is compared against, before and
-- after it is merged, on real repositories.
local H = dofile("tests/helpers.lua")
local eq = H.eq
local pr_base = require("fathom.pr_base")

local dir

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      vim.fn.delete(dir, "rf")
    end,
  },
})

local function git(...)
  return vim.trim(H.git(dir, ...))
end

local function commit(name)
  vim.fn.writefile({ name }, dir .. "/" .. name)
  git("add", ".")
  git("commit", "-q", "-m", name)
  return git("rev-parse", "HEAD")
end

-- main has base and, after the PR branched, other; feature adds two commits.
local function repository()
  dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  git("init", "-q", "--initial-branch=main")
  local oids = { base = commit("base") }
  git("checkout", "-q", "-b", "feature")
  oids.first = commit("first")
  oids.head = commit("second")
  git("checkout", "-q", "main")
  return oids
end

local function find(head, base_oid)
  local found
  pr_base.find(dir, "main", head, base_oid, function(base, contained)
    found = { base = base, contained = contained }
  end)
  vim.wait(5000, function()
    return found ~= nil
  end, 10)
  return found
end

T["find"] = MiniTest.new_set()

T["find"]["should name the merge base when the PR is open"] = function()
  local oids = repository()
  commit("other")
  eq(find(oids.head), { base = oids.base, contained = false })
end

T["find"]["should name where the PR began when a merge commit brought it in"] = function()
  local oids = repository()
  commit("other")
  git("merge", "-q", "--no-ff", "-m", "merge", "feature")
  commit("later")
  eq(find(oids.head), { base = oids.base, contained = true })
end

T["find"]["should take the base GitHub names when the PR was fast-forwarded"] = function()
  local oids = repository()
  git("merge", "-q", "--ff-only", "feature")
  commit("later")
  eq(find(oids.head, oids.base), { base = oids.base, contained = true })
end

T["find"]["should say the PR is merged and name no base when nothing tells where it began"] = function()
  local oids = repository()
  git("merge", "-q", "--ff-only", "feature")
  eq(find(oids.head), { contained = true })
  eq(find(oids.head, string.rep("0", 40)), { contained = true })
  -- A base that already has the PR would show nothing.
  eq(find(oids.head, oids.head), { contained = true })
end

T["find"]["should name the merge base when the PR was squashed"] = function()
  local oids = repository()
  git("merge", "-q", "--squash", "feature")
  git("commit", "-q", "-m", "squashed")
  eq(find(oids.head), { base = oids.base, contained = false })
end

T["is_commit"] = MiniTest.new_set({ hooks = { pre_case = function() dir = vim.fn.tempname() end } })

T["is_commit"]["should tell a commit from a branch name or nothing"] = function()
  eq(pr_base.is_commit(string.rep("a1", 20)), true)
  eq(pr_base.is_commit("origin/main"), false)
  eq(pr_base.is_commit("facade"), false)
  eq(pr_base.is_commit(nil), false)
end

return T
