-- The merge question (ui/merge.lua) and the requests behind it
-- (github.merge_status, github.merge), with gh's answers stubbed.
local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = H.eq, H.expect_match, H.expect_no_match

local merge = require("fathom.ui.merge")
local github = require("fathom.github")

local COMMIT = "a1b2c3d4"

local function status_with(fields)
  return vim.tbl_extend("force", {
    id = "PR_7", state = "OPEN", is_draft = false, mergeable = "MERGEABLE", merge_state = "CLEAN",
    head_oid = COMMIT, base = "main", can_push = true, methods = { "MERGE", "SQUASH", "REBASE" },
  }, fields or {})
end

local function state_with(fields, state)
  return vim.tbl_extend("force", {
    number = 7, title = "Feature", repo = "o/r", commit = COMMIT, unpushed = 0, edits = 0, step = "ready", status = status_with(fields),
  }, state or {})
end

local function body_text(state)
  local _, body = merge.render(state, 72)
  return table.concat(body.lines, "\n")
end

local T = MiniTest.new_set()

T["blocker"] = MiniTest.new_set()

T["blocker"]["should allow a clean PR, a draft and one whose optional checks fail"] = function()
  eq(merge.blocker(status_with(), COMMIT), nil)
  eq(merge.blocker(status_with({ is_draft = true, merge_state = "DRAFT" }), COMMIT), nil)
  eq(merge.blocker(status_with({ merge_state = "UNSTABLE" }), COMMIT), nil)
end

T["blocker"]["should refuse what GitHub or its rules do not allow, and say why"] = function()
  for _, case in ipairs({
    { { state = "MERGED" }, "already merged" },
    { { state = "CLOSED" }, "closed" },
    { { head_oid = "ffff0000" }, "its head is ffff000, and you reviewed a1b2c3d" },
    { { can_push = false }, "cannot merge" },
    { { mergeable = "CONFLICTING" }, "conflicts with main" },
    { { merge_state = "BLOCKED" }, "rules of main" },
    { { merge_state = "BEHIND" }, "up to date with main" },
    { { methods = {} }, "no way of merging" },
  }) do
    expect_match(merge.blocker(status_with(case[1]), COMMIT), case[2], true)
    eq(merge.methods(state_with(case[1])), {})
    expect_match(body_text(state_with(case[1])), "q  Do not merge", true)
  end
end

T["render"] = MiniTest.new_set()

T["render"]["should offer only the methods the repository allows"] = function()
  local text = body_text(state_with({ methods = { "SQUASH" } }))
  expect_match(text, "s  Squash and merge", true)
  expect_no_match(text, "Create a merge commit", true)
end

T["render"]["should warn about a draft, checks, and work that is not in the PR"] = function()
  local text = body_text(state_with({ is_draft = true, merge_state = "UNSTABLE" }, { unpushed = 1, edits = 2 }))
  expect_match(text, "marks it ready first", true)
  expect_match(text, "check failed or is still running", true)
  expect_match(text, "1 commit in your checkout", true)
  expect_match(text, "your edits to 2 files", true)
end

-- A runner that answers each request in turn and keeps what was asked.
local function gh_answers(answers)
  local asked = {}
  local before = github.runner_set(function(cmd, _, on_exit)
    local command = table.concat(cmd, " ")
    table.insert(asked, command)
    local answer = answers[#asked]
    assert(answer, "an unexpected request: " .. command)
    vim.schedule(function()
      on_exit({ code = answer.errors and 1 or 0, signal = 0, stdout = vim.json.encode(answer), stderr = "" })
    end)
  end)
  MiniTest.finally(function()
    github.runner_set(before)
  end)
  return asked
end

local function status_answer(fields)
  local pr = vim.tbl_extend("force", {
    id = "PR_7", state = "OPEN", isDraft = false, mergeable = "MERGEABLE", mergeStateStatus = "CLEAN", headRefOid = COMMIT, baseRefName = "main",
  }, fields or {})
  return { data = { repository = {
    mergeCommitAllowed = true, squashMergeAllowed = false, rebaseMergeAllowed = true, viewerPermission = "ADMIN", pullRequest = pr,
  } } }
end

local MERGED = { data = { mergePullRequest = { pullRequest = { id = "PR_7", state = "MERGED" } } } }
local READY = { data = { markPullRequestReadyForReview = { pullRequest = { id = "PR_7", isDraft = false } } } }

local function merge_run(answers, status)
  local asked = gh_answers(answers)
  local result = nil
  github.merge({
    slug = "o/r", number = 7, commit = COMMIT, method = "SQUASH", status = status or status_with(),
    blocker = function(now)
      return merge.blocker(now, COMMIT)
    end,
  }, nil, function(err, now)
    result = { err = err, status = now }
  end)
  assert(vim.wait(2000, function()
    return result ~= nil
  end, 5))
  return result, asked
end

T["github"] = MiniTest.new_set()

T["github"]["should read whether a PR can be merged, and how"] = function()
  gh_answers({ status_answer({ isDraft = true }) })
  local got = nil
  github.merge_status({ slug = "o/r", number = 7 }, nil, function(err, status)
    got = { err, status }
  end)
  vim.wait(2000, function()
    return got ~= nil
  end, 5)
  eq(got[2], status_with({ is_draft = true, methods = { "MERGE", "REBASE" } }))
end

T["github"]["should merge only the reviewed commit, by the chosen method"] = function()
  local result, asked = merge_run({ MERGED })
  eq(result.err, nil)
  expect_match(asked[1], "mergeMethod:SQUASH", true)
  expect_match(asked[1], "commit=" .. COMMIT, true)
  expect_match(asked[1], "expectedHeadOid:$commit", true)
end

T["github"]["should mark a draft ready, then read it again before merging"] = function()
  local result, asked = merge_run({ READY, status_answer(), MERGED }, status_with({ is_draft = true }))
  eq(result.err, nil)
  eq(#asked, 3)
  expect_match(asked[1], "markPullRequestReadyForReview", true)
end

T["github"]["should not merge a draft that turns out blocked once ready"] = function()
  local result, asked = merge_run({ READY, status_answer({ mergeStateStatus = "BLOCKED" }) }, status_with({ is_draft = true }))
  eq(#asked, 2)
  expect_match(result.err, "marked ready, but not merged", true)
  eq(result.status.merge_state, "BLOCKED")
end

T["github"]["should count a merge whose answer was lost, and report one that was refused"] = function()
  local lost = { errors = { { message = "timeout" } } }
  eq(merge_run({ lost, status_answer({ state = "MERGED" }) }).err, nil)
  expect_match(merge_run({ lost, status_answer() }).err, "timeout", true)
end

return T
