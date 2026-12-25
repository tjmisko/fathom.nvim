-- github.submit against a fake GitHub behind a stubbed runner: the fake keeps
-- reviews, threads and comments, applies each mutation, and can refuse an
-- alias, refuse an event, or apply a request and lose its answer (an
-- interrupted submit).
local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = H.eq, H.expect_match, H.expect_no_match

local github = require("fathom.github")

local COMMIT = "c0ffee"

---@class FakeGithub
local fake

local function fake_new()
  return {
    reviews = {}, -- { id, state, commit, viewer, comments = { { id, body, path, line, reply_to } } }
    threads = {}, -- { id, root, path }
    requests = {}, -- { kind, query, variables }
    fail_bodies = {}, -- body -> message: that alias is refused
    fail_type = "NOT_FOUND", -- the type of that error
    line_max = nil, -- a create with a line past this is refused, an alias makes nothing
    refuse_event = {}, -- event -> message
    lose_answer = {}, -- kind -> true: apply the request, answer as if the process died
    refuse_create = nil, -- message: GitHub answers the create with this error and makes nothing
    refuse_create_whole = nil, -- message: GitHub refuses the whole create request (no data)
    page_size = 100,
    check_errors = nil, -- errors the check comes back with
    next_id = 1,
  }
end

local function fake_id(prefix)
  local id = prefix .. fake.next_id
  fake.next_id = fake.next_id + 1
  return id
end

local function review_find(id)
  for _, review in ipairs(fake.reviews) do
    if review.id == id then
      return review
    end
  end
end

local function thread_find(id)
  for _, thread in ipairs(fake.threads) do
    if thread.id == id then
      return thread
    end
  end
end

local function review_node(review)
  return {
    id = review.id,
    state = review.state,
    viewerDidAuthor = review.viewer,
    body = review.body,
    commit = { oid = review.commit },
    comments = {
      nodes = vim.tbl_map(function(c)
        return {
          id = c.id,
          body = c.body,
          path = c.path,
          originalLine = c.line,
          subjectType = c.subject,
          replyTo = c.reply_to and { id = c.reply_to } or nil,
        }
      end, review.comments),
    },
    createdAt = review.created_at,
  }
end

-- The first page of `nodes`, or the one after cursor `after`.
local function page_of(nodes, after)
  local from = tonumber(after) or 0
  local last = math.min(#nodes, from + fake.page_size)
  return { pageInfo = { hasNextPage = last < #nodes, endCursor = tostring(last) }, nodes = vim.list_slice(nodes, from + 1, last) }
end

local function review_node_paged(review)
  local node = review_node(review)
  node.comments = page_of(node.comments.nodes)
  return node
end

local function comment_add(review, fields)
  local comment = vim.tbl_extend("force", { id = fake_id("C") }, fields)
  table.insert(review.comments, comment)
  return comment
end

local function thread_add(review, path, body, line)
  local comment = comment_add(review, { path = path, body = body, line = line })
  local thread = { id = fake_id("T"), root = comment.id, path = path }
  table.insert(fake.threads, thread)
  return thread
end

-- Parse the argv of gh api graphql into the query and typed variables.
local function command_parse(cmd)
  local query, variables = nil, {}
  for i = 4, #cmd - 1 do
    if cmd[i] == "-f" or cmd[i] == "-F" then
      local name, value = cmd[i + 1]:match("^([^=]+)=(.*)$")
      if name == "query" then
        query = value
      elseif cmd[i] == "-F" then
        variables[name] = tonumber(value) or value
      else
        variables[name] = value
      end
    end
  end
  return query, variables
end

local function answer(data, errors)
  return { code = (errors and #errors > 0) and 1 or 0, stdout = vim.json.encode({ data = data, errors = errors }), stderr = "" }
end

local function handle_check(query, variables)
  local submitted, pending = {}, {}
  for _, review in ipairs(fake.reviews) do
    if review.state ~= "PENDING" then
      table.insert(submitted, review_node_paged(review))
    elseif review.viewer then
      table.insert(pending, review_node_paged(review))
    end
  end
  local threads = vim.tbl_map(function(t)
    return { id = t.id, diffSide = t.side, comments = { nodes = { { id = t.root } } } }
  end, fake.threads)
  if query:find("node(id:$review){ ... on PullRequestReview{ comments(", 1, true) then
    return answer({ node = { comments = page_of(review_node(review_find(variables.review)).comments.nodes, variables.after) } })
  end
  local pr = { id = "PR_1", pending = { nodes = pending }, reviewThreads = page_of(threads, variables.after) }
  if query:find("  reviews(first", 1, true) then
    pr.reviews = page_of(submitted, variables.after)
  end
  local data, errors = { repository = { pullRequest = pr } }, fake.check_errors or {}
  if variables.review then
    local ours = review_find(variables.review)
    data.ours = ours and review_node_paged(ours) or vim.NIL
    if not ours then
      table.insert(errors, { type = "NOT_FOUND", path = { "ours" }, message = "Could not resolve to a node" })
    end
    if fake.check_errors then
      data.ours = vim.NIL
    end
  end
  return answer(data, errors)
end

local function handle_create(query, variables)
  if fake.refuse_create then
    return answer({ addPullRequestReview = vim.NIL }, { { type = "UNPROCESSABLE", path = { "addPullRequestReview" }, message = fake.refuse_create } })
  end
  if fake.refuse_create_whole then
    return { code = 1, stdout = vim.json.encode({ errors = { { message = fake.refuse_create_whole, extensions = { problems = {} } } } }), stderr = "" }
  end
  for _, review in ipairs(fake.reviews) do
    if review.state == "PENDING" and review.viewer then
      return answer({ addPullRequestReview = vim.NIL }, {
        { type = "UNPROCESSABLE", path = { "addPullRequestReview" }, message = "User can only have one pending review per pull request" },
      })
    end
  end
  for name, value in pairs(variables) do
    if fake.line_max and name:match("^l%d") and value > fake.line_max then
      return answer({ addPullRequestReview = vim.NIL }, {
        { type = "UNPROCESSABLE", path = { "addPullRequestReview" }, message = "Pull request review thread line must be part of the diff" },
      })
    end
  end
  local review = { id = fake_id("PRR_"), state = "PENDING", commit = variables.commit, viewer = true, comments = {} }
  table.insert(fake.reviews, review)
  for index in query:gmatch("{path:%$p(%d+)") do
    thread_add(review, variables["p" .. index], variables["b" .. index], variables["l" .. index])
  end
  return answer({ addPullRequestReview = { pullRequestReview = { id = review.id } } })
end

local function handle_adds(query, variables)
  local review = review_find(variables.review)
  local data, errors = {}, {}
  for line in query:gmatch("[^\n]+") do
    local alias, index = line:match("^%s*(%a)(%d+): add")
    if alias then
      local name = alias .. index
      local body = variables["b" .. index]
      if fake.fail_bodies[body] then
        data[name] = vim.NIL
        table.insert(errors, { type = fake.fail_type, path = { name }, message = fake.fail_bodies[body] })
      elseif fake.line_max and (variables["l" .. index] or 0) > fake.line_max then
        data[name] = { thread = vim.NIL }
      elseif alias == "r" then
        local thread = thread_find(variables["t" .. index])
        local comment = comment_add(review, { body = body, path = thread.path, reply_to = thread.root })
        data[name] = { comment = { id = comment.id } }
      else
        local is_file = line:find("subjectType:FILE", 1, true) ~= nil
        local thread = thread_add(review, variables["p" .. index], body, not is_file and variables["l" .. index] or nil)
        review.comments[#review.comments].subject = is_file and "FILE" or "LINE"
        data[name] = { thread = { id = thread.id } }
      end
    end
  end
  return answer(data, errors)
end

local EVENT_STATE = { COMMENT = "COMMENTED", APPROVE = "APPROVED", REQUEST_CHANGES = "CHANGES_REQUESTED" }

local function handle_submit(query, variables)
  local event = query:match("event:(%u[%u_]*)")
  if fake.refuse_event[event] then
    return answer({ submitPullRequestReview = vim.NIL }, { { path = { "submitPullRequestReview" }, message = fake.refuse_event[event] } })
  end
  local review = review_find(variables.review)
  review.state = EVENT_STATE[event]
  review.body = variables.body
  return answer({ submitPullRequestReview = { pullRequestReview = { id = review.id, state = review.state } } })
end

local function runner(cmd, _, on_exit)
  local query, variables = command_parse(cmd)
  local kind
  if query:find("submitPullRequestReview", 1, true) then
    kind = "submit"
  elseif query:find("addPullRequestReviewThread", 1, true) then
    kind = "adds"
  elseif query:find("addPullRequestReview(input", 1, true) then
    kind = "create"
  else
    kind = "check"
  end
  table.insert(fake.requests, { kind = kind, query = query, variables = variables })
  local result
  if kind == "check" then
    result = handle_check(query, variables)
  elseif kind == "create" then
    result = handle_create(query, variables)
  elseif kind == "adds" then
    result = handle_adds(query, variables)
  else
    result = handle_submit(query, variables)
  end
  if fake.lose_answer[kind] then
    fake.lose_answer[kind] = nil
    result = { code = 124, stdout = "", stderr = "timed out after 30000ms" }
  end
  on_exit(result)
  return { kill = function() end }
end

local function await(fn)
  local done, results = false, nil
  fn(function(...)
    done, results = true, { ... }
  end)
  vim.wait(1000, function()
    return done
  end, 5)
  assert(done, "callback never called")
  return unpack(results, 1, 3)
end

local function plan_new(overrides)
  return vim.tbl_extend("force", {
    commit = COMMIT,
    event = "COMMENT",
    body = "Review body",
    threads = {
      { key = "d1", path = "a.lua", line = 3, side = "RIGHT", body = "on three" },
      { key = "d2", path = "a.lua", line = 9, side = "RIGHT", start_line = 7, start_side = "RIGHT", body = "seven to nine" },
    },
    files = { { key = "d3", path = "b.lua", body = "whole file" } },
    replies = {},
    in_body = {},
  }, overrides or {})
end

-- The submission record as the finish screen keeps it.
local record

local function submit(plan, opts)
  opts = opts or {}
  return await(function(cb)
    github.submit({
      slug = "o/r",
      number = 18,
      plan = plan,
      review_id = record.review_id,
      create_sent = record.create_sent,
      on_create_sent = function()
        if record.create_sent_fails then
          return nil, "disk full"
        end
        record.create_sent = true
        return true
      end,
      on_review_id = function(id)
        record.review_id = id
      end,
      on_review_gone = function()
        record.review_id, record.create_sent = nil, nil
      end,
      since = record.since,
    }, nil, function(err, result, failure)
      if not err then
        record.submitting = false
        record.done = true
      end
      cb(err, result, failure)
    end)
    -- Recorded as submitting before the first request.
    record.submitting = true
  end)
end

local function requests_of(kind)
  return vim.tbl_filter(function(r)
    return r.kind == kind
  end, fake.requests)
end

local function submitted_reviews()
  return vim.tbl_filter(function(r)
    return r.state ~= "PENDING"
  end, fake.reviews)
end

local function comment_bodies(review)
  local bodies = vim.tbl_map(function(c)
    return c.body
  end, review.comments)
  table.sort(bodies)
  return bodies
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      fake = fake_new()
      record = { submitting = false }
      github.runner_set(runner)
    end,
    post_case = function()
      github.runner_set(nil)
    end,
  },
})

T["submit"] = MiniTest.new_set()

T["submit"]["should create, add file threads and submit in three requests after the check"] = function()
  local err, result = submit(plan_new())
  eq(err, nil)
  eq(vim.tbl_map(function(r)
    return r.kind
  end, fake.requests), { "check", "create", "adds", "submit" })
  eq(result.requests, 4)
  eq(result.already, false)
  eq(#fake.reviews, 1)
  local review = fake.reviews[1]
  eq(review.state, "COMMENTED")
  eq(review.body, "Review body")
  eq(review.commit, COMMIT)
  eq(comment_bodies(review), { "on three", "seven to nine", "whole file" })
  eq(record.review_id, review.id)
  eq(result.review_id, review.id)
end

T["submit"]["should send the multi-line thread with startLine and the file thread with subjectType FILE"] = function()
  submit(plan_new())
  local create = requests_of("create")[1]
  expect_match(create.query, "startLine:$s2", true)
  expect_match(create.query, "startSide:RIGHT", true)
  eq({ create.variables.l2, create.variables.s2 }, { 9, 7 })
  expect_no_match(create.query, "event", true)
  local adds = requests_of("adds")[1]
  expect_match(adds.query, "subjectType:FILE", true)
end

T["submit"]["should skip the adds request when there are no file threads or replies"] = function()
  local err, result = submit(plan_new({ files = {} }))
  eq(err, nil)
  eq(result.requests, 3)
  eq(#requests_of("adds"), 0)
end

T["submit"]["should approve with an empty body and no comments"] = function()
  local err = submit(plan_new({ event = "APPROVE", body = "", threads = {}, files = {} }))
  eq(err, nil)
  eq(fake.reviews[1].state, "APPROVED")
  eq(fake.reviews[1].body, "")
  expect_match(requests_of("submit")[1].query, "event:APPROVE", true)
end

T["submit"]["should reply to an existing thread with the review id"] = function()
  local other = { id = "PRR_OTHER", state = "COMMENTED", commit = COMMIT, viewer = false, comments = {} }
  table.insert(fake.reviews, other)
  local thread = thread_add(other, "a.lua", "existing", 3)
  local err = submit(plan_new({ files = {}, replies = { { key = "d4", thread_id = thread.id, body = "agreed" } } }))
  eq(err, nil)
  local ours = fake.reviews[2]
  local reply = ours.comments[#ours.comments]
  eq({ reply.body, reply.reply_to }, { "agreed", thread.root })
  local adds = requests_of("adds")[1]
  eq(adds.variables.review, ours.id)
  expect_match(adds.query, "pullRequestReviewId:$review", true)
end

T["submit"]["should refuse bad requests without running anything"] = function()
  eq(submit(nil) ~= nil, true)
  for _, bad in ipairs({
    { slug = "nope", number = 1, plan = plan_new() },
    { slug = "o/r", number = 0, plan = plan_new() },
    { slug = "o/r", number = 18, plan = plan_new({ commit = "" }) },
    { slug = "o/r", number = 18, plan = plan_new({ event = "MERGE" }) },
  }) do
    local err = await(function(cb)
      github.submit(bad, nil, cb)
    end)
    eq(type(err), "string")
  end
  eq(#fake.requests, 0)
end

T["submit"]["should keep a body with quotes, newlines and non-ASCII as one raw variable"] = function()
  local body = 'He said "no" -F x=1\n\n`code` café @file'
  submit(plan_new({ body = body, threads = {}, files = {} }))
  eq(fake.reviews[1].body, body)
end

T["pending review"] = MiniTest.new_set()

T["pending review"]["should report a pending review fathom did not start and leave it untouched"] = function()
  local foreign = { id = "PRR_FOREIGN", state = "PENDING", commit = COMMIT, viewer = true, comments = {} }
  table.insert(fake.reviews, foreign)
  comment_add(foreign, { path = "x.lua", body = "mine from the web" })
  local err = submit(plan_new())
  expect_match(err, "pending review on #18 %(1 comment%) that fathom did not start")
  eq(vim.tbl_map(function(r)
    return r.kind
  end, fake.requests), { "check" })
  eq(#fake.reviews, 1)
  eq(foreign.state, "PENDING")
  eq(comment_bodies(foreign), { "mine from the web" })
  eq(record.review_id, nil)
end

T["pending review"]["should treat a foreign pending review on the same commit as foreign when no submit was interrupted"] = function()
  table.insert(fake.reviews, { id = "PRR_FOREIGN", state = "PENDING", commit = COMMIT, viewer = true, comments = {} })
  record.submitting = false
  local err = await(function(cb)
    github.submit({ slug = "o/r", number = 18, plan = plan_new(), create_sent = false }, nil, cb)
  end)
  expect_match(err, "fathom did not start")
end

T["pending review"]["should leave a foreign pending review untouched when submit is tried twice"] = function()
  local foreign = { id = "PRR_FOREIGN", state = "PENDING", commit = COMMIT, viewer = true, comments = {} }
  table.insert(fake.reviews, foreign)
  comment_add(foreign, { path = "x.lua", body = "mine from the web" })
  local err = submit(plan_new())
  expect_match(err, "fathom did not start")
  eq(record.submitting, true)
  err = submit(plan_new())
  expect_match(err, "fathom did not start")
  eq(vim.tbl_map(function(r)
    return r.kind
  end, fake.requests), { "check", "check" })
  eq(foreign.state, "PENDING")
  eq(comment_bodies(foreign), { "mine from the web" })
  eq(record.review_id, nil)
  eq(record.create_sent, nil)
end

T["pending review"]["should leave an empty foreign pending review untouched when the check failed on the first try"] = function()
  github.runner_set(function(_, _, on_exit)
    on_exit({ code = 1, stdout = "", stderr = "gh: offline" })
  end)
  expect_match(submit(plan_new()), "could not check GitHub")
  github.runner_set(runner)
  local foreign = { id = "PRR_FOREIGN", state = "PENDING", commit = COMMIT, viewer = true, comments = {} }
  table.insert(fake.reviews, foreign)
  expect_match(submit(plan_new()), "fathom did not start")
  eq(foreign.state, "PENDING")
  eq(#requests_of("create"), 0)
end

T["pending review"]["should not adopt a pending review holding a comment fathom did not write when its create was sent"] = function()
  local mixed = { id = "PRR_MIXED", state = "PENDING", commit = COMMIT, viewer = true, comments = {} }
  table.insert(fake.reviews, mixed)
  thread_add(mixed, "a.lua", "on three", 3)
  comment_add(mixed, { path = "x.lua", body = "mine from the web" })
  record = { submitting = true, create_sent = true }
  local err = submit(plan_new())
  expect_match(err, "pending review on #18 %(2 comments%) that fathom did not start")
  eq(mixed.state, "PENDING")
  eq(#mixed.comments, 2)
end

T["pending review"]["should not adopt a pending review with a body when its create was sent"] = function()
  local foreign = { id = "PRR_FOREIGN", state = "PENDING", commit = COMMIT, viewer = true, comments = {}, body = "draft summary" }
  table.insert(fake.reviews, foreign)
  record = { submitting = true, create_sent = true }
  expect_match(submit(plan_new()), "fathom did not start")
  eq(foreign.state, "PENDING")
end

T["pending review"]["should send no create when recording that the create is sent fails"] = function()
  record = { submitting = false, create_sent_fails = true }
  local err = submit(plan_new())
  expect_match(err, "could not record the submit: disk full")
  eq(#requests_of("create"), 0)
  eq(#fake.reviews, 0)
end

T["pending review"]["should resume its own recorded pending review, adding only what is missing"] = function()
  local ours = { id = "PRR_OURS", state = "PENDING", commit = COMMIT, viewer = true, comments = {} }
  table.insert(fake.reviews, ours)
  thread_add(ours, "a.lua", "on three", 3)
  record = { submitting = true, review_id = "PRR_OURS" }
  local err = submit(plan_new())
  eq(err, nil)
  eq(#fake.reviews, 1)
  eq(ours.state, "COMMENTED")
  eq(comment_bodies(ours), { "on three", "seven to nine", "whole file" })
  eq(#requests_of("create"), 0)
  local adds = requests_of("adds")[1]
  -- The missing line thread goes as addPullRequestReviewThread with its lines.
  expect_match(adds.query, "t1: addPullRequestReviewThread", true)
  expect_match(adds.query, "startLine:$s1", true)
  expect_match(adds.query, "f2: addPullRequestReviewThread", true)
end

T["pending review"]["should adopt a pending review on the commit when a submit was interrupted before its id was recorded"] = function()
  local lost = { id = "PRR_LOST", state = "PENDING", commit = COMMIT, viewer = true, comments = {} }
  table.insert(fake.reviews, lost)
  thread_add(lost, "a.lua", "on three", 3)
  thread_add(lost, "a.lua", "seven to nine", 9)
  record = { submitting = true, create_sent = true }
  local err = submit(plan_new())
  eq(err, nil)
  eq(record.review_id, "PRR_LOST")
  eq(#fake.reviews, 1)
  eq(comment_bodies(lost), { "on three", "seven to nine", "whole file" })
end

T["pending review"]["should not adopt a pending review on another commit"] = function()
  table.insert(fake.reviews, { id = "PRR_OLD", state = "PENDING", commit = "0ld", viewer = true, comments = {} })
  record = { submitting = true, create_sent = true }
  local err = submit(plan_new())
  expect_match(err, "fathom did not start")
  eq(#fake.reviews, 1)
end

T["pending review"]["should create a new review when the recorded one is gone from GitHub"] = function()
  record = { submitting = true, review_id = "PRR_DELETED" }
  local err = submit(plan_new())
  eq(err, nil)
  eq(#fake.reviews, 1)
  eq(fake.reviews[1].state, "COMMENTED")
  eq(record.review_id, fake.reviews[1].id)
end

T["partial failure"] = MiniTest.new_set()

T["partial failure"]["should report the drafts that failed and retry only those"] = function()
  local plan = plan_new({
    files = { { key = "d3", path = "b.lua", body = "whole file" }, { key = "d4", path = "c.lua", body = "flaky" } },
  })
  fake.fail_bodies["flaky"] = "Something went wrong"
  local err = submit(plan)
  expect_match(err, "1 of 2 comments did not post: c.lua %(Something went wrong%)")
  eq(#requests_of("submit"), 0)
  eq(fake.reviews[1].state, "PENDING")
  eq(record.submitting, true)

  fake.fail_bodies = {}
  fake.requests = {}
  err = submit(plan)
  eq(err, nil)
  eq(vim.tbl_map(function(r)
    return r.kind
  end, fake.requests), { "check", "adds", "submit" })
  -- Only the failed draft was sent again.
  local adds = fake.requests[2]
  expect_match(adds.query, "f1: addPullRequestReviewThread", true)
  expect_no_match(adds.query, "f2:", true)
  eq(adds.variables.b1, "flaky")
  eq(#fake.reviews, 1)
  eq(comment_bodies(fake.reviews[1]), { "flaky", "on three", "seven to nine", "whole file" })
end

T["partial failure"]["should surface GitHub refusing the event and submit later with another without a second review"] = function()
  fake.refuse_event.APPROVE = "Can not approve your own pull request"
  local err = submit(plan_new({ event = "APPROVE" }))
  expect_match(err, "Can not approve your own pull request")
  eq(fake.reviews[1].state, "PENDING")
  err = submit(plan_new({ event = "COMMENT" }))
  eq(err, nil)
  eq(#fake.reviews, 1)
  eq(fake.reviews[1].state, "COMMENTED")
  eq(#comment_bodies(fake.reviews[1]), 3)
end

T["partial failure"]["should name each draft GitHub refused by its id when an alias fails with an error"] = function()
  local plan = plan_new({
    files = { { key = "d3", path = "b.lua", body = "whole file" }, { key = "d4", path = "c.lua", body = "gone" } },
    replies = {},
  })
  fake.fail_bodies["gone"] = "Could not resolve to a node with the global id"
  local err, _, failure = submit(plan)
  expect_match(err, "did not post")
  eq(failure, { refused = { d4 = "Could not resolve to a node with the global id" } })
end

T["partial failure"]["should name no refused draft when an alias comes back empty without an error"] = function()
  local plan = plan_new({ files = { { key = "d3", path = "b.lua", body = "whole file" } } })
  local real = runner
  github.runner_set(function(cmd, opts, on_exit)
    if command_parse(cmd):find("subjectType:FILE", 1, true) then
      on_exit({ code = 0, stdout = vim.json.encode({ data = { f1 = vim.NIL } }), stderr = "" })
      return
    end
    return real(cmd, opts, on_exit)
  end)
  local err, _, failure = submit(plan)
  expect_match(err, "b.lua %(no answer%)")
  eq(failure, nil)
end

T["partial failure"]["should report the create as refused when GitHub answers it with an error"] = function()
  fake.refuse_create = "User can only have one pending review per pull request"
  local err, _, failure = submit(plan_new())
  expect_match(err, "one pending review")
  eq(failure, { create_refused = true })
  eq(record.create_sent, true)
  eq(#fake.reviews, 0)
end

T["partial failure"]["should report the create as refused when GitHub refuses the whole request"] = function()
  fake.refuse_create_whole = "Variable $commit of type GitObjectID! was provided invalid value"
  local err, _, failure = submit(plan_new())
  expect_match(err, "could not create the review: GitHub: Variable")
  eq(failure, { create_refused = true })
end

T["partial failure"]["should not report the create as refused when its answer is lost"] = function()
  fake.lose_answer.create = true
  local err, _, failure = submit(plan_new())
  expect_match(err, "could not create the review")
  eq(failure, nil)
  -- It landed: the retry adopts it, as the create was recorded as sent.
  err = submit(plan_new())
  eq(err, nil)
  eq(#fake.reviews, 1)
end

T["partial failure"]["should report a check that fails without sending anything"] = function()
  github.runner_set(function(_, _, on_exit)
    on_exit({ code = 1, stdout = "", stderr = "gh: offline" })
  end)
  local err = submit(plan_new())
  expect_match(err, "could not check GitHub before submitting: .*offline")
end

T["interrupted"] = MiniTest.new_set()

local function exactly_one_review(bodies)
  eq(#fake.reviews, 1)
  eq(#submitted_reviews(), 1)
  eq(comment_bodies(fake.reviews[1]), bodies)
end

local ALL = { "on three", "seven to nine", "whole file" }

T["interrupted"]["should end with exactly one review when interrupted after the create, id unrecorded"] = function()
  fake.lose_answer.create = true
  local err = submit(plan_new())
  expect_match(err, "could not create the review")
  eq(record.review_id, nil)
  err = submit(plan_new())
  eq(err, nil)
  exactly_one_review(ALL)
  eq(#requests_of("create"), 1)
end

T["interrupted"]["should end with exactly one review when interrupted partway through the replies"] = function()
  local other = { id = "PRR_OTHER", state = "COMMENTED", commit = COMMIT, viewer = false, comments = {} }
  table.insert(fake.reviews, other)
  local t1 = thread_add(other, "a.lua", "x", 1)
  local t2 = thread_add(other, "a.lua", "y", 2)
  local plan = plan_new({
    threads = {},
    files = {},
    replies = { { key = "r1", thread_id = t1.id, body = "same words" }, { key = "r2", thread_id = t2.id, body = "same words" } },
  })
  -- The first reply lands, then the process dies before the second.
  local real_adds = handle_adds
  local calls = 0
  handle_adds = function(query, variables)
    calls = calls + 1
    if calls == 1 then
      local review = review_find(variables.review)
      comment_add(review, { body = "same words", path = "a.lua", reply_to = t1.root })
      return { code = 124, stdout = "", stderr = "killed" }
    end
    return real_adds(query, variables)
  end
  local err = submit(plan)
  handle_adds = real_adds
  expect_match(err, "could not add the comments")
  err = submit(plan)
  eq(err, nil)
  local ours = fake.reviews[2]
  eq(ours.state, "COMMENTED")
  eq(#fake.reviews, 2)
  -- One reply in each thread, none twice.
  local by_root = {}
  for _, c in ipairs(ours.comments) do
    by_root[c.reply_to] = (by_root[c.reply_to] or 0) + 1
  end
  eq(by_root, { [t1.root] = 1, [t2.root] = 1 })
  local retry = requests_of("adds")[2]
  eq(retry.variables.t1, t2.id)
  expect_no_match(retry.query, "r2:", true)
end

T["interrupted"]["should end with exactly one review when interrupted after the submit, before it is recorded"] = function()
  fake.lose_answer.submit = true
  local err = submit(plan_new())
  expect_match(err, "could not submit the review")
  eq(fake.reviews[1].state, "COMMENTED")
  fake.requests = {}
  local result
  err, result = submit(plan_new())
  eq(err, nil)
  eq(result.already, true)
  eq(result.review_id, fake.reviews[1].id)
  eq(vim.tbl_map(function(r)
    return r.kind
  end, fake.requests), { "check" })
  exactly_one_review(ALL)
end

T["interrupted"]["should end with exactly one review when the adds answer is lost after they landed"] = function()
  fake.lose_answer.adds = true
  local err = submit(plan_new())
  expect_match(err, "could not add the comments")
  err = submit(plan_new())
  eq(err, nil)
  exactly_one_review(ALL)
  -- Nothing was missing on the retry: straight to the submit.
  eq(#requests_of("adds"), 1)
end

T["submit_missing"] = MiniTest.new_set()

T["submit_missing"]["should match each comment to at most one draft, by path and text"] = function()
  local plan = plan_new({
    threads = {
      { key = "a", path = "a.lua", line = 1, body = "dup" },
      { key = "b", path = "a.lua", line = 2, body = "dup" },
      { key = "c", path = "z.lua", line = 2, body = "dup" },
    },
    files = {},
  })
  local review = { comments = { nodes = { { id = "C1", path = "a.lua", body = "dup\r\n" } } } }
  local missing = github.submit_missing(plan, review, {})
  eq(vim.tbl_map(function(t)
    return t.key
  end, missing.threads), { "b", "c" })
end

T["submit_missing"]["should not count a reply as a thread or a thread as a reply"] = function()
  local plan = plan_new({
    threads = { { key = "a", path = "a.lua", line = 1, body = "x" } },
    files = {},
    replies = { { key = "r", thread_id = "T9", body = "x" } },
  })
  local review = { comments = { nodes = { { id = "C1", path = "a.lua", body = "x", replyTo = { id = "ROOT" } } } } }
  local missing = github.submit_missing(plan, review, { ROOT = "T9" })
  eq(#missing.threads, 1)
  eq(#missing.replies, 0)
  missing = github.submit_missing(plan, review, { ROOT = "T1" })
  eq(#missing.replies, 1)
end

T["proof"] = MiniTest.new_set()

local function kinds()
  return vim.tbl_map(function(r)
    return r.kind
  end, fake.requests)
end

T["proof"]["should stop when reading the recorded review fails, rather than take it as gone"] = function()
  fake.lose_answer.submit = true
  submit(plan_new())
  eq(fake.reviews[1].state, "COMMENTED")
  fake.check_errors = { { path = { "ours" }, message = "Something went wrong while executing your query" } }
  local err = submit(plan_new())
  expect_match(err, "could not check GitHub before submitting: Something went wrong", true)
  eq(#fake.reviews, 1)
  eq(record.review_id, fake.reviews[1].id)
  fake.check_errors = nil
  local _, result = submit(plan_new())
  eq(result.already, true)
  eq(#fake.reviews, 1)
end

T["proof"]["should stop when your pending review could not be read"] = function()
  fake.check_errors = { { type = "NOT_FOUND", path = { "repository", "pullRequest", "pending" }, message = "hidden" } }
  expect_match(submit(plan_new()), "could not check GitHub before submitting: hidden", true)
  eq(kinds(), { "check" })
end

T["proof"]["should stop when the recorded review comes back null without a reason"] = function()
  record = { submitting = true, review_id = "PRR_1" }
  github.runner_set(function(cmd, _, on_exit)
    table.insert(fake.requests, { kind = "check" })
    local data = { repository = { pullRequest = { id = "PR_1", pending = { nodes = {} }, reviewThreads = { nodes = {} } } }, ours = vim.NIL }
    on_exit({ code = 0, stdout = vim.json.encode({ data = data }), stderr = "" })
  end)
  expect_match(submit(plan_new()), "did not say what became of the review", true)
  eq(#fake.requests, 1)
end

T["proof"]["should report what is missing when the pending review was submitted in the browser"] = function()
  fake.fail_bodies["whole file"] = "flaky"
  submit(plan_new({ event = "APPROVE" }))
  fake.reviews[1].state = "COMMENTED"
  fake.fail_bodies = {}
  fake.requests = {}
  local err, result, failure = submit(plan_new({ event = "APPROVE" }))
  expect_match(err, "already submitted on GitHub, but 1 comment is not in it (b.lua); it is commented, not approved; its body is not", true)
  eq(result, nil)
  eq(failure.submitted.review_id, fake.reviews[1].id)
  eq(kinds(), { "check" })
  eq(#fake.reviews, 1)
end

T["proof"]["should find the review submitted in the browser when the create's answer was lost"] = function()
  fake.lose_answer.create = true
  submit(plan_new({ files = {} }))
  fake.reviews[1].state, fake.reviews[1].body = "COMMENTED", "Review body"
  local err, result = submit(plan_new({ files = {} }))
  eq(err, nil)
  eq(result.already, true)
  eq(record.review_id, fake.reviews[1].id)
  eq(#fake.reviews, 1)
end

T["proof"]["should find it past the first page of reviews"] = function()
  fake.page_size = 2
  for i = 1, 4 do
    table.insert(fake.reviews, { id = "OTHER" .. i, state = "COMMENTED", commit = COMMIT, viewer = false, comments = {} })
  end
  fake.lose_answer.create = true
  submit(plan_new({ files = {} }))
  fake.reviews[5].state, fake.reviews[5].body = "COMMENTED", "Review body"
  eq((submit(plan_new({ files = {} }))), nil)
  eq(#fake.reviews, 5)
end

T["proof"]["should take an empty submitted review for the lost one only when it is newer than the submit"] = function()
  local plan = plan_new({ event = "APPROVE", body = "", threads = {}, files = {} })
  local now = os.time()
  local function iso(at)
    return os.date("!%Y-%m-%dT%H:%M:%SZ", at)
  end
  local earlier = { id = "EARLIER", state = "APPROVED", body = "", commit = COMMIT, viewer = true, comments = {}, created_at = iso(now - 86400) }
  fake.reviews = { earlier }
  record = { create_sent = true, since = now }
  eq((submit(plan)), nil)
  eq(#fake.reviews, 2)

  earlier.created_at = iso(now + 5)
  fake.reviews = { earlier }
  record = { create_sent = true, since = now }
  local err, result = submit(plan)
  eq(err, nil)
  eq(result.already, true)
  eq(#fake.reviews, 1)
end

T["proof"]["should not take an earlier review of yours with other comments for the lost one"] = function()
  local earlier = { id = "EARLIER", state = "COMMENTED", commit = COMMIT, viewer = true, comments = {} }
  fake.reviews = { earlier }
  thread_add(earlier, "a.lua", "on three", 30)
  record = { create_sent = true, since = os.time() }
  eq((submit(plan_new())), nil)
  eq(#fake.reviews, 2)
end

T["proof"]["should add nothing twice when resuming with more comments than one page holds"] = function()
  fake.page_size = 2
  local threads = {}
  for i = 1, 7 do
    threads[i] = { key = "d" .. i, path = "a.lua", line = i, side = "RIGHT", body = "comment " .. i }
  end
  fake.fail_bodies["whole file"] = "flaky"
  submit(plan_new({ threads = threads }))
  eq(#fake.reviews[1].comments, 7)
  fake.fail_bodies = {}
  eq((submit(plan_new({ threads = threads }))), nil)
  eq(#fake.reviews[1].comments, 8)
end

T["proof"]["should tell replies with the same text apart past the first page of threads"] = function()
  fake.page_size = 1
  local other = { id = "PRR_OTHER", state = "COMMENTED", commit = COMMIT, viewer = false, comments = {} }
  local ours = { id = "PRR_OURS", state = "PENDING", commit = COMMIT, viewer = true, comments = {} }
  fake.reviews = { other, ours }
  local t1, t2 = thread_add(other, "a.lua", "x", 1), thread_add(other, "a.lua", "y", 2)
  comment_add(ours, { path = "a.lua", body = "agreed", reply_to = t2.root })
  record = { review_id = "PRR_OURS" }
  local replies = { { key = "r1", thread_id = t1.id, body = "agreed" }, { key = "r2", thread_id = t2.id, body = "agreed" } }
  eq((submit(plan_new({ threads = {}, files = {}, replies = replies }))), nil)
  eq(vim.tbl_map(function(c)
    return c.reply_to
  end, ours.comments), { t2.root, t1.root })
end

T["proof"]["should adopt a second lost create after the recorded review was discarded"] = function()
  record = { review_id = "PRR_DELETED", create_sent = true }
  fake.lose_answer.create = true
  submit(plan_new())
  eq(record.review_id, nil)
  eq((submit(plan_new())), nil)
  eq(#fake.reviews, 1)
end

T["submit_missing"]["should send the draft whose own line has no comment when two have the same text"] = function()
  local plan = plan_new({
    threads = { { key = "a", path = "a.lua", line = 10, side = "RIGHT", body = "typo" }, { key = "b", path = "a.lua", line = 20, side = "RIGHT", body = "typo" } },
    files = { { key = "c", path = "a.lua", body = "typo" } },
  })
  local review = { comments = { nodes = { { id = "C1", path = "a.lua", body = "typo", originalLine = 20, subjectType = "LINE" } } } }
  local missing, extra, in_place = github.submit_missing(plan, review, {})
  eq({ #missing.threads, missing.threads[1].key, #missing.files, extra, in_place }, { 1, "a", 1, 0, 1 })
  -- The same line on the old side is another place.
  review.comments.nodes[1].originalLine = 10
  local on_old_side = { { key = "l", path = "a.lua", line = 10, side = "LEFT", body = "typo" }, plan.threads[1] }
  missing = github.submit_missing(plan_new({ threads = on_old_side, files = {} }), review, {}, { C1 = "RIGHT" })
  eq(vim.tbl_map(function(t)
    return t.key
  end, missing.threads), { "l" })
end

T["create outcome"] = MiniTest.new_set()

T["create outcome"]["should keep the create as sent when a server error answers it, and adopt the review that landed"] = function()
  local lost = true
  github.runner_set(function(cmd, opts, on_exit)
    if not lost or not command_parse(cmd):find("addPullRequestReview(input", 1, true) then
      return runner(cmd, opts, on_exit)
    end
    lost = false
    return runner(cmd, opts, function()
      local message = "Something went wrong while executing your query. This may be the result of a timeout"
      on_exit({ code = 1, stdout = vim.json.encode({ data = vim.NIL, errors = { { message = message } } }), stderr = "gh: HTTP 502" })
    end)
  end)
  local err, _, failure = submit(plan_new())
  expect_match(err, "could not create the review: GitHub: Something went wrong", true)
  eq(failure, nil)
  eq((submit(plan_new())), nil)
  eq(#fake.reviews, 1)
  eq(comment_bodies(fake.reviews[1]), ALL)
end

T["create outcome"]["should name the draft whose line GitHub refuses and post the others"] = function()
  fake.line_max = 5
  local err, _, failure = submit(plan_new())
  expect_match(err, "1 of 3 comments did not post: a.lua:9 (GitHub did not place it); <leader>Enter retries", true)
  eq(failure, { refused = { d2 = "GitHub did not place it" } })
  eq(#fake.reviews, 1)
  eq(comment_bodies(fake.reviews[1]), { "on three", "whole file" })
  -- Without the refused one (moved to the body), it goes out.
  local plan = plan_new()
  table.remove(plan.threads, 2)
  eq((submit(plan)), nil)
  eq(comment_bodies(fake.reviews[1]), { "on three", "whole file" })
end

T["create outcome"]["should not call a draft refused when its error may come after it posted"] = function()
  fake.fail_type = nil
  fake.fail_bodies["whole file"] = "Something went wrong"
  local err, _, failure = submit(plan_new())
  expect_match(err, "did not post", true)
  eq(failure, nil)
end

T["create outcome"]["should keep the mark when a pending review blocks a create sent after a lost one"] = function()
  record = { create_sent = true }
  fake.refuse_create = "User can only have one pending review per pull request"
  local _, _, failure = submit(plan_new())
  eq(failure, nil)
end

T["one at a time"] = MiniTest.new_set()

T["one at a time"]["should refuse a second submit of the PR while one is running, and allow it after"] = function()
  local held = {}
  github.runner_set(function(cmd, opts, on_exit)
    return runner(cmd, opts, function(result)
      table.insert(held, function()
        on_exit(result)
      end)
    end)
  end)
  local first
  github.submit({ slug = "o/r", number = 18, plan = plan_new() }, nil, function(err)
    first = err or "sent"
  end)
  eq(github.submit_running("O/R", 18), true)
  eq(github.submit_running("o/r", 19), false)
  local err, _, failure = submit(plan_new())
  expect_match(err, "a submit of #18 is already running", true)
  eq(failure, { in_flight = true })
  eq(#fake.requests, 1)
  vim.wait(1000, function()
    local go = table.remove(held, 1)
    if go then
      go()
    end
    return first ~= nil
  end, 5)
  eq(first, "sent")
  eq(github.submit_running("o/r", 18), false)
  eq(#fake.reviews, 1)
end

T["one at a time"]["should give up on a create that never answers, keep it as sent, and adopt it on the next try"] = function()
  local saved = github.WRITE_TIMEOUT_MS
  github.WRITE_TIMEOUT_MS = 30
  github.runner_set(function(cmd, opts, on_exit)
    local hang = command_parse(cmd):find("addPullRequestReview(input", 1, true)
    return runner(cmd, opts, hang and function() end or on_exit)
  end)
  local err, _, failure = submit(plan_new())
  github.WRITE_TIMEOUT_MS = saved
  github.runner_set(runner)
  expect_match(err, "timed out", true)
  eq(failure, nil)
  eq(github.submit_running("o/r", 18), false)
  eq((submit(plan_new())), nil)
  eq(#fake.reviews, 1)
end

T["one at a time"]["should refuse a draft with a NUL before anything is sent"] = function()
  local plan = plan_new()
  plan.threads[1].body = "before\0after"
  expect_match(submit(plan), "NUL byte", true)
  eq(#fake.requests, 0)
  eq(record.create_sent, nil)
end

return T
