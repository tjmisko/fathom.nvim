-- Live tests of PR comments, issues and the overview's pull fields against
-- the private sandbox repository tjmisko/fathom-sandbox (make test-live). Each
-- case creates what it needs with a unique name and closes or deletes it
-- when done. Nothing else on GitHub is touched.
local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match

local github = require("fathom.github")
local finish = require("fathom.ui.finish")

local REPO = "tjmisko/fathom-sandbox"
local TIMEOUT_MS = 60000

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

local function graphql(query, variables)
  local cmd = github.graphql_command(query, variables or {})
  return vim.json.decode(run(cmd), { luanil = { object = true, array = true } }).data
end

local function await(fn)
  local done, results = false, nil
  fn(function(...)
    done, results = true, { n = select("#", ...), ... }
  end)
  vim.wait(TIMEOUT_MS, function()
    return done
  end, 20)
  assert(done, "callback never called")
  return unpack(results, 1, results.n)
end

local function stamp(name)
  return string.format("%s-%06d-%s", os.date("%Y%m%d%H%M%S"), math.random(0, 999999), name)
end

---Push a head branch off main with one change and open a PR from it.
---@param name string
---@return integer number
local function pr_open(name)
  local head = "fathom-live/" .. stamp(name)
  opened = opened or {}
  opened.branches = { head }
  run({ "git", "checkout", "-q", "-B", head, "origin/main" }, checkout)
  vim.fn.writefile({ "overview " .. head }, checkout .. "/overview.txt")
  run({ "git", "add", "overview.txt" }, checkout)
  run({ "git", "commit", "-q", "-m", "live: " .. name }, checkout)
  run({ "git", "push", "-q", "origin", head }, checkout)
  local url = run({
    "gh", "pr", "create", "-R", REPO, "--base", "main", "--head", head,
    "--title", "fathom live test: " .. name, "--body", "## Opened by\n\nfathom.nvim's live tests; closed when they finish.",
  })
  local number = tonumber(url:match("/pull/(%d+)"))
  assert(number, "no PR number in " .. url)
  opened.number = number
  return number
end

local function cleanup()
  if not opened then
    return
  end
  if opened.number then
    pcall(run, { "gh", "pr", "close", tostring(opened.number), "-R", REPO })
  end
  if opened.issue then
    pcall(run, { "gh", "issue", "close", tostring(opened.issue), "-R", REPO })
  end
  if opened.branches and #opened.branches > 0 then
    local cmd = { "git", "push", "-q", "origin", "--delete" }
    vim.list_extend(cmd, opened.branches)
    pcall(run, cmd, checkout)
  end
  opened = nil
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
      run({ "git", "config", "user.name", "fathom live tests" }, checkout)
      run({ "git", "config", "user.email", "fathom-live@example.invalid" }, checkout)
    end,
    pre_case = function()
      if not checkout then
        MiniTest.skip("gh is not authenticated; live tests need gh auth")
      end
    end,
    post_case = function()
      cleanup()
    end,
    post_once = function()
      if checkout then
        vim.fn.delete(checkout, "rf")
      end
    end,
  },
})

T["should read the overview's fields and post a PR comment that the next pull shows"] = function()
  local number = pr_open("comment")
  local err, snapshot, meta = await(function(cb)
    github.pull(REPO, number, { timeout = TIMEOUT_MS }, cb)
  end)
  eq(err, nil)
  eq(type(snapshot.id), "string")
  eq(type(snapshot.repo_id), "string")
  eq(type(snapshot.viewer), "string")
  expect_match(snapshot.url, "/tjmisko/fathom%-sandbox/pull/" .. number .. "$")
  expect_match(snapshot.created_at, "^%d%d%d%d%-%d%d%-%d%dT")
  eq({ snapshot.additions >= 1, snapshot.changed_files }, { true, 1 })
  eq(type(snapshot.checks), "table")
  eq(snapshot.reviews, {})
  eq(snapshot.timeline, {})
  eq(meta.requests, 1)

  local body = "fathom live comment " .. stamp("c") .. "\n\nwith `code` and \"quotes\""
  local comment
  err, comment = await(function(cb)
    github.comment_post(snapshot.id, body, { timeout = TIMEOUT_MS }, cb)
  end)
  eq(err, nil)
  eq(comment.body, body)
  eq(comment.author, snapshot.viewer)
  expect_match(comment.url, "#issuecomment%-")

  local data = graphql("query($owner:String!,$name:String!,$number:Int!){ repository(owner:$owner,name:$name){ pullRequest(number:$number){ comments(first:10){ nodes{ id body } } } } }", {
    owner = "tjmisko", name = "fathom-sandbox", number = number,
  })
  local nodes = data.repository.pullRequest.comments.nodes
  eq(#nodes, 1)
  eq({ nodes[1].id, nodes[1].body }, { comment.id, body })

  local again
  err, again = await(function(cb)
    github.pull(REPO, number, { timeout = TIMEOUT_MS }, cb)
  end)
  eq(err, nil)
  eq(#again.timeline, 1)
  eq({ again.timeline[1].kind, again.timeline[1].id }, { "comment", comment.id })
end

T["should report GitHub refusing a comment on a node that does not exist"] = function()
  local err = await(function(cb)
    github.comment_post("PR_doesnotexist", "never posted", { timeout = TIMEOUT_MS }, cb)
  end)
  eq(type(err), "string")
  expect_match(err, "Could not resolve to a node")
end

T["should create an issue from a draft with a permalink, looking up the repository, then close it"] = function()
  opened = {}
  local head = run({ "git", "rev-parse", "origin/main" }, checkout)
  local title = "fathom live issue " .. stamp("i")
  local draft = { id = "d1", type = "issue", body = title .. "\nThe second line.", anchor = { commit = head, path = "README.md", side = "RIGHT", line = 1 } }
  local text = finish.issue_text(draft, { slug = REPO, number = 1 })
  eq(text.title, title)
  local err, issue = await(function(cb)
    github.issue_create({ slug = REPO, title = text.title, body = text.body }, { timeout = TIMEOUT_MS }, cb)
  end)
  eq(err, nil)
  opened.issue = issue.number
  expect_match(issue.url, "/tjmisko/fathom%-sandbox/issues/" .. issue.number .. "$")

  local data = graphql("query($owner:String!,$name:String!,$number:Int!){ repository(owner:$owner,name:$name){ issue(number:$number){ title body state } } }", {
    owner = "tjmisko", name = "fathom-sandbox", number = issue.number,
  })
  local read = data.repository.issue
  eq(read.title, title)
  eq(read.state, "OPEN")
  expect_match(read.body, "https://github.com/tjmisko/fathom-sandbox/blob/" .. head .. "/README.md#L1", true)
  expect_match(read.body, "From the review of [#1](https://github.com/tjmisko/fathom-sandbox/pull/1)", true)
end

return T
