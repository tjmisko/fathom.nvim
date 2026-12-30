-- Which local branch belongs to a pull request, by its settings alone.
local H = dofile("tests/helpers.lua")
local eq = H.eq
local pr_branch = require("fathom.pr_branch")

local T = MiniTest.new_set()

local REPO = { remote = "origin", slug = "o/r", root = "/r", url = "https://github.com/o/r" }

T["should read branches with dots and slashes in their names when parsing git's settings"] = function()
  local settings = pr_branch.settings_parse(table.concat({
    "branch.feat/v1.2.remote\norigin",
    "branch.feat/v1.2.merge\nrefs/heads/feat/v1.2",
    "branch.pr-7.fathom-pr\no/r#7",
    "remote.my.fork.url\ngit@github.com:me/r.git",
    "",
  }, "\0"))
  eq(settings.branches["feat/v1.2"], { remote = "origin", merge = "refs/heads/feat/v1.2" })
  eq(settings.branches["pr-7"], { mark = "o/r#7" })
  eq(settings.remotes["my.fork"], "git@github.com:me/r.git")
end

T["should parse nothing from empty or missing output"] = function()
  eq(pr_branch.settings_parse(nil), { branches = {}, remotes = {} })
  eq(pr_branch.settings_parse(""), { branches = {}, remotes = {} })
end

T["should know a branch by its mark, gh's setting or an earlier fathom's, and only for that pr"] = function()
  for _, branch in ipairs({
    { mark = "o/r#7" },
    { remote = "origin", merge = "refs/pull/7/head" },
    { remote = "origin", merge = "refs/heads/pr/7" },
  }) do
    eq(pr_branch.names_pr(branch, REPO, 7), true)
    eq(pr_branch.names_pr(branch, REPO, 77), false)
  end
  eq(pr_branch.names_pr({ mark = "other/r#7" }, REPO, 7), false)
  eq(pr_branch.names_pr({ remote = "fork", merge = "refs/pull/7/head" }, REPO, 7), false)
  eq(pr_branch.names_pr({}, REPO, 7), false)
end

T["should follow a branch to the repository its pr's head is in"] = function()
  local settings = { branches = {}, remotes = { origin = REPO.url, mine = "git@github.com:Me/r.git" } }
  local function tracks(remote, cross, head_repo)
    local names = { head = "main2", base = "main", cross = cross, head_repo = head_repo }
    return pr_branch.tracks_head({ remote = remote, merge = "refs/heads/main2" }, settings, REPO, names)
  end
  eq(tracks("origin", false), true)
  eq(tracks("mine", false), false)
  -- A fork's branch is not the repository's own of the same name.
  eq(tracks("origin", true, "me/r"), false)
  eq(tracks("mine", true, "me/r"), true)
  eq(tracks("https://github.com/me/r.git", true, "me/r"), true)
  -- Deleted fork, or not said whose: no evidence.
  eq(tracks("mine", true, nil), false)
  eq(tracks("origin", nil), false)
end

T["should take a head named like its base for a fork's when the cache does not say"] = function()
  local names_of = require("fathom.pr")._names_of
  eq(names_of({ head = "main", base = "main" }).cross, true)
  eq(names_of({ head = "feature", base = "main" }).cross, nil)
  eq(names_of({ head = "feature", base = "main", is_cross_repository = false }).cross, false)
end

return T
