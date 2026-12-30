-- Live tests of the GitHub submit against the private sandbox repository
-- tjmisko/fathom-sandbox (make test-live; never part of make test or test-e2e).
-- They need `gh auth` for an account that can push there. Each case pushes
-- its own base and head branches, opens a PR between them, and closes the PR
-- and deletes both branches when done. Nothing else on GitHub is touched.
--
-- GitHub does not let you approve or request changes on your own PR, so the
-- reviews here are comments; one case checks that approving surfaces
-- GitHub's error cleanly. The merge goes into a case's own base branch.
local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = H.eq, H.expect_match, H.expect_no_match

local github = require("fathom.github")
local git = require("fathom.git")
local core_review = require("fathom.core.review")
local core_storage = require("fathom.core.storage")
local signs = require("fathom.ui.signs")
local thread_view = require("fathom.ui.thread")

local REPO = "tjmisko/fathom-sandbox"
local TIMEOUT_MS = 60000

-- live.txt on the base branch: 40 lines. The head changes lines 5-7, so the
-- PR's one hunk covers new lines 2-10; line 30 is outside the diff.
local BASE_LINES = {}
for i = 1, 40 do
  BASE_LINES[i] = "line " .. i
end

local checkout -- the clone, shared by every case
local opened -- what the current case created, for cleanup

local function run(cmd, cwd)
  assert(cmd[1] == "git" or cmd[1] == "gh", "only git and gh run here")
  local result = vim.system(cmd, { cwd = cwd, text = true }):wait(TIMEOUT_MS)
  if result.code ~= 0 then
    error(string.format("%s failed (%d): %s", table.concat(cmd, " "), result.code, result.stderr or ""), 2)
  end
  return vim.trim(result.stdout or "")
end

-- gh api graphql with typed variables, for reading what fathom did and for
-- making the "foreign" pending review; always against REPO's PR.
local function graphql(query, variables)
  local cmd = github.graphql_command(query, variables or {})
  return vim.json.decode(run(cmd), { luanil = { object = true, array = true } }).data
end

local function await(fn)
  local done, results = false, nil
  fn(function(...)
    done, results = true, { ... }
  end)
  vim.wait(TIMEOUT_MS, function()
    return done
  end, 20)
  assert(done, "callback never called")
  return unpack(results, 1, 2)
end

---Push a base and a head branch with unique names and open a PR between them.
---@param name string
---@param renamed_to string|nil the head also renames live.txt to this
---@return { number: integer, base: string, head: string, head_oid: string, diff: string, id: string }
local function pr_open(name, renamed_to)
  local stamp = string.format("%s-%06d", os.date("%Y%m%d%H%M%S"), math.random(0, 999999))
  local base = "fathom-live/" .. stamp .. "-" .. name .. "-base"
  local head = "fathom-live/" .. stamp .. "-" .. name .. "-head"
  opened = { branches = {}, number = nil }

  run({ "git", "checkout", "-q", "-B", base, "origin/main" }, checkout)
  vim.fn.writefile(BASE_LINES, checkout .. "/live.txt")
  run({ "git", "add", "live.txt" }, checkout)
  run({ "git", "commit", "-q", "-m", "live: base for " .. name }, checkout)
  run({ "git", "push", "-q", "origin", base }, checkout)
  table.insert(opened.branches, base)

  run({ "git", "checkout", "-q", "-B", head }, checkout)
  local lines = vim.deepcopy(BASE_LINES)
  for i = 5, 7 do
    lines[i] = "changed " .. i
  end
  if renamed_to then
    run({ "git", "mv", "live.txt", renamed_to }, checkout)
  end
  vim.fn.writefile(lines, checkout .. "/" .. (renamed_to or "live.txt"))
  run({ "git", "commit", "-q", "-am", "live: change lines 5-7" }, checkout)
  run({ "git", "push", "-q", "origin", head }, checkout)
  table.insert(opened.branches, head)

  local url = run({
    "gh", "pr", "create", "-R", REPO, "--base", base, "--head", head,
    "--title", "fathom live test: " .. name, "--body", "Opened by fathom.nvim's live tests; closed when they finish.",
  })
  local number = tonumber(url:match("/pull/(%d+)"))
  assert(number, "no PR number in " .. url)
  opened.number = number

  local diff = await(function(cb)
    git.diff_text(checkout, base, head, { merge_base = true }, function(err, text)
      assert(not err, err)
      cb(text)
    end)
  end)
  local data = graphql("query($owner:String!,$name:String!,$number:Int!){ repository(owner:$owner,name:$name){ pullRequest(number:$number){ id headRefOid } } }", {
    owner = "tjmisko", name = "fathom-sandbox", number = number,
  })
  local pr = data.repository.pullRequest
  eq(pr.headRefOid, run({ "git", "rev-parse", "HEAD" }, checkout))
  return { number = number, base = base, head = head, head_oid = pr.headRefOid, diff = diff, id = pr.id }
end

local function pr_close()
  if not opened then
    return
  end
  if opened.number then
    pcall(run, { "gh", "pr", "close", tostring(opened.number), "-R", REPO })
  end
  if #opened.branches > 0 then
    local cmd = { "git", "push", "-q", "origin", "--delete" }
    vim.list_extend(cmd, opened.branches)
    pcall(run, cmd, checkout)
  end
  opened = nil
end

-- Every review and thread on the PR, as GitHub has them now.
local function pr_read(number)
  local data = graphql([[
query($owner:String!,$name:String!,$number:Int!){ repository(owner:$owner,name:$name){ pullRequest(number:$number){
  reviews(first:20){ nodes{ id state body viewerDidAuthor } }
  reviewThreads(first:50){ nodes{ id path line startLine diffSide subjectType
    comments(first:20){ nodes{ body pullRequestReview{ id } } } } }
} } }
]], { owner = "tjmisko", name = "fathom-sandbox", number = number })
  local pr = data.repository.pullRequest
  return { reviews = pr.reviews.nodes, threads = pr.reviewThreads.nodes }
end

local function thread_by_body(threads, body)
  for _, thread in ipairs(threads) do
    if thread.comments.nodes[1].body == body then
      return thread
    end
  end
end

local function review_new(pr)
  return assert(core_review.review_new({ repo = REPO, pr = pr.number, commit = pr.head_oid }))
end

local function draft(review, fields)
  return assert(core_review.review_draft_add(review, fields))
end

-- github.submit with a record kept like the finish screen keeps it.
local function submit(pr, plan, record)
  record = record or {}
  local err, result = await(function(cb)
    github.submit({
      slug = REPO,
      number = pr.number,
      plan = plan,
      review_id = record.review_id,
      create_sent = record.create_sent,
      on_create_sent = function()
        record.create_sent = true
        return true
      end,
      on_review_id = function(id)
        record.review_id = id
      end,
    }, { timeout = TIMEOUT_MS }, cb)
    record.submitting = true
  end)
  return err, result, record
end

local function gh_ready()
  local ok, result = pcall(function()
    return vim.system({ "gh", "auth", "status" }, { text = true }):wait(TIMEOUT_MS)
  end)
  return ok and result.code == 0
end

local T = MiniTest.new_set({
  hooks = {
    pre_once = function()
      math.randomseed(os.time() + vim.uv.os_getpid())
      if not gh_ready() then
        return
      end
      checkout = vim.fn.tempname()
      run({ "gh", "repo", "clone", REPO, checkout, "--", "-q", "--depth", "1" })
      -- Commits made here never reach main; they need an identity all the same.
      run({ "git", "config", "user.name", "fathom live tests" }, checkout)
      run({ "git", "config", "user.email", "fathom-live@example.invalid" }, checkout)
    end,
    pre_case = function()
      if not checkout then
        MiniTest.skip("gh is not authenticated; live tests need gh auth")
      end
    end,
    post_case = function()
      pr_close()
    end,
    post_once = function()
      if checkout then
        vim.fn.delete(checkout, "rf")
      end
    end,
  },
})

T["should post a line thread, a multi-line thread, a FILE thread and a body fallback in one review"] = function()
  local pr = pr_open("threads")
  local review = review_new(pr)
  core_review.review_body_set(review, "Live review body.")
  draft(review, { body = "single line", anchor = { path = "live.txt", side = "RIGHT", line = 9 } })
  draft(review, { type = "issue", body = "five to seven", anchor = { path = "live.txt", side = "RIGHT", line = 5, line_end = 7 } })
  draft(review, { body = "outside the diff", anchor = { path = "live.txt", side = "RIGHT", line = 30 } })
  draft(review, { body = "not in this PR", anchor = { path = "README.md", side = "RIGHT", line = 1 } })
  local plan = assert(core_review.review_submit_plan(review, pr.diff))
  eq({ #plan.threads, #plan.files, #plan.in_body }, { 2, 1, 1 })

  local err, result = submit(pr, plan)
  eq(err, nil)
  eq(result.requests, 4)

  local state = pr_read(pr.number)
  eq(#state.reviews, 1)
  local posted = state.reviews[1]
  eq(posted.state, "COMMENTED")
  eq(posted.id, result.review_id)
  expect_match(posted.body, "^Live review body%.")
  expect_match(posted.body, "- **[NOTE]** `README.md:1` - not in this PR", true)
  eq(#state.threads, 3)

  local single = assert(thread_by_body(state.threads, "single line"))
  eq({ single.path, single.line, single.diffSide, single.subjectType }, { "live.txt", 9, "RIGHT", "LINE" })
  -- GitHub reports a one-line thread's startLine as nil or as its line.
  eq(single.startLine == vim.NIL or single.startLine == 9, true)
  local range = assert(thread_by_body(state.threads, "**[ISSUE]** five to seven"))
  eq({ range.line, range.startLine }, { 7, 5 })
  -- A line outside the diff is never sent inline: it is a FILE thread.
  local outside = assert(thread_by_body(state.threads, "`live.txt:30` outside the diff"))
  eq(outside.subjectType, "FILE")
  for _, thread in ipairs(state.threads) do
    eq(thread.line ~= 30, true)
  end
end

T["should reply to an existing thread in a later review"] = function()
  local pr = pr_open("reply")
  local first = review_new(pr)
  draft(first, { body = "start a thread", anchor = { path = "live.txt", side = "RIGHT", line = 6 } })
  local err = submit(pr, assert(core_review.review_submit_plan(first, pr.diff)))
  eq(err, nil)
  local thread = assert(thread_by_body(pr_read(pr.number).threads, "start a thread"))

  local second = review_new(pr)
  draft(second, { body = "a reply from fathom", reply_to = thread.id })
  local plan = assert(core_review.review_submit_plan(second, pr.diff))
  eq(#plan.replies, 1)
  local result
  err, result = submit(pr, plan)
  eq(err, nil)

  local state = pr_read(pr.number)
  eq(#state.reviews, 2)
  eq(#state.threads, 1)
  local comments = state.threads[1].comments.nodes
  eq(#comments, 2)
  eq(comments[2].body, "a reply from fathom")
  eq(comments[2].pullRequestReview.id, result.review_id)
end

T["should send a reply made in the thread view with the review, next to a line draft in the same review file"] = function()
  local pr = pr_open("thread-reply")
  local first = review_new(pr)
  draft(first, { body = "a thread to answer", anchor = { path = "live.txt", side = "RIGHT", line = 6 } })
  eq(submit(pr, assert(core_review.review_submit_plan(first, pr.diff))), nil)

  -- The thread as the pull caches it, and as the diff draws it.
  local pull_err, snapshot = await(function(cb)
    github.pull(REPO, pr.number, { timeout = TIMEOUT_MS }, cb)
  end)
  eq(pull_err, nil)
  local items = signs.items_build(snapshot, {}, { commit = pr.head_oid })
  local here = signs.items_at(items, "live.txt", "RIGHT", 6)
  eq(#here, 1)
  eq({ here[1].kind, here[1].state, here[1].comments[1].body }, { "thread", "open", "a thread to answer" })

  -- r in the thread float: a reply draft in the review file.
  local root = vim.fn.tempname()
  core_storage.roots_set(root .. "/data", root .. "/cache")
  local ok, err = pcall(function()
    local session = { repo = { slug = REPO }, number = pr.number, pr_oid = pr.head_oid, base = pr.base, head = pr.head }
    local drafts = require("fathom.drafts")
    assert(drafts.draft_add({ path = "live.txt", line = 9, type = "note", body = "a new thread beside it" }, drafts.target_of(session)))
    assert(thread_view.reply_add(session, here[1].thread.id, "a reply from the thread view"))
    -- The finish screen reads both from the review file.
    local review = assert(core_review.review_load_pr(REPO, pr.number))
    local plan = assert(core_review.review_submit_plan(review, pr.diff))
    eq({ #plan.threads, #plan.replies }, { 1, 1 })
    local submit_err, result = submit(pr, plan)
    eq(submit_err, nil)

    local state = pr_read(pr.number)
    eq(#state.reviews, 2)
    eq(#state.threads, 2)
    local answered = assert(thread_by_body(state.threads, "a thread to answer"))
    local comments = answered.comments.nodes
    eq(#comments, 2)
    eq(comments[2].body, "a reply from the thread view")
    eq(comments[2].pullRequestReview.id, result.review_id)
    eq(assert(thread_by_body(state.threads, "a new thread beside it")).comments.nodes[1].pullRequestReview.id, result.review_id)
  end)
  core_storage.roots_set(nil, nil)
  vim.fn.delete(root, "rf")
  if not ok then
    error(err, 0)
  end
end

T["should leave a pending review it did not start alone, and resume its own"] = function()
  local pr = pr_open("pending")
  -- A pending review started elsewhere (the web, another tool).
  local created = graphql([[
mutation($pr:ID!,$commit:GitObjectID!){ addPullRequestReview(input:{pullRequestId:$pr, commitOID:$commit,
  threads:[{path:"live.txt", line:5, side:RIGHT, body:"started on the web"}]}){ pullRequestReview{ id } } }
]], { pr = pr.id, commit = pr.head_oid })
  local foreign_id = created.addPullRequestReview.pullRequestReview.id

  local review = review_new(pr)
  draft(review, { body = "from fathom", anchor = { path = "live.txt", side = "RIGHT", line = 7 } })
  local plan = assert(core_review.review_submit_plan(review, pr.diff))
  local err, _, record = submit(pr, plan)
  expect_match(err, "pending review on #%d+ %(1 comment%) that fathom did not start")
  -- A second try (Enter again, or the next open) still leaves it alone.
  err = submit(pr, plan, record)
  expect_match(err, "pending review on #%d+ %(1 comment%) that fathom did not start")
  local state = pr_read(pr.number)
  eq(#state.reviews, 1)
  eq({ state.reviews[1].id, state.reviews[1].state }, { foreign_id, "PENDING" })
  eq(#state.threads, 1)

  -- The same review as fathom's own, recorded by an interrupted submit.
  local result
  err, result = submit(pr, plan, { submitting = true, review_id = foreign_id })
  eq(err, nil)
  eq(result.review_id, foreign_id)
  state = pr_read(pr.number)
  eq(#state.reviews, 1)
  eq(state.reviews[1].state, "COMMENTED")
  eq(#state.threads, 2)
  expect_match(vim.inspect(state.threads), "from fathom", true)
end

T["should surface GitHub's error on approving your own PR, then comment without a second review"] = function()
  local pr = pr_open("approve")
  local review = review_new(pr)
  core_review.review_decision_set(review, "approve")
  draft(review, { body = "looks right", anchor = { path = "live.txt", side = "RIGHT", line = 6 } })
  local err, _, record = submit(pr, assert(core_review.review_submit_plan(review, pr.diff)))
  expect_match(err, "[Aa]pprove your own pull request")
  expect_no_match(err, "\n")
  local state = pr_read(pr.number)
  eq(#state.reviews, 1)
  eq(state.reviews[1].state, "PENDING")

  -- The decision changes while the submit is interrupted; the retry finishes it.
  eq(core_review.review_decision_set(review, "comment"), true)
  local plan = assert(core_review.review_submit_plan(review, pr.diff))
  local result
  err, result = submit(pr, plan, record)
  eq(err, nil)
  eq(result.requests, 2) -- the check, then the submit: the thread was already there
  state = pr_read(pr.number)
  eq(#state.reviews, 1)
  eq(state.reviews[1].state, "COMMENTED")
  eq(#state.threads, 1)
end

T["should send an approval of your own draft PR as a comment, then mark it ready and merge it"] = function()
  local pr = pr_open("merge")
  run({ "gh", "pr", "ready", tostring(pr.number), "-R", REPO, "--undo" })
  local finish, merge = require("fathom.ui.finish"), require("fathom.ui.merge")
  local review = review_new(pr)
  local state = finish.state_new({ review = review, own_pr = true })
  finish.state_decide(state, "approve")
  local plan = assert(finish.state_submit_plan(state, pr.diff))
  finish.state_plan_own(state, plan)
  eq((submit(pr, plan)), nil)
  local reviews = pr_read(pr.number).reviews
  eq({ #reviews, reviews[1].state, reviews[1].body }, { 1, "COMMENTED", "I approve these changes." })

  local request = { slug = REPO, number = pr.number }
  local status
  for _ = 1, 10 do
    local err
    err, status = await(function(cb)
      github.merge_status(request, nil, cb)
    end)
    eq(err, nil)
    if status.mergeable ~= "UNKNOWN" then
      break
    end
    vim.uv.sleep(1000)
  end
  eq({ status.state, status.is_draft, status.head_oid, status.base }, { "OPEN", true, pr.head_oid, pr.base })
  eq(merge.blocker(status, pr.head_oid), nil)

  local function merge_at(commit)
    return await(function(cb)
      github.merge({
        slug = REPO, number = pr.number, commit = commit, method = "MERGE", status = status,
        blocker = function(now)
          return merge.blocker(now, pr.head_oid)
        end,
      }, nil, cb)
    end)
  end
  -- Another commit than the head is refused by GitHub itself.
  local refused = merge_at(run({ "git", "rev-parse", "HEAD~1" }, checkout))
  assert(refused, "GitHub merged a commit that is not the head")
  eq((merge_at(pr.head_oid)), nil)
  local _, after = await(function(cb)
    github.merge_status(request, nil, cb)
  end)
  eq(after.state, "MERGED")
end

T["should put comments on the old side of a renamed file on the file the pull request lists"] = function()
  local pr = pr_open("rename", "moved.txt")
  local review = review_new(pr)
  draft(review, { body = "old line", anchor = { path = "live.txt", side = "LEFT", line = 6 } })
  draft(review, { body = "old line outside", anchor = { path = "live.txt", side = "LEFT", line = 30 } })
  draft(review, { body = "new line", anchor = { path = "moved.txt", side = "RIGHT", line = 6 } })
  local err = submit(pr, assert(core_review.review_submit_plan(review, pr.diff)))
  eq(err, nil)
  local threads = pr_read(pr.number).threads
  eq(#threads, 3)
  local old = assert(thread_by_body(threads, "old line"))
  eq({ old.path, old.line, old.diffSide, old.subjectType }, { "moved.txt", 6, "LEFT", "LINE" })
  local outside = assert(thread_by_body(threads, "`live.txt:~30` old line outside"))
  eq({ outside.path, outside.subjectType }, { "moved.txt", "FILE" })
  local new = assert(thread_by_body(threads, "new line"))
  eq({ new.path, new.line, new.diffSide }, { "moved.txt", 6, "RIGHT" })
end

return T
