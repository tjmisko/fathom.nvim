-- Local reviews: what codediff's arguments are reviewed as, which repository
-- they belong to, and carrying a saved review to the commit it reopens on.
-- git is real, on a throwaway repository.
local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match

local review_local = require("fathom.review_local")
local core_review = require("fathom.core.review")
local storage = require("fathom.core.storage")

local repo, root

---Git in the case's repository, its output trimmed.
---@return string
local function git(...)
  return vim.trim(H.git(repo, ...))
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      root = vim.fn.tempname()
      storage.roots_set(root .. "/data", root .. "/cache")
      repo = vim.fn.tempname()
      vim.fn.mkdir(repo, "p")
      repo = vim.uv.fs_realpath(repo)
      vim.fn.writefile({ "one", "two", "three" }, repo .. "/a.txt")
      git("init", "-q", "--initial-branch=main")
      git("add", ".")
      git("commit", "-q", "-m", "base")
      review_local.target_cache_clear()
    end,
    post_case = function()
      storage.roots_set(nil, nil)
      vim.fn.delete(root, "rf")
      vim.fn.delete(repo, "rf")
      review_local.target_cache_clear()
    end,
  },
})

T["repo_identity"] = MiniTest.new_set()

T["repo_identity"]["should name a repository without a remote by its directory and a hash"] = function()
  local identity = assert(review_local.repo_identity(repo))
  expect_match(identity.slug, "^local/" .. vim.pesc(vim.fs.basename(repo)) .. "%-%x%x%x%x%x%x%x%x$")
  eq(identity.name, vim.fs.basename(repo))
  eq(storage.repo_slug(identity.slug) ~= nil, true)
end

T["repo_identity"]["should take owner/name from the origin remote"] = function()
  git("remote", "add", "origin", "git@github.com:octo/app.git")
  eq(review_local.repo_identity(repo).slug, "octo/app")
end

T["repo_identity"]["should give a worktree of the repository the same identity"] = function()
  local other = repo .. "-wt"
  git("worktree", "add", "-q", other, "-b", "side")
  local a = review_local.repo_identity(repo).slug
  local b = review_local.repo_identity(vim.uv.fs_realpath(other)).slug
  vim.fn.delete(other, "rf")
  eq(a, b)
end

T["repo_identity"]["should refuse nothing to go on"] = function()
  eq(review_local.repo_identity(nil), nil)
  eq(review_local.repo_identity(""), nil)
end

T["target_for_args"] = MiniTest.new_set()

T["target_for_args"]["should review the working tree of the branch checked out without arguments"] = function()
  local found = assert(review_local.target_for_args(repo, {}))
  eq({ found.target.kind, found.target.key, found.target.commit, found.base }, { "local", "main", "WORKTREE", "HEAD" })
  eq(found.title, "working tree of main")
end

T["target_for_args"]["should pin a range of commits to its new side, keyed by both"] = function()
  local base = git("rev-parse", "HEAD")
  vim.fn.writefile({ "one", "TWO", "three" }, repo .. "/a.txt")
  git("commit", "-q", "-am", "two")
  local head = git("rev-parse", "HEAD")
  local found = assert(review_local.target_for_args(repo, { "HEAD^", "HEAD" }))
  eq({ found.target.key, found.target.commit, found.base }, { base .. ".." .. head, head, base })
  eq(found.title, base:sub(1, 7) .. ".." .. head:sub(1, 7))
end

T["target_for_args"]["should review the branch checked out on the working tree and another branch at its commit"] = function()
  git("checkout", "-q", "-b", "feature")
  vim.fn.writefile({ "one", "TWO", "three" }, repo .. "/a.txt")
  git("commit", "-q", "-am", "two")
  local feature = git("rev-parse", "HEAD")
  local main = git("rev-parse", "main")
  local current = assert(review_local.target_for_args(repo, { "main..." }))
  eq({ current.target.key, current.target.commit, current.base }, { "feature...main", "WORKTREE", main })
  eq(current.title, "feature against main")
  git("checkout", "-q", "main")
  local other = assert(review_local.target_for_args(repo, { "main...feature" }))
  eq({ other.target.key, other.target.commit, other.base }, { "feature...main", feature, main })
end

T["target_for_args"]["should keep the working tree's review apart from the branch review when the branch is ahead of its base"] = function()
  git("checkout", "-q", "-b", "feature")
  vim.fn.writefile({ "one", "TWO", "three" }, repo .. "/a.txt")
  git("commit", "-q", "-am", "two")
  local open = assert(review_local.target_for_args(repo, {}))
  local branch = assert(review_local.target_for_args(repo, { "main..." }))
  -- Same new side (the working tree), different old sides: HEAD and the merge base.
  eq({ open.target.commit, branch.target.commit }, { "WORKTREE", "WORKTREE" })
  eq(open.base ~= branch.base, true)
  local path_open = storage.review_local_path(open.target.repo, open.target.key)
  local path_branch = storage.review_local_path(branch.target.repo, branch.target.key)
  eq(path_open ~= path_branch, true)
  -- A LEFT draft made in :Fathom open is not shown in the branch review.
  local review = assert(core_review.review_new({ repo = open.target.repo, branch = open.target.key, commit = "WORKTREE" }))
  assert(core_review.review_draft_add(review, { anchor = { path = "a.txt", side = "LEFT", line = 2 }, body = "on HEAD" }))
  assert(core_review.review_save(review))
  eq(core_review.review_load_local(branch.target.repo, branch.target.key), nil)
end

T["target_for_args"]["should key a branch review by what it is compared against"] = function()
  git("checkout", "-q", "-b", "feature")
  git("branch", "release")
  local against_main = assert(review_local.target_for_args(repo, { "main..." }))
  local against_release = assert(review_local.target_for_args(repo, { "release..." }))
  eq({ against_main.target.key, against_release.target.key }, { "feature...main", "feature...release" })
end

T["target_for_args"]["should say why when the revisions or arguments make no sense"] = function()
  local found, err = review_local.target_for_args(repo, { "nope", "HEAD" })
  eq(found, nil)
  expect_match(err, "No commit nope", true)
  found, err = review_local.target_for_args(repo, { "main...nope" })
  eq(found, nil)
  expect_match(err, "No branch nope", true)
  found, err = review_local.target_for_args(repo, { "what" })
  eq(found, nil)
  expect_match(err, "Cannot review what", true)
  found, err = review_local.target_for_args(vim.fn.tempname(), {})
  eq(found, nil)
end

T["target_for_args"]["should key a detached HEAD's working tree as HEAD"] = function()
  git("checkout", "-q", "--detach")
  local found = assert(review_local.target_for_args(repo, {}))
  eq({ found.target.key, found.title }, { "HEAD", "working tree" })
end

T["review_carry_to"] = MiniTest.new_set()

---A review of the branch "feature" pinned to `commit` with drafts on lines 1 and 3.
local function feature_review(slug, commit)
  local review = assert(core_review.review_new({ repo = slug, branch = "feature", commit = commit }))
  assert(core_review.review_draft_add(review, { anchor = { path = "a.txt", side = "RIGHT", line = 1 }, body = "on one" }))
  assert(core_review.review_draft_add(review, { anchor = { path = "a.txt", side = "RIGHT", line = 3 }, body = "on three" }))
  assert(core_review.review_save(review))
end

T["review_carry_to"]["should carry drafts to the branch's new commit and mark an edited line outdated"] = function()
  local slug = review_local.repo_identity(repo).slug
  local old = git("rev-parse", "HEAD")
  feature_review(slug, old)
  vim.fn.writefile({ "ONE", "inserted", "two", "three" }, repo .. "/a.txt")
  git("commit", "-q", "-am", "moved")
  local new = git("rev-parse", "HEAD")
  local message = review_local.review_carry_to(repo, { kind = "local", repo = slug, key = "feature", commit = new })
  expect_match(message, "1 draft carried, 1 outdated", true)
  local saved = assert(core_review.review_load_local(slug, "feature"))
  eq(saved.commit, new)
  eq({ saved.drafts[1].outdated, saved.drafts[2].anchor.line, saved.drafts[2].anchor.commit }, { true, 4, new })
end

T["review_carry_to"]["should carry from a commit to the working tree and back"] = function()
  local slug = review_local.repo_identity(repo).slug
  local head = git("rev-parse", "HEAD")
  feature_review(slug, head)
  vim.fn.writefile({ "zero", "one", "two", "three" }, repo .. "/a.txt")
  eq(review_local.review_carry_to(repo, { kind = "local", repo = slug, key = "feature", commit = "WORKTREE" }), nil)
  local saved = assert(core_review.review_load_local(slug, "feature"))
  eq({ saved.commit, saved.drafts[1].anchor.line, saved.drafts[2].anchor.line }, { "WORKTREE", 2, 4 })
  eq(review_local.review_carry_to(repo, { kind = "local", repo = slug, key = "feature", commit = head }), nil)
  saved = assert(core_review.review_load_local(slug, "feature"))
  eq({ saved.commit, saved.drafts[1].anchor.line, saved.drafts[2].anchor.line }, { head, 1, 3 })
end

T["review_carry_to"]["should mark every anchored draft outdated when the old commit is gone"] = function()
  local slug = review_local.repo_identity(repo).slug
  feature_review(slug, string.rep("1", 40))
  local head = git("rev-parse", "HEAD")
  local message = review_local.review_carry_to(repo, { kind = "local", repo = slug, key = "feature", commit = head })
  expect_match(message, "0 drafts carried, 2 outdated", true)
  local saved = assert(core_review.review_load_local(slug, "feature"))
  eq({ saved.commit, saved.drafts[1].outdated, saved.drafts[2].outdated }, { head, true, true })
end

T["review_carry_to"]["should leave a review alone when it is on the commit already, or missing"] = function()
  local slug = review_local.repo_identity(repo).slug
  eq(review_local.review_carry_to(repo, { kind = "local", repo = slug, key = "feature", commit = "WORKTREE" }), nil)
  eq(core_review.review_load_local(slug, "feature"), nil)
  feature_review(slug, "WORKTREE")
  eq(review_local.review_carry_to(repo, { kind = "local", repo = slug, key = "feature", commit = "WORKTREE" }), nil)
end

T["review_carry_to"]["should carry to the working tree and back when git is set to show other prefixes"] = function()
  local slug = review_local.repo_identity(repo).slug
  local head = git("rev-parse", "HEAD")
  vim.fn.writefile({ "zero", "one", "two", "three" }, repo .. "/a.txt")
  for _, name in ipairs({ "diff.mnemonicPrefix", "diff.noprefix" }) do
    git("config", name, "true")
    feature_review(slug, head)
    review_local.review_carry_to(repo, { kind = "local", repo = slug, key = "feature", commit = "WORKTREE" })
    local saved = assert(core_review.review_load_local(slug, "feature"))
    eq({ name, saved.drafts[1].anchor.line, saved.drafts[2].anchor.line }, { name, 2, 4 })
    review_local.review_carry_to(repo, { kind = "local", repo = slug, key = "feature", commit = head })
    saved = assert(core_review.review_load_local(slug, "feature"))
    eq({ name, saved.drafts[1].anchor.line, saved.drafts[2].anchor.line }, { name, 1, 3 })
    assert(core_review.review_archive(saved))
    git("config", "--unset", name)
  end
end

T["old side"] = MiniTest.new_set()

---Commit `list` as a.txt.
local function a_txt_commit(list, message)
  vim.fn.writefile(list, repo .. "/a.txt")
  git("add", ".")
  git("commit", "-q", "-m", message)
end

local function left(line)
  return { path = "a.txt", side = "LEFT", line = line, body = "old " .. line }
end

---{ line, outdated } of each draft in a target's saved review.
local function places(target)
  local review = assert(core_review.review_load_local(target.repo, target.key))
  return vim.tbl_map(function(draft)
    return { draft.anchor.line, draft.outdated == true }
  end, review.drafts)
end

T["old side"]["should carry old-side drafts of the working tree when HEAD moved"] = function()
  local drafts = require("fathom.drafts")
  a_txt_commit({ "one", "two", "three", "four" }, "four")
  vim.fn.writefile({ "one", "four" }, repo .. "/a.txt")
  local target = assert(review_local.target_worktree(repo)).target
  assert(drafts.draft_add(left(2), target))
  assert(drafts.draft_add(left(4), target))
  git("commit", "-q", "-am", "delete two and three")
  target = assert(review_local.target_worktree(repo)).target
  expect_match(review_local.review_carry_to(repo, target), "old side moved to .*: 1 outdated")
  eq(places(target), { { 2, true }, { 2, false } })
  eq(core_review.review_load_local(target.repo, target.key).old_commit, git("rev-parse", "HEAD"))
end

T["old side"]["should carry old-side drafts of a branch review when its base was merged in"] = function()
  local drafts = require("fathom.drafts")
  git("checkout", "-q", "-b", "feature")
  vim.fn.writefile({ "x" }, repo .. "/b.txt")
  git("add", ".")
  git("commit", "-q", "-m", "feature")
  git("checkout", "-q", "main")
  local target = assert(review_local.target_for_args(repo, { "main...feature" })).target
  assert(drafts.draft_add(left(3), target))
  a_txt_commit({ "zero", "one", "two", "three" }, "main moves")
  git("checkout", "-q", "feature")
  git("merge", "-q", "--no-edit", "main")
  git("checkout", "-q", "main")
  target = assert(review_local.target_for_args(repo, { "main...feature" })).target
  eq(review_local.review_carry_to(repo, target), nil)
  eq(places(target), { { 4, false } })
end

T["old side"]["should place a draft on the new HEAD and carry the others when you commit during the review"] = function()
  local drafts = require("fathom.drafts")
  local target = assert(review_local.target_worktree(repo)).target
  assert(drafts.draft_add(left(3), target))
  a_txt_commit({ "zero", "one", "two", "three" }, "mid review")
  -- The session still has the target it opened with.
  assert(drafts.draft_add(left(1), target))
  eq(places(target), { { 4, false }, { 1, false } })
  eq(review_local.review_carry_to(repo, assert(review_local.target_worktree(repo)).target), nil)
  eq(places(target), { { 4, false }, { 1, false } })
end

T["old side"]["should mark old-side drafts outdated when the old commit is gone, and leave the others"] = function()
  local drafts = require("fathom.drafts")
  local target = assert(review_local.target_worktree(repo)).target
  target.old_commit, target.root = string.rep("1", 40), nil
  assert(drafts.draft_add(left(3), target))
  assert(drafts.draft_add({ path = "a.txt", line = 1, body = "new" }, target))
  review_local.review_carry_to(repo, assert(review_local.target_worktree(repo)).target)
  eq(places(target), { { 3, true }, { 1, false } })
end

T["old side"]["should record the old commit of a review saved without one"] = function()
  local drafts = require("fathom.drafts")
  local target = assert(review_local.target_worktree(repo)).target
  local plain = vim.tbl_extend("force", target, {})
  plain.old_commit, plain.root = nil, nil
  assert(drafts.draft_add(left(3), plain))
  eq(review_local.review_carry_to(repo, target), nil)
  eq(core_review.review_load_local(target.repo, target.key).old_commit, target.old_commit)
  eq(places(target), { { 3, false } })
end

return T
