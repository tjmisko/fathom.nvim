local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match

local github = require("fathom.github")
local cache = require("fathom.core.cache")
local storage = require("fathom.core.storage")

local calls
local function runner_stub(respond)
  return function(cmd, opts, on_exit)
    local call = { cmd = cmd, opts = opts, on_exit = on_exit }
    table.insert(calls, call)
    local result = respond(cmd, call)
    if result then
      on_exit(result)
    end
    return {
      kill = function()
        call.killed = true
      end,
    }
  end
end

local function ok_json(value)
  return { code = 0, stdout = vim.json.encode(value), stderr = "" }
end

local function await(fn, timeout)
  local done, results = false, nil
  fn(function(...)
    done, results = true, { n = select("#", ...), ... }
  end)
  vim.wait(timeout or 1000, function()
    return done
  end, 5)
  if not done then
    return "callback never called"
  end
  return unpack(results, 1, results.n)
end

-- The value of a -f/-F variable in a gh api graphql argv.
local function variable(cmd, name)
  for i = 4, #cmd - 1 do
    if (cmd[i] == "-f" or cmd[i] == "-F") and cmd[i + 1]:sub(1, #name + 1) == name .. "=" then
      return cmd[i + 1]:sub(#name + 2), cmd[i]
    end
  end
end

local function connection(nodes, has_next, cursor)
  return { totalCount = #nodes, pageInfo = { hasNextPage = has_next or false, endCursor = cursor or vim.NIL }, nodes = nodes }
end

local function pull_request(overrides)
  local pr = {
    id = "PR_1",
    title = "Add the thing",
    body = "## Review focus\n",
    headRefOid = "head111",
    baseRefOid = "base000",
    headRefName = "feat/thing",
    baseRefName = "main",
    state = "OPEN",
    author = { login = "agent" },
    files = connection({ { path = "a.lua", additions = 3, deletions = 1, changeType = "MODIFIED" } }),
    pending = { nodes = {} },
    reviewThreads = connection({
      {
        id = "T1",
        isResolved = false,
        isOutdated = false,
        path = "a.lua",
        line = 4,
        startLine = vim.NIL,
        diffSide = "RIGHT",
        startDiffSide = vim.NIL,
        originalLine = 4,
        originalStartLine = vim.NIL,
        subjectType = "LINE",
        viewerCanReply = true,
        comments = {
          totalCount = 1,
          nodes = {
            {
              id = "C1",
              fullDatabaseId = "991",
              body = "why?",
              createdAt = "2026-12-01T00:00:00Z",
              author = { login = "rev" },
              state = "SUBMITTED",
              pullRequestReview = { id = "R1", state = "COMMENTED" },
              replyTo = vim.NIL,
              commit = { oid = "head111" },
              originalCommit = { oid = "head000" },
              outdated = false,
            },
          },
        },
      },
    }),
    comments = connection({ { id = "IC1", body = "looks good", createdAt = "2026-12-02T00:00:00Z", author = { login = "rev" } } }),
  }
  return vim.tbl_extend("force", pr, overrides or {})
end

local function response(pr, rate)
  return { data = { rateLimit = rate or { cost = 1, remaining = 4999 }, repository = { pullRequest = pr } } }
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      calls = {}
    end,
    post_case = function()
      github.runner_set(nil)
    end,
  },
})

T["graphql_command"] = MiniTest.new_set()

T["graphql_command"]["should pass strings raw and numbers typed"] = function()
  eq(github.graphql_command("query{}", { owner = "123", number = 7, draft = true }), {
    "gh", "api", "graphql", "-f", "query=query{}", "-F", "draft=true", "-F", "number=7", "-f", "owner=123",
  })
end

T["pull"] = MiniTest.new_set()

T["pull"]["should fill the cache shape from one query"] = function()
  github.runner_set(runner_stub(function()
    return ok_json(response(pull_request()))
  end))
  local err, snapshot, meta = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, nil)
  eq(#calls, 1)
  eq(variable(calls[1].cmd, "owner"), "owner")
  eq(variable(calls[1].cmd, "name"), "name")
  eq({ variable(calls[1].cmd, "number") }, { "7", "-F" })
  eq(variable(calls[1].cmd, "query"), github.PULL_QUERY)
  eq(meta, { cost = 1, remaining = 4999, requests = 1 })
  eq(snapshot.id, "PR_1")
  eq(snapshot.head_oid, "head111")
  eq(snapshot.base_oid, "base000")
  eq(snapshot.title, "Add the thing")
  eq(snapshot.author, "agent")
  eq(snapshot.base, "main")
  eq(snapshot.head, "feat/thing")
  eq(snapshot.state, "OPEN")
  eq(snapshot.files, { { path = "a.lua", additions = 3, deletions = 1, change_type = "MODIFIED" } })
  eq(snapshot.timeline, {
    { kind = "comment", id = "IC1", body = "looks good", created_at = "2026-12-02T00:00:00Z", author = "rev" },
  })
  eq(snapshot.pending_review, nil)
  local thread = snapshot.threads[1]
  eq(thread.id, "T1")
  eq(thread.line, 4)
  eq(thread.start_line, nil)
  eq(thread.side, "RIGHT")
  eq(thread.resolved, false)
  eq(thread.can_reply, true)
  eq(thread.comments_total, 1)
  eq(thread.comments[1], {
    id = "C1",
    database_id = 991,
    body = "why?",
    created_at = "2026-12-01T00:00:00Z",
    author = "rev",
    state = "SUBMITTED",
    review_id = "R1",
    review_state = "COMMENTED",
    commit = "head111",
    original_commit = "head000",
    outdated = false,
  })
end

T["pull"]["should give a snapshot the cache accepts as is"] = function()
  local root = vim.fn.tempname()
  storage.roots_set(root .. "/data", root .. "/cache")
  github.runner_set(runner_stub(function()
    return ok_json(response(pull_request()))
  end))
  local _, snapshot = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  local stored, err = cache.cache_replace("owner/name", 7, snapshot, 100)
  eq(err, nil)
  local read = cache.cache_read("owner/name", 7)
  eq(read.threads[1].comments[1].database_id, 991)
  eq(read.head, stored.head)
  storage.roots_set(nil, nil)
  vim.fn.delete(root, "rf")
end

T["pull"]["should read your pending review"] = function()
  local pending = {
    nodes = {
      {
        id = "PRR_1",
        body = "draft body",
        commit = { oid = "head111" },
        viewerDidAuthor = true,
        comments = { nodes = { { id = "PC1", body = "pending note", path = "a.lua", line = 2, startLine = vim.NIL } } },
      },
    },
  }
  github.runner_set(runner_stub(function()
    return ok_json(response(pull_request({ pending = pending })))
  end))
  local _, snapshot = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(snapshot.pending_review, {
    id = "PRR_1",
    body = "draft body",
    commit = "head111",
    viewer_did_author = true,
    comments = { { id = "PC1", body = "pending note", path = "a.lua", line = 2 } },
  })
end

T["pull"]["should default missing and null fields instead of failing"] = function()
  local pr = {
    headRefOid = "head111",
    title = vim.NIL,
    body = vim.NIL,
    author = vim.NIL,
    files = vim.NIL,
    reviewThreads = { nodes = { { id = "T", comments = vim.NIL } } },
  }
  github.runner_set(runner_stub(function()
    return ok_json(response(pr))
  end))
  local err, snapshot = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, nil)
  eq(snapshot.title, "")
  eq(snapshot.body, "")
  eq(snapshot.author, "")
  eq(snapshot.files, {})
  eq(snapshot.timeline, {})
  eq(snapshot.threads[1].comments, {})
  eq(snapshot.threads[1].path, "")
end

T["pull"]["should note when a thread has more comments than were read"] = function()
  local pr = pull_request()
  pr.reviewThreads.nodes[1].comments.totalCount = 75
  github.runner_set(runner_stub(function()
    return ok_json(response(pr))
  end))
  local _, snapshot = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(snapshot.threads[1].comments_total, 75)
  eq(#snapshot.threads[1].comments, 1)
end

T["pull"]["should page only the connections that report more pages"] = function()
  local first = pull_request({
    files = connection({ { path = "1.lua", additions = 1, deletions = 0, changeType = "ADDED" } }, true, "F1"),
  })
  local pages = {
    F1 = { files = connection({ { path = "2.lua", additions = 1, deletions = 0, changeType = "ADDED" } }, true, "F2") },
    F2 = { files = connection({ { path = "3.lua", additions = 0, deletions = 2, changeType = "DELETED" } }) },
  }
  github.runner_set(runner_stub(function(cmd)
    local after = variable(cmd, "after")
    if not after then
      return ok_json(response(first))
    end
    return ok_json(response(pages[after], { cost = 1, remaining = 4990 }))
  end))
  local err, snapshot, meta = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, nil)
  eq(#calls, 3)
  expect_match(variable(calls[2].cmd, "query"), "files%(first:100, after:%$after%)")
  eq(variable(calls[3].cmd, "after"), "F2")
  eq(vim.tbl_map(function(f)
    return f.path
  end, snapshot.files), { "1.lua", "2.lua", "3.lua" })
  eq(#snapshot.threads, 1)
  eq(meta, { cost = 3, remaining = 4990, requests = 3 })
end

T["pull"]["should page threads and comments as well as files"] = function()
  local first = pull_request({
    reviewThreads = connection({ { id = "T1" } }, true, "T"),
    comments = connection({ { id = "IC1" } }, true, "C"),
  })
  github.runner_set(runner_stub(function(cmd)
    local after = variable(cmd, "after")
    if after == "T" then
      return ok_json(response({ reviewThreads = connection({ { id = "T2" } }) }))
    elseif after == "C" then
      return ok_json(response({ comments = connection({ { id = "IC2" } }) }))
    end
    return ok_json(response(first))
  end))
  local err, snapshot = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, nil)
  eq(vim.tbl_map(function(t)
    return t.id
  end, snapshot.threads), { "T1", "T2" })
  eq(vim.tbl_map(function(c)
    return c.id
  end, snapshot.timeline), { "IC1", "IC2" })
end

T["pull"]["should fail when a page fails partway"] = function()
  local first = pull_request({ files = connection({}, true, "F1") })
  github.runner_set(runner_stub(function(cmd)
    if variable(cmd, "after") then
      return { code = 1, stdout = "", stderr = "HTTP 502: Bad Gateway" }
    end
    return ok_json(response(first))
  end))
  local err, snapshot = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, "gh api graphql failed: HTTP 502: Bad Gateway")
  eq(snapshot, nil)
end

T["pull"]["should stop when pagination does not advance"] = function()
  local first = pull_request({ files = connection({}, true, "SAME") })
  github.runner_set(runner_stub(function(cmd)
    if variable(cmd, "after") then
      return ok_json(response({ files = connection({}, true, "SAME") }))
    end
    return ok_json(response(first))
  end))
  local err = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, "files pagination did not advance")
end

T["pull"]["should stop when more pages are reported without a cursor"] = function()
  github.runner_set(runner_stub(function()
    return ok_json(response(pull_request({ files = connection({}, true, nil) })))
  end))
  local err = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, "files reports more pages but no cursor")
end

T["pull"]["should stop after the most pages it allows"] = function()
  local saved = github.PAGES_MAX
  github.PAGES_MAX = 2
  local n = 0
  github.runner_set(runner_stub(function(cmd)
    if variable(cmd, "after") then
      n = n + 1
      return ok_json(response({ files = connection({}, true, "P" .. n) }))
    end
    return ok_json(response(pull_request({ files = connection({}, true, "P0") })))
  end))
  local err = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  github.PAGES_MAX = saved
  eq(err, "files: more than 2 pages")
end

T["pull"]["should report gh failing with its stderr"] = function()
  github.runner_set(runner_stub(function()
    return { code = 1, stdout = "", stderr = "gh: To get started with GitHub CLI, please run:  gh auth login\n" }
  end))
  local err, snapshot = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  expect_match(err, "^gh api graphql failed: gh: To get started")
  eq(snapshot, nil)
end

T["pull"]["should report graphql errors when gh exits non-zero without stderr"] = function()
  github.runner_set(runner_stub(function()
    return { code = 1, stdout = vim.json.encode({ errors = { { message = "Something went wrong" } } }), stderr = "" }
  end))
  local err = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, "gh api graphql failed: Something went wrong")
end

T["pull"]["should report graphql errors even when gh exits zero"] = function()
  github.runner_set(runner_stub(function()
    return ok_json({ data = vim.NIL, errors = { { message = "a" }, { message = "b" } } })
  end))
  local err = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, "gh api graphql failed: a; b")
end

T["pull"]["should report partial json"] = function()
  local full = vim.json.encode(response(pull_request()))
  github.runner_set(runner_stub(function()
    return { code = 0, stdout = full:sub(1, math.floor(#full / 2)), stderr = "" }
  end))
  local err, snapshot = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, "gh api graphql gave unreadable output")
  eq(snapshot, nil)
end

T["pull"]["should report empty output and output that is not an object"] = function()
  for _, stdout in ipairs({ "", "[]", "42", "null" }) do
    github.runner_set(runner_stub(function()
      return { code = 0, stdout = stdout, stderr = "" }
    end))
    local err = await(function(cb)
      github.pull("owner/name", 7, nil, cb)
    end)
    expect_match(err, "^gh api graphql gave ")
  end
end

T["pull"]["should report a missing repository or pull request"] = function()
  github.runner_set(runner_stub(function()
    return ok_json({ data = { repository = vim.NIL } })
  end))
  eq(await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end), "no repository owner/name on GitHub")
  github.runner_set(runner_stub(function()
    return ok_json({ data = { repository = { pullRequest = vim.NIL } } })
  end))
  eq(await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end), "no pull request #7 in owner/name")
end

T["pull"]["should report a pull request without a head commit"] = function()
  github.runner_set(runner_stub(function()
    return ok_json(response(pull_request({ headRefOid = "" })))
  end))
  eq(await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end), "gh api graphql gave a pull request without headRefOid")
end

T["pull"]["should refuse a bad slug or number without running gh"] = function()
  github.runner_set(runner_stub(function()
    return ok_json({})
  end))
  for _, slug in ipairs({ "nope", "a/b/c", "", 5 }) do
    expect_match(await(function(cb)
      github.pull(slug, 7, nil, cb)
    end), "^not a GitHub repository")
  end
  for _, number in ipairs({ 0, -1, 1.5, "7" }) do
    eq(await(function(cb)
      github.pull("owner/name", number, nil, cb)
    end), "pr number must be a positive integer")
  end
  eq(#calls, 0)
end

T["pull"]["should time out when gh hangs"] = function()
  github.runner_set(runner_stub(function()
    return nil
  end))
  local err = await(function(cb)
    github.pull("owner/name", 7, { timeout = 30 }, cb)
  end)
  eq(err, "gh api graphql failed: timed out after 30ms")
  eq(calls[1].killed, true)
end

T["pull"]["should return at once and never answer when gh hangs without a timeout"] = function()
  github.runner_set(runner_stub(function()
    return nil
  end))
  local answered = false
  github.pull("owner/name", 7, nil, function()
    answered = true
  end)
  vim.wait(50)
  eq(answered, false)
  eq(#calls, 1)
end

T["pull"]["should give a spawn error when gh is not installed"] = function()
  github.runner_set(function()
    error("ENOENT: no such file or directory (cmd): 'gh'")
  end)
  local err = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  expect_match(err, "ENOENT")
end

T["pull"]["should read reviews, pushes, checks, the viewer and the repository id for the overview"] = function()
  local pr = pull_request({
    url = "https://github.com/owner/name/pull/7",
    createdAt = "2026-12-01T00:00:00Z",
    additions = 10,
    deletions = 4,
    changedFiles = 2,
    reviews = { nodes = {
      { id = "R1", state = "CHANGES_REQUESTED", body = "fix it", submittedAt = "2026-12-01T12:00:00Z", author = { login = "rev" } },
    } },
    pushes = { nodes = {
      { commit = { oid = "c0", messageHeadline = "initial", committedDate = "2026-11-30T00:00:00Z", author = { name = "A", user = { login = "agent" } } } },
      { commit = { oid = "c1", messageHeadline = "fix one", committedDate = "2026-12-03T00:00:00Z", author = { name = "A", user = { login = "agent" } } } },
      { commit = { oid = "c2", messageHeadline = "fix two", committedDate = "2026-12-03T00:05:00Z", author = { name = "Bot Name", user = vim.NIL } } },
    } },
    checks = { nodes = { { commit = { statusCheckRollup = { state = "PENDING", contexts = { nodes = {
      { __typename = "CheckRun", name = "test", status = "COMPLETED", conclusion = "SUCCESS" },
      { __typename = "CheckRun", name = "lint", status = "COMPLETED", conclusion = "FAILURE" },
      { __typename = "CheckRun", name = "e2e", status = "IN_PROGRESS", conclusion = vim.NIL },
      { __typename = "StatusContext", context = "ci/legacy", state = "SUCCESS" },
      { __typename = "StatusContext", context = "ci/odd", state = "WHATEVER" },
    } } } } } } },
  })
  local answer = response(pr)
  answer.data.viewer = { login = "me" }
  answer.data.repository.id = "R_repo"
  github.runner_set(runner_stub(function()
    return ok_json(answer)
  end))
  local err, snapshot = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, nil)
  eq(snapshot.viewer, "me")
  eq(snapshot.repo_id, "R_repo")
  eq(snapshot.url, "https://github.com/owner/name/pull/7")
  eq(snapshot.created_at, "2026-12-01T00:00:00Z")
  eq({ snapshot.additions, snapshot.deletions, snapshot.changed_files }, { 10, 4, 2 })
  eq(snapshot.reviews, {
    { kind = "review", id = "R1", state = "CHANGES_REQUESTED", body = "fix it", created_at = "2026-12-01T12:00:00Z", author = "rev" },
  })
  eq(snapshot.checks, {
    { name = "test", state = "passed" },
    { name = "lint", state = "failed" },
    { name = "e2e", state = "pending" },
    { name = "ci/legacy", state = "passed" },
    { name = "ci/odd", state = "pending" },
  })
  -- The review, the comment, then one push of the two commits after opening.
  eq(vim.tbl_map(function(entry)
    return entry.kind
  end, snapshot.timeline), { "review", "comment", "push" })
  local push = snapshot.timeline[3]
  eq(push.author, "agent")
  eq(vim.tbl_map(function(c)
    return c.oid
  end, push.commits), { "c1", "c2" })
  eq(push.commits[2].author, "Bot Name")
end

T["pull"]["should sum the diffstat from the files when the PR's totals are missing"] = function()
  local pr = pull_request({
    files = connection({
      { path = "a.lua", additions = 3, deletions = 1, changeType = "MODIFIED" },
      { path = "b.lua", additions = 2, deletions = 0, changeType = "ADDED" },
    }),
  })
  github.runner_set(runner_stub(function()
    return ok_json(response(pr))
  end))
  local _, snapshot = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq({ snapshot.additions, snapshot.deletions, snapshot.changed_files }, { 5, 1, 2 })
  eq(snapshot.checks, {})
  eq(snapshot.reviews, {})
  eq(snapshot.viewer, nil)
end

T["timeline"] = MiniTest.new_set()

T["timeline"]["should order entries by time, keep ties in order and group consecutive commits"] = function()
  local comments = {
    { kind = "comment", id = "C1", created_at = "2026-12-02T00:00:00Z" },
    { kind = "comment", id = "C2", created_at = "2026-12-04T00:00:00Z" },
  }
  local reviews = { { kind = "review", id = "R1", created_at = "2026-12-02T00:00:00Z" } }
  local commits = {
    { oid = "a", created_at = "2026-12-03T00:00:00Z", author = "x" },
    { oid = "b", created_at = "2026-12-03T01:00:00Z", author = "x" },
    { oid = "c", created_at = "2026-12-05T00:00:00Z", author = "y" },
  }
  local timeline = github.timeline_build(comments, reviews, commits, "2026-12-01T00:00:00Z")
  eq(vim.tbl_map(function(e)
    return e.id or (e.kind .. #e.commits)
  end, timeline), { "C1", "R1", "push2", "C2", "push1" })
  eq(timeline[5].author, "y")
end

T["timeline"]["should leave out commits from before the PR was opened, and keep all when that is unknown"] = function()
  local commits = { { oid = "a", created_at = "2026-11-01T00:00:00Z" }, { oid = "b", created_at = "2026-12-05T00:00:00Z" } }
  eq(#github.timeline_build({}, {}, commits, "2026-12-01T00:00:00Z")[1].commits, 1)
  eq(#github.timeline_build({}, {}, commits, "")[1].commits, 2)
  eq(github.timeline_build({}, {}, {}, ""), {})
end

T["comment_post"] = MiniTest.new_set()

T["comment_post"]["should post with addComment on the PR's id and map the comment"] = function()
  github.runner_set(runner_stub(function()
    return ok_json({ data = { addComment = { commentEdge = { node = {
      id = "IC_1", body = "hi", createdAt = "2026-12-10T00:00:00Z", author = { login = "me" }, url = "https://github.com/o/r/pull/7#issuecomment-1",
    } } } } })
  end))
  local err, comment = await(function(cb)
    github.comment_post("PR_7", "hi \"there\"\nsecond line", nil, cb)
  end)
  eq(err, nil)
  eq(comment, { kind = "comment", id = "IC_1", body = "hi", created_at = "2026-12-10T00:00:00Z", author = "me", url = "https://github.com/o/r/pull/7#issuecomment-1" })
  eq(variable(calls[1].cmd, "query"), github.COMMENT_MUTATION)
  eq(variable(calls[1].cmd, "subject"), "PR_7")
  eq({ variable(calls[1].cmd, "body") }, { "hi \"there\"\nsecond line", "-f" })
end

T["comment_post"]["should report GitHub's refusal and an answer without the comment"] = function()
  github.runner_set(runner_stub(function()
    return ok_json({ data = { addComment = vim.NIL }, errors = { { type = "NOT_FOUND", path = { "addComment" }, message = "Could not resolve to a node" } } })
  end))
  local err = await(function(cb)
    github.comment_post("PR_7", "hi", nil, cb)
  end)
  expect_match(err, "Could not resolve to a node", true)
  github.runner_set(runner_stub(function()
    return ok_json({ data = { addComment = { commentEdge = vim.NIL } } })
  end))
  err = await(function(cb)
    github.comment_post("PR_7", "hi", nil, cb)
  end)
  eq(err, "GitHub did not return the comment")
end

T["comment_post"]["should refuse a missing id or empty text without running gh"] = function()
  github.runner_set(runner_stub(function()
    error("no request expected")
  end))
  for _, case in ipairs({ { nil, "hi" }, { "", "hi" }, { "PR_7", "" }, { "PR_7", " \n " }, { "PR_7", 42 } }) do
    local err = await(function(cb)
      github.comment_post(case[1], case[2], nil, cb)
    end)
    eq(type(err), "string")
  end
  eq(#calls, 0)
end

T["issue_create"] = MiniTest.new_set()

local function issue_answer()
  return ok_json({ data = { createIssue = { issue = { id = "I_1", number = 42, url = "https://github.com/o/r/issues/42" } } } })
end

T["issue_create"]["should create the issue in one request when the repository id is known"] = function()
  github.runner_set(runner_stub(function()
    return issue_answer()
  end))
  local err, issue = await(function(cb)
    github.issue_create({ slug = "o/r", repository_id = "R_1", title = "Fix it", body = "text\n\nlink" }, nil, cb)
  end)
  eq(err, nil)
  eq(issue, { id = "I_1", number = 42, url = "https://github.com/o/r/issues/42" })
  eq(#calls, 1)
  eq(variable(calls[1].cmd, "query"), github.ISSUE_MUTATION)
  eq(variable(calls[1].cmd, "repo"), "R_1")
  eq(variable(calls[1].cmd, "title"), "Fix it")
  eq(variable(calls[1].cmd, "body"), "text\n\nlink")
end

T["issue_create"]["should look up the repository id first when it is not known"] = function()
  github.runner_set(runner_stub(function(cmd)
    if variable(cmd, "query") == github.REPOSITORY_ID_QUERY then
      return ok_json({ data = { repository = { id = "R_looked" } } })
    end
    return issue_answer()
  end))
  local err, issue = await(function(cb)
    github.issue_create({ slug = "o/r", title = "Fix it", body = "" }, nil, cb)
  end)
  eq(err, nil)
  eq(issue.number, 42)
  eq(#calls, 2)
  eq(variable(calls[1].cmd, "owner"), "o")
  eq(variable(calls[2].cmd, "repo"), "R_looked")
end

T["issue_create"]["should fail when the repository is not found or GitHub refuses"] = function()
  github.runner_set(runner_stub(function()
    return ok_json({ data = { repository = vim.NIL } })
  end))
  local err = await(function(cb)
    github.issue_create({ slug = "o/r", title = "t", body = "" }, nil, cb)
  end)
  eq(err, "no repository o/r on GitHub")
  github.runner_set(runner_stub(function()
    return { code = 1, stdout = "", stderr = "HTTP 410: Issues are disabled" }
  end))
  err = await(function(cb)
    github.issue_create({ slug = "o/r", repository_id = "R_1", title = "t", body = "" }, nil, cb)
  end)
  expect_match(err, "Issues are disabled", true)
  github.runner_set(runner_stub(function()
    return ok_json({ data = { createIssue = { issue = { id = "I_1" } } } })
  end))
  err = await(function(cb)
    github.issue_create({ slug = "o/r", repository_id = "R_1", title = "t2", body = "" }, nil, cb)
  end)
  eq(err, "GitHub did not return the issue")
end

T["issue_create"]["should refuse bad requests without running gh"] = function()
  github.runner_set(runner_stub(function()
    error("no request expected")
  end))
  local bad = {
    "not a table",
    { slug = "nope", title = "t", body = "" },
    { slug = "o/r", title = "", body = "" },
    { slug = "o/r", title = "  ", body = "" },
    { slug = "o/r", title = "t", body = nil },
  }
  for _, request in ipairs(bad) do
    local err = await(function(cb)
      github.issue_create(request, nil, cb)
    end)
    eq(type(err), "string")
  end
  eq(#calls, 0)
end

T["answers"] = MiniTest.new_set()

T["answers"]["should keep the items after a null one in a list"] = function()
  local pr = pull_request({ comments = connection({ vim.NIL, { id = "IC2", body = "b", createdAt = "", author = vim.NIL } }) })
  pr.reviewThreads.nodes = { vim.NIL, pr.reviewThreads.nodes[1] }
  github.runner_set(runner_stub(function()
    return ok_json(response(pr))
  end))
  local err, snapshot = await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
  eq(err, nil)
  eq(#snapshot.threads, 1)
  eq(snapshot.timeline[1].id, "IC2")
end

T["answers"]["should give GitHub's reason when an answer has a message and no errors"] = function()
  github.runner_set(runner_stub(function()
    return { code = 1, stdout = vim.json.encode({ message = "Bad credentials" }), stderr = "" }
  end))
  eq((await(function(cb)
    github.graphql_partial("query{}", {}, nil, cb)
  end)), "GitHub: Bad credentials")
  eq((await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)), "gh api graphql failed: Bad credentials")
end

T["answers"]["should give stderr when an answer has neither a message nor errors"] = function()
  github.runner_set(runner_stub(function()
    return { code = 1, stdout = "{}", stderr = "gh: secondary rate limit (HTTP 403)\n" }
  end))
  eq((await(function(cb)
    github.graphql_partial("query{}", {}, nil, cb)
  end)), "GitHub: gh: secondary rate limit (HTTP 403)")
end

T["answers"]["should refuse text with a NUL instead of cutting it off"] = function()
  github.runner_set(runner_stub(function()
    error("no request expected")
  end))
  local err = await(function(cb)
    github.comment_post("PR_7", "before\0after", nil, cb)
  end)
  expect_match(err, "NUL byte", true)
  eq(#calls, 0)
end

local function pull_with_errors(pr, errors)
  local answer = response(pr)
  answer.errors = errors
  github.runner_set(runner_stub(function()
    return { code = 1, stdout = vim.json.encode(answer), stderr = "gh: Resource not accessible by personal access token" }
  end))
  return await(function(cb)
    github.pull("owner/name", 7, nil, cb)
  end)
end

T["answers"]["should pull what the token may read when the checks are forbidden"] = function()
  local path = { "repository", "pullRequest", "checks", "nodes", 0, "commit", "statusCheckRollup" }
  local err, snapshot = pull_with_errors(pull_request(), { { type = "FORBIDDEN", path = path, message = "Resource not accessible" } })
  eq(err, nil)
  eq(snapshot.title, "Add the thing")
  eq(#snapshot.threads, 1)
  eq(snapshot.checks, {})
end

T["answers"]["should fail the pull when the threads are missing or the error may pass"] = function()
  local err, snapshot = pull_with_errors(pull_request({ reviewThreads = vim.NIL }), {
    { type = "FORBIDDEN", path = { "repository", "pullRequest", "reviewThreads" }, message = "Resource not accessible" },
  })
  expect_match(err, "Resource not accessible", true)
  eq(snapshot, nil)
  err, snapshot = pull_with_errors(pull_request(), { { path = { "repository", "pullRequest", "reviews" }, message = "Something went wrong" } })
  eq(type(err), "string")
  eq(snapshot, nil)
end

T["comment_post"]["should take a comment that came back with an id as posted, errors or not"] = function()
  github.runner_set(runner_stub(function()
    local node = { id = "IC_1", body = "hi", createdAt = "2026-12-10T00:00:00Z", author = vim.NIL }
    return {
      code = 1,
      stdout = vim.json.encode({
        data = { addComment = { commentEdge = { node = node } } },
        errors = { { path = { "addComment", "commentEdge", "node", "author" }, message = "Something went wrong" } },
      }),
      stderr = "gh: Something went wrong",
    }
  end))
  local err, comment = await(function(cb)
    github.comment_post("PR_8", "hi", nil, cb)
  end)
  eq(err, nil)
  eq(comment.id, "IC_1")
end

-- A GitHub that keeps what is posted and loses the first answer; `posts`
-- false makes the first one never arrive.
local function losing_runner(posts, node, recent)
  local lost = false
  return runner_stub(function(cmd)
    local query = variable(cmd, "query")
    if not query:find("mutation", 1, true) then
      return ok_json({ data = { node = recent(lost and posts and { node } or {}) } })
    end
    if not lost then
      lost = true
      return { code = 1, stdout = "", stderr = "connection reset" }
    end
    return ok_json({ data = {
      addComment = { commentEdge = { node = node } },
      createIssue = { issue = node },
    } })
  end)
end

local function queries()
  return vim.tbl_map(function(call)
    return variable(call.cmd, "query"):find("mutation", 1, true) and "post" or "look"
  end, calls)
end

T["comment_post"]["should look for a comment whose answer was lost before posting it again"] = function()
  local now = os.date("!%Y-%m-%dT%H:%M:%SZ")
  local node = { id = "IC_9", body = "lost one", createdAt = now, viewerDidAuthor = true }
  for index, posts in ipairs({ true, false }) do
    calls = {}
    github.runner_set(losing_runner(posts, node, function(nodes)
      return { comments = { nodes = nodes } }
    end))
    local function post()
      return await(function(cb)
        github.comment_post("PR_" .. index, "lost one", nil, cb)
      end)
    end
    expect_match(post(), "connection reset", true)
    local err, comment = post()
    eq(err, nil)
    eq(comment.id, "IC_9")
    eq(queries(), posts and { "post", "look" } or { "post", "look", "post" })
  end
end

T["comment_post"]["should not take an older comment with the same text for the lost one"] = function()
  local node = { id = "IC_OLD", body = "LGTM", createdAt = "2020-01-01T00:00:00Z", viewerDidAuthor = true }
  github.runner_set(losing_runner(true, node, function(nodes)
    return { comments = { nodes = nodes } }
  end))
  for _ = 1, 2 do
    await(function(cb)
      github.comment_post("PR_OLD", "LGTM", nil, cb)
    end)
  end
  eq(queries(), { "post", "look", "post" })
end

T["comment_post"]["should post again at once when GitHub refused the first"] = function()
  github.runner_set(runner_stub(function()
    return ok_json({ data = { addComment = vim.NIL }, errors = { { type = "FORBIDDEN", path = { "addComment" }, message = "locked" } } })
  end))
  for _ = 1, 2 do
    expect_match(await(function(cb)
      github.comment_post("PR_LOCKED", "hi", nil, cb)
    end), "locked", true)
  end
  eq(queries(), { "post", "post" })
end

T["issue_create"]["should look for an issue whose answer was lost before creating it again"] = function()
  local node = { id = "I_9", number = 9, url = "u", title = "t", body = "b", viewerDidAuthor = true, createdAt = os.date("!%Y-%m-%dT%H:%M:%SZ") }
  github.runner_set(losing_runner(true, node, function(nodes)
    return { issues = { nodes = nodes } }
  end))
  local function make()
    return await(function(cb)
      github.issue_create({ slug = "o/r", repository_id = "R_LOST", title = "t", body = "b" }, nil, cb)
    end)
  end
  expect_match(make(), "connection reset", true)
  local err, issue = make()
  eq(err, nil)
  eq(issue, { id = "I_9", number = 9, url = "u" })
  eq(queries(), { "post", "look" })
end

T["comment_post"]["should give up on a post that never answers"] = function()
  local saved = github.WRITE_TIMEOUT_MS
  github.WRITE_TIMEOUT_MS = 30
  github.runner_set(runner_stub(function() end))
  local err = await(function(cb)
    github.comment_post("PR_HANG", "hi", nil, cb)
  end)
  github.WRITE_TIMEOUT_MS = saved
  expect_match(err, "timed out", true)
end

T["host"] = MiniTest.new_set()

T["host"]["should ask the repository's own server when it is not github.com"] = function()
  local function server(cmd)
    for i, arg in ipairs(cmd) do
      if arg == "--hostname" then
        return cmd[i + 1]
      end
    end
  end
  github.runner_set(runner_stub(function(cmd)
    if variable(cmd, "query"):find("createIssue", 1, true) then
      return issue_answer()
    end
    return ok_json(response(pull_request()))
  end))
  for slug, host in pairs({ ["ghe.corp.example:owner/name"] = "ghe.corp.example", ["owner/name"] = false }) do
    calls = {}
    eq((await(function(cb)
      github.pull(slug, 7, nil, cb)
    end)), nil)
    eq({ (variable(calls[1].cmd, "owner")), (variable(calls[1].cmd, "name")) }, { "owner", "name" })
    await(function(cb)
      github.issue_create({ slug = slug, repository_id = "R_HOST", title = "t", body = "b" }, nil, cb)
    end)
    await(function(cb)
      github.submit({ slug = slug, number = 7, plan = { commit = "c", event = "COMMENT", body = "" } }, nil, cb)
    end)
    eq(#calls >= 3, true)
    for _, call in ipairs(calls) do
      eq(server(call.cmd) or false, host)
    end
  end
end

T["host"]["should name a repository for gh and the browser"] = function()
  eq({ github.slug_gh("o/r"), github.slug_url("o/r"), github.slug_host("o/r") }, { "o/r", "https://github.com/o/r" })
  local slug = "ghe.corp:o/r"
  eq({ github.slug_gh(slug), github.slug_url(slug), github.slug_host(slug) }, { "ghe.corp/o/r", "https://ghe.corp/o/r", "ghe.corp" })
end

return T
