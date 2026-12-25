-- Async `gh api graphql`. pull() reads a PR into the cache shape with one
-- query (cost 1), paginating a connection separately only when it reports
-- more pages. Submit (step 4) goes through graphql() the same way. Every call
-- goes through an injectable runner and answers through a callback on the
-- main loop.

local process = require("fathom.process")

local M = {}

---@type fathom.Runner
local runner = process.runner_system

---Replace the runner (tests). nil restores vim.system.
---@param fn fathom.Runner|nil
---@return fathom.Runner previous
function M.runner_set(fn)
  local previous = runner
  runner = fn or process.runner_system
  return previous
end

-- Node selections, shared by the pull query and the page queries so a page
-- maps exactly like the first.
local FILE_NODE = "path additions deletions changeType"
local THREAD_NODE = [[id isResolved isOutdated path line startLine diffSide startDiffSide originalLine originalStartLine subjectType viewerCanReply
        comments(first:50){ totalCount nodes{ id fullDatabaseId body createdAt author{login} state
          pullRequestReview{id state} replyTo{id} commit{oid} originalCommit{oid} outdated } }]]
local COMMENT_NODE = "id body createdAt author{login}"

-- For the overview: submitted reviews, the commits pushed (the last 100),
-- and the checks on the head commit. Not paginated: the overview shows what
-- the first page holds.
local OVERVIEW_FIELDS = [[
    url createdAt additions deletions changedFiles
    reviews(first:100, states:[APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED]){ nodes{ id state body submittedAt author{login} } }
    pushes: commits(last:100){ nodes{ commit{ oid messageHeadline committedDate author{ name user{login} } } } }
    checks: commits(last:1){ nodes{ commit{ statusCheckRollup{ state contexts(first:100){ nodes{
      __typename ... on CheckRun{ name status conclusion } ... on StatusContext{ context state } } } } } } }]]

M.PULL_QUERY = [[
query($owner:String!,$name:String!,$number:Int!){
  rateLimit{cost remaining}
  viewer{login}
  repository(owner:$owner,name:$name){ id pullRequest(number:$number){
    id title body headRefOid baseRefOid headRefName baseRefName state author{login}
]] .. OVERVIEW_FIELDS .. [[

    files(first:100){ totalCount pageInfo{hasNextPage endCursor} nodes{ ]] .. FILE_NODE .. [[ } }
    pending: reviews(first:1, states:[PENDING]){ nodes{ id body commit{oid} viewerDidAuthor
      comments(first:100){ nodes{ id body path line startLine } } } }
    reviewThreads(first:100){ totalCount pageInfo{hasNextPage endCursor} nodes{
      ]] .. THREAD_NODE .. [[ } }
    comments(first:100){ totalCount pageInfo{hasNextPage endCursor} nodes{ ]] .. COMMENT_NODE .. [[ } }
  } } }
]]

---A query for one more page of a pullRequest connection.
---@param connection string
---@param node string
---@return string
local function page_query(connection, node)
  return string.format(
    [[
query($owner:String!,$name:String!,$number:Int!,$after:String!){
  rateLimit{cost remaining}
  repository(owner:$owner,name:$name){ pullRequest(number:$number){
    %s(first:100, after:$after){ pageInfo{hasNextPage endCursor} nodes{ %s } }
  } } }
]],
    connection,
    node
  )
end

-- The connections pull paginates, in the order it pages them.
M.PAGED_CONNECTIONS = {
  { name = "files", query = page_query("files", FILE_NODE) },
  { name = "reviewThreads", query = page_query("reviewThreads", THREAD_NODE) },
  { name = "comments", query = page_query("comments", COMMENT_NODE) },
}

-- A connection that keeps reporting more pages stops here.
M.PAGES_MAX = 50

---@class fathom.GithubOpts
---@field timeout integer|nil ms per request
---@field partial_ok (fun(data: table, errors: fathom.GraphqlError[]): boolean)|nil M.graphql: take data that came back with errors

---@class fathom.GraphqlMeta
---@field cost integer|nil
---@field remaining integer|nil

---Argv for `gh api graphql`: strings as -f (raw), numbers and booleans as -F
---(typed), so a repo named "123" stays a string.
---@param query string
---@param variables table<string, string|number|boolean>
---@return string[]
function M.graphql_command(query, variables)
  local cmd = { "gh", "api", "graphql", "-f", "query=" .. query }
  local names = vim.tbl_keys(variables or {})
  table.sort(names)
  for _, name in ipairs(names) do
    local value = variables[name]
    local flag = type(value) == "string" and "-f" or "-F"
    vim.list_extend(cmd, { flag, name .. "=" .. tostring(value) })
  end
  return cmd
end

---The items of a list in an answer; one GitHub could not read is null there
---and left out.
---@param value any
---@return table
local function list(value)
  if type(value) ~= "table" then
    return {}
  end
  return vim.tbl_filter(function(item)
    return item ~= vim.NIL
  end, value)
end

---@class fathom.GraphqlError
---@field message string
---@field type string|nil GitHub's error type, e.g. "NOT_FOUND"
---@field path (string|integer)[] the field that failed; empty for the whole request
---@field invalid boolean GitHub found a variable invalid, so nothing ran

---@param response table
---@return fathom.GraphqlError[]
local function graphql_errors(response)
  return vim.tbl_map(function(e)
    if type(e) ~= "table" then
      return { message = tostring(e), path = {}, invalid = false }
    end
    return {
      message = tostring(e.message or "?"),
      type = type(e.type) == "string" and e.type or nil,
      path = list(e.path),
      invalid = type(e.extensions) == "table" and type(e.extensions.problems) == "table",
    }
  end, list(response.errors))
end

-- Errors that say GitHub did not do what was asked. Any other (a timeout, a
-- server error, one without a type) may come after it did.
local ERRORS_DEFINITE = { NOT_FOUND = true, FORBIDDEN = true, UNPROCESSABLE = true, INSUFFICIENT_SCOPES = true }

---@param errors fathom.GraphqlError[]
---@return boolean false for no errors
local function errors_definite(errors)
  for _, e in ipairs(errors) do
    if not e.invalid and not ERRORS_DEFINITE[e.type] then
      return false
    end
  end
  return #errors > 0
end

---What an answer says went wrong: its errors, or the message GitHub sends
---instead of them (bad credentials, rate limits).
---@param response table
---@return string|nil
local function graphql_errors_describe(response)
  local messages = vim.tbl_map(function(e)
    return e.message
  end, graphql_errors(response))
  if #messages > 0 then
    return table.concat(messages, "; ")
  end
  return type(response.message) == "string" and response.message ~= "" and response.message or nil
end

-- A process argument ends at a NUL, so text after one would be lost.
local NUL_ERROR = "the text holds a NUL byte, which cannot be sent; delete it"

---@param value any
---@return boolean
local function has_nul(value)
  if type(value) == "table" then
    for _, item in pairs(value) do
      if has_nul(item) then
        return true
      end
    end
    return false
  end
  return type(value) == "string" and value:find("\0", 1, true) ~= nil
end

---Run one GraphQL request and decode what came back, whatever gh's exit
---code: GitHub answers a partly failed request with both `data` and
---`errors`, and gh exits non-zero for it. `callback(nil, response, result)`
---when stdout holds a JSON object; else an error for the process.
---@param query string
---@param variables table<string, string|number|boolean>
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, response: table|nil, result: vim.SystemCompleted)
local function graphql_response(query, variables, opts, callback)
  if has_nul(variables) then
    vim.schedule(function()
      callback(NUL_ERROR, nil, { code = 1, signal = 0, stdout = "", stderr = "" })
    end)
    return
  end
  local cmd = M.graphql_command(query, variables)
  process.process_run(runner, cmd, { timeout = opts and opts.timeout }, function(result)
    local ok, response = pcall(vim.json.decode, result.stdout, { luanil = { object = true } })
    if ok and type(response) == "table" then
      callback(nil, response, result)
      return
    end
    if result.code ~= 0 then
      callback(process.process_error("gh api graphql", result), nil, result)
      return
    end
    callback("gh api graphql gave unreadable output", nil, result)
  end)
end

---Run one GraphQL request. `callback(nil, data, meta)` with the response's
---`data`; an error for a failed process, unreadable output, or GraphQL errors.
---@param query string
---@param variables table<string, string|number|boolean>
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, data: table|nil, meta: fathom.GraphqlMeta|nil)
function M.graphql(query, variables, opts, callback)
  graphql_response(query, variables, opts, function(err, response, result)
    if err then
      callback(err)
      return
    end
    ---@cast response table
    local graphql_err = graphql_errors_describe(response)
    local partial_ok = opts and opts.partial_ok
    if partial_ok and type(response.data) == "table" and partial_ok(response.data, graphql_errors(response)) then
      graphql_err = nil
    elseif result.code ~= 0 then
      local process_err = process.process_error("gh api graphql", result)
      if vim.trim(result.stderr) == "" and graphql_err then
        process_err = "gh api graphql failed: " .. graphql_err
      end
      callback(process_err)
      return
    end
    if graphql_err then
      callback("gh api graphql failed: " .. graphql_err)
      return
    end
    if type(response.data) ~= "table" then
      callback("gh api graphql gave no data")
      return
    end
    local rate = type(response.data.rateLimit) == "table" and response.data.rateLimit or {}
    callback(nil, response.data, { cost = rate.cost, remaining = rate.remaining })
  end)
end

---Run one GraphQL request whose top-level fields may fail one by one (aliased
---mutations). `callback(nil, data, field_errors)` with whatever data came
---back and each failed field's message by alias; an error only when there is
---no data at all (the process failed, or GitHub refused the whole request).
---`errors` holds every error of the answer (see errors_definite); it is empty
---when no answer was read, and the request may or may not have reached GitHub.
---@param query string
---@param variables table<string, string|number|boolean>
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, data: table|nil, field_errors: table<string, string>, errors: fathom.GraphqlError[])
function M.graphql_partial(query, variables, opts, callback)
  graphql_response(query, variables, opts, function(err, response, result)
    if err then
      callback(err, nil, {}, {})
      return
    end
    ---@cast response table
    local errors = graphql_errors(response)
    local field_errors = {}
    for _, e in ipairs(errors) do
      local field = e.path[1]
      if type(field) == "string" then
        field_errors[field] = field_errors[field] and (field_errors[field] .. "; " .. e.message) or e.message
      end
    end
    if type(response.data) ~= "table" then
      local stderr = vim.trim(result.stderr)
      local reason = graphql_errors_describe(response) or (stderr ~= "" and stderr) or "no data in the answer"
      callback("GitHub: " .. reason, nil, field_errors, errors)
      return
    end
    callback(nil, response.data, field_errors, errors)
  end)
end

---@param value any
---@return string
local function text(value)
  return type(value) == "string" and value or ""
end

---@param actor any
---@return string
local function login(actor)
  return type(actor) == "table" and text(actor.login) or ""
end

---@param object any
---@return string|nil
local function oid(object)
  return type(object) == "table" and type(object.oid) == "string" and object.oid or nil
end

---@param node table
---@return table
local function file_map(node)
  return {
    path = text(node.path),
    additions = tonumber(node.additions) or 0,
    deletions = tonumber(node.deletions) or 0,
    change_type = text(node.changeType),
  }
end

---@param node table
---@return table
local function thread_comment_map(node)
  local review = type(node.pullRequestReview) == "table" and node.pullRequestReview or {}
  return {
    id = text(node.id),
    database_id = tonumber(node.fullDatabaseId),
    body = text(node.body),
    created_at = text(node.createdAt),
    author = login(node.author),
    state = text(node.state),
    review_id = review.id,
    review_state = review.state,
    reply_to = type(node.replyTo) == "table" and node.replyTo.id or nil,
    commit = oid(node.commit),
    original_commit = oid(node.originalCommit),
    outdated = node.outdated == true,
  }
end

---@param node table
---@return fathom.CacheThread
local function thread_map(node)
  local comments = type(node.comments) == "table" and node.comments or {}
  local nodes = list(comments.nodes)
  return {
    id = text(node.id),
    path = text(node.path),
    line = node.line,
    start_line = node.startLine,
    side = node.diffSide,
    start_side = node.startDiffSide,
    original_line = node.originalLine,
    original_start_line = node.originalStartLine,
    subject_type = node.subjectType,
    resolved = node.isResolved == true,
    outdated = node.isOutdated == true,
    can_reply = node.viewerCanReply == true,
    comments = vim.tbl_map(thread_comment_map, nodes),
    -- More comments than the 50 read: the rest are not in the cache yet.
    comments_total = tonumber(comments.totalCount) or #nodes,
  }
end

---@param node table
---@return table
local function issue_comment_map(node)
  return {
    kind = "comment",
    id = text(node.id),
    body = text(node.body),
    created_at = text(node.createdAt),
    author = login(node.author),
  }
end

---@param pending any the `pending` alias
---@return table|nil
local function pending_review_map(pending)
  local review = type(pending) == "table" and list(pending.nodes)[1] or nil
  if type(review) ~= "table" then
    return nil
  end
  local comments = type(review.comments) == "table" and list(review.comments.nodes) or {}
  return {
    id = text(review.id),
    body = text(review.body),
    commit = oid(review.commit),
    viewer_did_author = review.viewerDidAuthor == true,
    comments = vim.tbl_map(function(node)
      return { id = text(node.id), body = text(node.body), path = text(node.path), line = node.line, start_line = node.startLine }
    end, comments),
  }
end

---The pull request in a response's data; an error when it is missing.
---@param data table
---@param slug string
---@param number integer
---@return table|nil
---@return string|nil err
local function pull_request_of(data, slug, number)
  if type(data.repository) ~= "table" then
    return nil, "no repository " .. slug .. " on GitHub"
  end
  local pr = data.repository.pullRequest
  if type(pr) ~= "table" then
    return nil, string.format("no pull request #%d in %s", number, slug)
  end
  return pr
end

---@param node table
---@return table
local function review_map(node)
  return {
    kind = "review",
    id = text(node.id),
    state = text(node.state),
    body = text(node.body),
    created_at = text(node.submittedAt),
    author = login(node.author),
  }
end

---A commit pushed to the PR, from the `pushes` alias.
---@param node any
---@return table|nil
local function push_commit_map(node)
  local commit = type(node) == "table" and type(node.commit) == "table" and node.commit or nil
  if not commit or type(commit.oid) ~= "string" then
    return nil
  end
  local author = type(commit.author) == "table" and commit.author or {}
  local who = login(author.user)
  return {
    oid = commit.oid,
    headline = text(commit.messageHeadline),
    created_at = text(commit.committedDate),
    author = who ~= "" and who or text(author.name),
  }
end

local CHECK_RUN_STATE = {
  SUCCESS = "passed",
  NEUTRAL = "passed",
  SKIPPED = "passed",
  FAILURE = "failed",
  TIMED_OUT = "failed",
  CANCELLED = "failed",
  ACTION_REQUIRED = "failed",
  STARTUP_FAILURE = "failed",
  STALE = "failed",
}
local STATUS_STATE = { SUCCESS = "passed", FAILURE = "failed", ERROR = "failed", PENDING = "pending", EXPECTED = "pending" }

---The checks on the head commit, each passed, failed or pending.
---@param checks any the `checks` alias
---@return { name: string, state: "passed"|"failed"|"pending" }[]
local function checks_map(checks)
  local node = type(checks) == "table" and list(checks.nodes)[1] or nil
  local commit = type(node) == "table" and type(node.commit) == "table" and node.commit or {}
  local rollup = type(commit.statusCheckRollup) == "table" and commit.statusCheckRollup or {}
  local contexts = type(rollup.contexts) == "table" and list(rollup.contexts.nodes) or {}
  local out = {}
  for _, context in ipairs(contexts) do
    if type(context) == "table" then
      if context.__typename == "StatusContext" then
        table.insert(out, { name = text(context.context), state = STATUS_STATE[context.state] or "pending" })
      else
        local state = "pending"
        if context.status == "COMPLETED" then
          state = CHECK_RUN_STATE[context.conclusion] or "failed"
        end
        table.insert(out, { name = text(context.name), state = state })
      end
    end
  end
  return out
end

---The conversation, oldest first: issue comments, submitted reviews, and the
---commits pushed after the PR was opened, consecutive ones as one push.
---Commits from before the PR was opened are part of opening it and left out.
---@param comments table[]
---@param reviews table[]
---@param commits table[]
---@param opened_at string ISO 8601, "" when unknown
---@return table[]
function M.timeline_build(comments, reviews, commits, opened_at)
  local entries = {}
  for _, entry in ipairs(comments) do
    table.insert(entries, { entry = entry })
  end
  for _, entry in ipairs(reviews) do
    table.insert(entries, { entry = entry })
  end
  for _, commit in ipairs(commits) do
    if opened_at == "" or commit.created_at > opened_at then
      table.insert(entries, { commit = commit, entry = { created_at = commit.created_at } })
    end
  end
  -- ISO 8601 in UTC sorts as text; ties keep their order.
  for index, item in ipairs(entries) do
    item.order = index
  end
  table.sort(entries, function(a, b)
    local a_at, b_at = a.entry.created_at or "", b.entry.created_at or ""
    if a_at ~= b_at then
      return a_at < b_at
    end
    return a.order < b.order
  end)
  local timeline = {}
  for _, item in ipairs(entries) do
    local last = timeline[#timeline]
    if not item.commit then
      table.insert(timeline, item.entry)
    elseif last and last.kind == "push" then
      table.insert(last.commits, item.commit)
    else
      table.insert(timeline, { kind = "push", author = item.commit.author, created_at = item.commit.created_at, commits = { item.commit } })
    end
  end
  return timeline
end

---Map the pull query's pullRequest into the cache shape (core/cache.lua),
---with all connection pages already merged into it.
---@param pr table
---@param extra { viewer: string|nil, repo_id: string|nil }|nil read outside the pullRequest
---@return table snapshot
function M.snapshot_from_pull_request(pr, extra)
  extra = extra or {}
  local files = type(pr.files) == "table" and pr.files or {}
  local threads = type(pr.reviewThreads) == "table" and pr.reviewThreads or {}
  local comments = type(pr.comments) == "table" and pr.comments or {}
  local reviews = type(pr.reviews) == "table" and vim.tbl_map(review_map, list(pr.reviews.nodes)) or {}
  local commits = {}
  for _, node in ipairs(type(pr.pushes) == "table" and list(pr.pushes.nodes) or {}) do
    local commit = push_commit_map(node)
    if commit then
      table.insert(commits, commit)
    end
  end
  local file_list = vim.tbl_map(file_map, list(files.nodes))
  local additions, deletions = tonumber(pr.additions), tonumber(pr.deletions)
  if not additions or not deletions then
    additions, deletions = 0, 0
    for _, file in ipairs(file_list) do
      additions, deletions = additions + file.additions, deletions + file.deletions
    end
  end
  return {
    id = text(pr.id),
    repo_id = type(extra.repo_id) == "string" and extra.repo_id or nil,
    viewer = type(extra.viewer) == "string" and extra.viewer or nil,
    url = text(pr.url),
    created_at = text(pr.createdAt),
    head_oid = text(pr.headRefOid),
    base_oid = text(pr.baseRefOid),
    title = text(pr.title),
    body = text(pr.body),
    state = text(pr.state),
    author = login(pr.author),
    base = text(pr.baseRefName),
    head = text(pr.headRefName),
    additions = additions,
    deletions = deletions,
    changed_files = tonumber(pr.changedFiles) or #file_list,
    checks = checks_map(pr.checks),
    reviews = vim.deepcopy(reviews),
    pending_review = pending_review_map(pr.pending),
    threads = vim.tbl_map(thread_map, list(threads.nodes)),
    timeline = M.timeline_build(vim.tbl_map(issue_comment_map, list(comments.nodes)), reviews, commits, text(pr.createdAt)),
    files = file_list,
  }
end

---@param slug string
---@return string|nil owner
---@return string|nil name
local function slug_split(slug)
  if type(slug) ~= "string" then
    return nil
  end
  return slug:match("^([^/]+)/([^/]+)$")
end

---Fetch the remaining pages of one connection into `pr[connection]`, one
---request at a time.
---@param variables table
---@param pr table
---@param connection { name: string, query: string }
---@param opts fathom.GithubOpts|nil
---@param meta { cost: integer, requests: integer, remaining: integer|nil }
---@param callback fun(err: string|nil)
local function connection_pages_fetch(variables, pr, connection, opts, meta, callback)
  local target = pr[connection.name]
  local pages = 0
  local function next_page()
    local info = type(target.pageInfo) == "table" and target.pageInfo or {}
    if info.hasNextPage ~= true then
      callback(nil)
      return
    end
    pages = pages + 1
    if pages > M.PAGES_MAX then
      callback(string.format("%s: more than %d pages", connection.name, M.PAGES_MAX))
      return
    end
    local cursor = info.endCursor
    if type(cursor) ~= "string" or cursor == "" then
      callback(connection.name .. " reports more pages but no cursor")
      return
    end
    local page_variables = vim.tbl_extend("force", variables, { after = cursor })
    M.graphql(connection.query, page_variables, opts, function(err, data, page_meta)
      if err then
        callback(err)
        return
      end
      meta.requests = meta.requests + 1
      meta.cost = meta.cost + (page_meta.cost or 0)
      meta.remaining = page_meta.remaining or meta.remaining
      local page_pr, missing = pull_request_of(data, variables.owner .. "/" .. variables.name, variables.number)
      local page = page_pr and page_pr[connection.name]
      if type(page) ~= "table" then
        callback(missing or (connection.name .. " page missing from the response"))
        return
      end
      local next_info = type(page.pageInfo) == "table" and page.pageInfo or {}
      if next_info.hasNextPage == true and next_info.endCursor == cursor then
        callback(connection.name .. " pagination did not advance")
        return
      end
      target.nodes = list(target.nodes)
      vim.list_extend(target.nodes, list(page.nodes))
      target.pageInfo = next_info
      next_page()
    end)
  end
  next_page()
end

---Take a pull that came back with errors when only permissions kept fields
---back (a token that may not read checks) and none of what every review needs.
---@param data table
---@param errors fathom.GraphqlError[]
---@return boolean
local function pull_partial_ok(data, errors)
  local pr = type(data.repository) == "table" and data.repository.pullRequest or nil
  if type(pr) ~= "table" or not errors_definite(errors) then
    return false
  end
  for _, connection in ipairs(M.PAGED_CONNECTIONS) do
    if type(pr[connection.name]) ~= "table" then
      return false
    end
  end
  return true
end

---@class fathom.PullMeta
---@field cost integer total query cost
---@field remaining integer|nil rate limit left after the last request
---@field requests integer requests made

---Read a PR from GitHub into the cache shape. One query; one more per page
---of a connection that has more than its first 100.
---@param slug string owner/name
---@param number integer
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, snapshot: table|nil, meta: fathom.PullMeta|nil)
function M.pull(slug, number, opts, callback)
  local owner, name = slug_split(slug)
  if not owner then
    vim.schedule(function()
      callback(string.format("not a GitHub repository: %s", tostring(slug)))
    end)
    return
  end
  if type(number) ~= "number" or number < 1 or number ~= math.floor(number) then
    vim.schedule(function()
      callback("pr number must be a positive integer")
    end)
    return
  end
  local variables = { owner = owner, name = name, number = number }
  local first_opts = vim.tbl_extend("force", opts or {}, { partial_ok = pull_partial_ok })
  M.graphql(M.PULL_QUERY, variables, first_opts, function(err, data, first_meta)
    if err then
      callback(err)
      return
    end
    local pr, missing = pull_request_of(data, slug, number)
    if not pr then
      callback(missing)
      return
    end
    if type(pr.headRefOid) ~= "string" or pr.headRefOid == "" then
      callback("gh api graphql gave a pull request without headRefOid")
      return
    end
    local meta = { cost = first_meta.cost or 0, remaining = first_meta.remaining, requests = 1 }
    local index = 0
    local function next_connection()
      index = index + 1
      local connection = M.PAGED_CONNECTIONS[index]
      if not connection then
        local repository = data.repository
        callback(nil, M.snapshot_from_pull_request(pr, {
          viewer = type(data.viewer) == "table" and data.viewer.login or nil,
          repo_id = type(repository.id) == "string" and repository.id or nil,
        }), meta)
        return
      end
      if type(pr[connection.name]) ~= "table" then
        next_connection()
        return
      end
      connection_pages_fetch(variables, pr, connection, opts, meta, function(page_err)
        if page_err then
          callback(page_err)
          return
        end
        next_connection()
      end)
    end
    next_connection()
  end)
end

-- Submit ----------------------------------------------------------------------
--
-- A review goes to GitHub in at most three requests after a check:
--   0. check: the PR's id, your pending review if any, and the root comment
--      of every thread (to tell which thread a reply is in); with a recorded
--      review id, that review too.
--   1. addPullRequestReview with commitOID, no event, and the line threads;
--      its id is handed to `on_review_id` to be recorded before anything else.
--   2. one aliased request with every file-level thread (subjectType FILE)
--      and every reply, each alias mapped back to its draft.
--   3. submitPullRequestReview with the event and the body.
--
-- GitHub keeps one pending review per user per PR, and fathom never edits or
-- deletes what is already there (rule 3). A pending review that is not
-- fathom's is reported, not touched. fathom's own is the recorded review id,
-- or, when a submit was interrupted after its create was sent but before the
-- id was recorded, a pending review on the commit being submitted with no
-- body and no comment that is not one of the plan's drafts. Before the
-- create is sent (`create_sent`), no pending review is fathom's: a failed
-- check or a foreign review found on one try never lets the next take it
-- over. With fathom's own review, the check
-- compares its comments with the plan and only what is missing is sent:
-- this is how an interrupted submit resumes and how a partial failure is
-- retried. A recorded review that is already submitted is done.

local REVIEW_NODE = [[id state viewerDidAuthor body commit{oid}
      comments(first:100){ nodes{ id body path replyTo{id} } }]]

---The check query; with `with_review` it also reads the review `$review`.
---@param with_review boolean
---@return string
function M.submit_check_query(with_review)
  return string.format(
    [[
query($owner:String!,$name:String!,$number:Int!%s){
  repository(owner:$owner,name:$name){ pullRequest(number:$number){ id
    pending: reviews(first:1, states:[PENDING]){ nodes{ %s } }
    reviewThreads(first:100){ nodes{ id comments(first:1){ nodes{ id } } } }
  } }%s
}
]],
    with_review and ",$review:ID!" or "",
    REVIEW_NODE,
    with_review and ("\n  ours: node(id:$review){ ... on PullRequestReview{ " .. REVIEW_NODE .. " } }") or ""
  )
end

local SIDES = { LEFT = true, RIGHT = true }
local EVENTS = { COMMENT = true, APPROVE = true, REQUEST_CHANGES = true }

---@param text string|nil
---@return string
local function body_normalize(text)
  return vim.trim((text or ""):gsub("\r\n", "\n"))
end

---@class fathom.SubmitMissing
---@field threads fathom.SubmitThread[] line threads not in the review
---@field files fathom.SubmitThread[]
---@field replies fathom.SubmitReply[]

---What of `plan` is not yet in a pending review: each comment there stands
---for at most one draft, matched by path and text (a reply also by the thread
---it is in, when `roots` knows it).
---@param plan fathom.SubmitPlan
---@param review_node table the review as the check query reads it
---@param roots table<string, string> root comment id -> thread id
---@return fathom.SubmitMissing
---@return integer extra comments in the review that match no draft
function M.submit_missing(plan, review_node, roots)
  local comments = type(review_node.comments) == "table" and list(review_node.comments.nodes) or {}
  local used = {}
  local function take(matches)
    for index, comment in ipairs(comments) do
      if not used[index] and matches(comment) then
        used[index] = true
        return true
      end
    end
    return false
  end
  local missing = { threads = {}, files = {}, replies = {} }
  for _, group in ipairs({ "threads", "files" }) do
    for _, thread in ipairs(plan[group]) do
      local found = take(function(comment)
        return comment.replyTo == nil and comment.path == thread.path and body_normalize(comment.body) == body_normalize(thread.body)
      end)
      if not found then
        table.insert(missing[group], thread)
      end
    end
  end
  for _, reply in ipairs(plan.replies) do
    local found = take(function(comment)
      if type(comment.replyTo) ~= "table" or body_normalize(comment.body) ~= body_normalize(reply.body) then
        return false
      end
      local thread_id = roots[comment.replyTo.id]
      return thread_id == nil or thread_id == reply.thread_id
    end)
    if not found then
      table.insert(missing.replies, reply)
    end
  end
  local extra = 0
  for index in ipairs(comments) do
    if not used[index] then
      extra = extra + 1
    end
  end
  return missing, extra
end

---@class fathom.SubmitMutation
---@field query string
---@field variables table<string, string|number>
---@field aliases table<string, { kind: "thread"|"file"|"reply", item: table }>
---@field order string[] aliases in request order

---The line-thread fields of a thread (`line`, `side`, `startLine`,
---`startSide`), with variables for the numbers; sides are checked enums.
---@param thread fathom.SubmitThread
---@param index integer
---@param declare fun(name: string, type: string, value: any)
---@return string[] fields
local function thread_line_fields(thread, index, declare)
  local fields = {}
  local side = SIDES[thread.side] and thread.side or "RIGHT"
  declare("l" .. index, "Int!", thread.line)
  table.insert(fields, "line:$l" .. index)
  table.insert(fields, "side:" .. side)
  if thread.start_line then
    declare("s" .. index, "Int!", thread.start_line)
    table.insert(fields, "startLine:$s" .. index)
    table.insert(fields, "startSide:" .. (SIDES[thread.start_side] and thread.start_side or side))
  end
  return fields
end

---A mutation document from a header, its declarations and its body.
---@param declarations string[]
---@param body string
---@return string
local function mutation_document(declarations, body)
  return "mutation(" .. table.concat(declarations, ",") .. "){\n" .. body .. "}\n"
end

---addPullRequestReview with the line threads and no event: the review stays
---pending until it is submitted.
---@param pr_id string
---@param commit string
---@param threads fathom.SubmitThread[]
---@return string query
---@return table<string, string|number> variables
function M.submit_create_mutation(pr_id, commit, threads)
  local declarations = { "$pr:ID!", "$commit:GitObjectID!" }
  local variables = { pr = pr_id, commit = commit }
  local function declare(name, type_name, value)
    table.insert(declarations, "$" .. name .. ":" .. type_name)
    variables[name] = value
  end
  local drafts = {}
  for index, thread in ipairs(threads) do
    declare("p" .. index, "String!", thread.path)
    declare("b" .. index, "String!", thread.body)
    local fields = { "path:$p" .. index, "body:$b" .. index }
    vim.list_extend(fields, thread_line_fields(thread, index, declare))
    table.insert(drafts, "{" .. table.concat(fields, ", ") .. "}")
  end
  local body = string.format(
    "  addPullRequestReview(input:{pullRequestId:$pr, commitOID:$commit, threads:[%s]}){ pullRequestReview{ id } }\n",
    table.concat(drafts, ", ")
  )
  return mutation_document(declarations, body), variables
end

---One aliased request adding threads (line or FILE) and replies to the
---pending review `review_id`. Alias t<n> is a thread, f<n> a file thread,
---r<n> a reply.
---@param review_id string
---@param missing fathom.SubmitMissing
---@return fathom.SubmitMutation|nil nil when there is nothing to add
function M.submit_adds_mutation(review_id, missing)
  local declarations = { "$review:ID!" }
  local variables = { review = review_id }
  local aliases, order, lines = {}, {}, {}
  local count = 0
  local function declare(name, type_name, value)
    table.insert(declarations, "$" .. name .. ":" .. type_name)
    variables[name] = value
  end
  local function add(prefix, kind, item, field)
    count = count + 1
    local alias = prefix .. count
    aliases[alias] = { kind = kind, item = item }
    table.insert(order, alias)
    table.insert(lines, "  " .. alias .. ": " .. field)
  end
  for _, thread in ipairs(missing.threads) do
    local index = count + 1
    declare("p" .. index, "String!", thread.path)
    declare("b" .. index, "String!", thread.body)
    local fields = { "pullRequestReviewId:$review", "path:$p" .. index, "body:$b" .. index }
    vim.list_extend(fields, thread_line_fields(thread, index, declare))
    add("t", "thread", thread, "addPullRequestReviewThread(input:{" .. table.concat(fields, ", ") .. "}){ thread{ id } }")
  end
  for _, file in ipairs(missing.files) do
    local index = count + 1
    declare("p" .. index, "String!", file.path)
    declare("b" .. index, "String!", file.body)
    add("f", "file", file, string.format(
      "addPullRequestReviewThread(input:{pullRequestReviewId:$review, path:$p%d, body:$b%d, subjectType:FILE}){ thread{ id } }",
      index,
      index
    ))
  end
  for _, reply in ipairs(missing.replies) do
    local index = count + 1
    declare("t" .. index, "ID!", reply.thread_id)
    declare("b" .. index, "String!", reply.body)
    add("r", "reply", reply, string.format(
      "addPullRequestReviewThreadReply(input:{pullRequestReviewId:$review, pullRequestReviewThreadId:$t%d, body:$b%d}){ comment{ id } }",
      index,
      index
    ))
  end
  if count == 0 then
    return nil
  end
  return { query = mutation_document(declarations, table.concat(lines, "\n") .. "\n"), variables = variables, aliases = aliases, order = order }
end

---submitPullRequestReview: the event and the body, sent last.
---@param review_id string
---@param event string
---@param body string
---@return string query
---@return table<string, string> variables
function M.submit_finish_mutation(review_id, event, body)
  local query = string.format(
    [[
mutation($review:ID!,$body:String!){
  submitPullRequestReview(input:{pullRequestReviewId:$review, event:%s, body:$body}){ pullRequestReview{ id state } }
}
]],
    EVENTS[event] and event or "COMMENT"
  )
  return query, { review = review_id, body = body or "" }
end

---@class fathom.SubmitRequest
---@field slug string owner/name
---@field number integer
---@field plan fathom.SubmitPlan
---@field review_id string|nil fathom's pending review, as recorded
---@field create_sent boolean|nil an earlier try recorded sending the create (see on_create_sent); only then may an unrecorded pending review be fathom's
---@field on_create_sent (fun(): boolean|nil, string|nil)|nil runs just before the create is sent; record it here, and return nil and a reason to stop without sending
---@field on_review_id fun(review_id: string)|nil runs as soon as fathom's pending review is known, before any further request; record it here

---@class fathom.SubmitFailure
---@field create_refused boolean|nil GitHub answered the create and refused it: no review was made, so the "create sent" mark can be cleared
---@field refused table<string, string>|nil drafts GitHub answered and refused, by draft id (plan key), with its reason

---@class fathom.SubmitResult
---@field review_id string
---@field already boolean the review was submitted before this call (an interrupted submit that landed)
---@field requests integer requests made, the check included

---What a draft is, for an error message.
---@param entry { kind: string, item: table }
---@return string
local function entry_describe(entry)
  local item = entry.item
  if entry.kind == "reply" then
    return "reply to " .. tostring(item.thread_id)
  end
  if item.line then
    return string.format("%s:%d", item.path, item.line)
  end
  return tostring(item.path)
end

---@param data any
---@param field string
---@return string|nil
local function review_id_of(data, field)
  local payload = type(data) == "table" and data[field] or nil
  local review = type(payload) == "table" and payload.pullRequestReview or nil
  return type(review) == "table" and type(review.id) == "string" and review.id ~= "" and review.id or nil
end

---Submit a review (see the section comment). `callback(nil, result)` once it
---is submitted, or was already; an error naming what failed otherwise, with
---a `failure` saying what GitHub definitely refused when it did. A failure
---after the pending review exists leaves it on GitHub, recorded through
---`on_review_id`; calling again with that id resumes it.
---@param request fathom.SubmitRequest
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, result: fathom.SubmitResult|nil, failure: fathom.SubmitFailure|nil)
function M.submit(request, opts, callback)
  local function fail_soon(message)
    vim.schedule(function()
      callback(message)
    end)
  end
  if type(request) ~= "table" then
    return fail_soon("submit needs a request")
  end
  local owner, name = slug_split(request.slug)
  if not owner then
    return fail_soon(string.format("not a GitHub repository: %s", tostring(request.slug)))
  end
  local number = request.number
  if type(number) ~= "number" or number < 1 or number ~= math.floor(number) then
    return fail_soon("pr number must be a positive integer")
  end
  local plan = request.plan
  if type(plan) ~= "table" or type(plan.commit) ~= "string" or plan.commit == "" then
    return fail_soon("submit needs a plan with a commit")
  end
  if not EVENTS[plan.event] then
    return fail_soon("unknown review event: " .. tostring(plan.event))
  end
  plan.threads, plan.files, plan.replies = plan.threads or {}, plan.files or {}, plan.replies or {}

  local requests = 0
  local recorded = request.review_id
  local create_sent = request.create_sent == true

  local function record(review_id)
    if review_id == recorded then
      return
    end
    recorded = review_id
    if request.on_review_id then
      request.on_review_id(review_id)
    end
  end

  local function finish(review_id)
    local query, variables = M.submit_finish_mutation(review_id, plan.event, plan.body)
    requests = requests + 1
    M.graphql_partial(query, variables, opts, function(err, data, field_errors)
      if err then
        callback("could not submit the review: " .. err)
        return
      end
      if not review_id_of(data, "submitPullRequestReview") then
        callback("GitHub did not submit the review: " .. (field_errors.submitPullRequestReview or "no answer"))
        return
      end
      callback(nil, { review_id = review_id, already = false, requests = requests })
    end)
  end

  local function adds(review_id, missing)
    local mutation = M.submit_adds_mutation(review_id, missing)
    if not mutation then
      finish(review_id)
      return
    end
    requests = requests + 1
    M.graphql_partial(mutation.query, mutation.variables, opts, function(err, data, field_errors)
      if err then
        callback("could not add the comments: " .. err)
        return
      end
      local failed = {}
      local refused = {}
      for _, alias in ipairs(mutation.order) do
        local payload = data[alias]
        local ok = type(payload) == "table" and (type(payload.thread) == "table" or type(payload.comment) == "table")
        if not ok then
          local entry = mutation.aliases[alias]
          table.insert(failed, string.format("%s (%s)", entry_describe(entry), field_errors[alias] or "no answer"))
          if field_errors[alias] and type(entry.item.key) == "string" then
            refused[entry.item.key] = field_errors[alias]
          end
        end
      end
      if #failed > 0 then
        callback(
          string.format("%d of %d comments did not post: %s; Enter retries only those", #failed, #mutation.order, table.concat(failed, "; ")),
          nil,
          next(refused) and { refused = refused } or nil
        )
        return
      end
      finish(review_id)
    end)
  end

  local check

  local function create(pr_id)
    if request.on_create_sent then
      local marked, mark_err = request.on_create_sent()
      if not marked then
        callback("could not record the submit: " .. tostring(mark_err))
        return
      end
    end
    create_sent = true
    local query, variables = M.submit_create_mutation(pr_id, plan.commit, plan.threads)
    requests = requests + 1
    M.graphql_partial(query, variables, opts, function(err, data, field_errors, errors)
      -- GitHub answered and made no review (e.g. one pending review per PR):
      -- a definite refusal, so no pending review can be from this create.
      -- A process that failed may still have reached GitHub: not definite.
      if err then
        callback("could not create the review: " .. err, nil, #errors > 0 and { create_refused = true } or nil)
        return
      end
      local review_id = review_id_of(data, "addPullRequestReview")
      if not review_id then
        local refusal = field_errors.addPullRequestReview
        callback("GitHub did not create the review: " .. (refusal or "no answer"), nil, refusal and { create_refused = true } or nil)
        return
      end
      record(review_id)
      if next(field_errors) then
        -- Created, but not cleanly: read it back and send only what is missing.
        check()
        return
      end
      adds(review_id, { threads = {}, files = plan.files, replies = plan.replies })
    end)
  end

  check = function()
    local variables = { owner = owner, name = name, number = number }
    if recorded then
      variables.review = recorded
    end
    requests = requests + 1
    M.graphql_partial(M.submit_check_query(recorded ~= nil), variables, opts, function(err, data, field_errors)
      if err then
        callback("could not check GitHub before submitting: " .. err)
        return
      end
      local repository = type(data.repository) == "table" and data.repository or nil
      local pr = repository and repository.pullRequest
      if type(pr) ~= "table" or type(pr.id) ~= "string" then
        callback(field_errors.repository or string.format("no pull request #%d in %s", number, request.slug))
        return
      end
      local roots = {}
      for _, thread in ipairs(type(pr.reviewThreads) == "table" and list(pr.reviewThreads.nodes) or {}) do
        local first = type(thread.comments) == "table" and list(thread.comments.nodes)[1] or nil
        if type(first) == "table" and type(first.id) == "string" then
          roots[first.id] = thread.id
        end
      end
      local ours = type(data.ours) == "table" and data.ours or nil
      if ours and ours.viewerDidAuthor ~= false and ours.state ~= nil and ours.state ~= "PENDING" then
        callback(nil, { review_id = ours.id, already = true, requests = requests })
        return
      end
      local pending = type(pr.pending) == "table" and list(pr.pending.nodes)[1] or nil
      if type(pending) == "table" and pending.viewerDidAuthor == false then
        pending = nil
      end
      local existing, missing = nil, nil
      if ours and ours.state == "PENDING" then
        existing = ours
        missing = M.submit_missing(plan, existing, roots)
      elseif type(pending) == "table" then
        local extra
        missing, extra = M.submit_missing(plan, pending, roots)
        local adoptable = create_sent
          and not recorded
          and oid(pending.commit) == plan.commit
          and body_normalize(type(pending.body) == "string" and pending.body or "") == ""
          and extra == 0
        if not adoptable then
          local comments = type(pending.comments) == "table" and #list(pending.comments.nodes) or 0
          callback(string.format(
            "you already have a pending review on #%d (%d comment%s) that fathom did not start; GitHub allows one, so submit or discard it on GitHub, then retry",
            number,
            comments,
            comments == 1 and "" or "s"
          ))
          return
        end
        existing = pending
      end
      if not existing then
        create(pr.id)
        return
      end
      record(existing.id)
      adds(existing.id, missing)
    end)
  end

  check()
end

-- PR comments and issues ------------------------------------------------------
--
-- Posted at once, one request each (an issue needs the repository's id; one
-- more request when the caller does not have it). Creating only (rule 3).

M.COMMENT_MUTATION = [[
mutation($subject:ID!,$body:String!){
  addComment(input:{subjectId:$subject, body:$body}){ commentEdge{ node{ id body createdAt author{login} url } } }
}
]]

M.ISSUE_MUTATION = [[
mutation($repo:ID!,$title:String!,$body:String!){
  createIssue(input:{repositoryId:$repo, title:$title, body:$body}){ issue{ id number url } }
}
]]

M.REPOSITORY_ID_QUERY = [[
query($owner:String!,$name:String!){ repository(owner:$owner,name:$name){ id } }
]]

---@param value any
---@return boolean
local function nonempty(value)
  return type(value) == "string" and vim.trim(value) ~= ""
end

---@class fathom.PostedComment
---@field kind "comment"
---@field id string
---@field body string
---@field created_at string
---@field author string
---@field url string

---Post a comment on a PR (or an issue): addComment with the PR's node id.
---`callback(nil, comment)` in the cache's timeline shape; an error otherwise.
---@param subject_id string the PR's node id (the cache's `id`)
---@param body string
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, comment: fathom.PostedComment|nil)
function M.comment_post(subject_id, body, opts, callback)
  if not nonempty(subject_id) then
    vim.schedule(function()
      callback("the PR's id is not known yet; R reads it from GitHub")
    end)
    return
  end
  if not nonempty(body) then
    vim.schedule(function()
      callback("a comment needs text")
    end)
    return
  end
  M.graphql(M.COMMENT_MUTATION, { subject = subject_id, body = body }, opts, function(err, data)
    if err then
      callback(err)
      return
    end
    local payload = type(data.addComment) == "table" and data.addComment or {}
    local edge = type(payload.commentEdge) == "table" and payload.commentEdge or {}
    local node = type(edge.node) == "table" and edge.node or nil
    if not node or not nonempty(node.id) then
      callback("GitHub did not return the comment")
      return
    end
    local comment = issue_comment_map(node)
    comment.url = text(node.url)
    callback(nil, comment)
  end)
end

---@class fathom.IssueRequest
---@field slug string owner/name
---@field repository_id string|nil the repository's node id; looked up when nil
---@field title string
---@field body string

---@class fathom.CreatedIssue
---@field id string
---@field number integer
---@field url string

---Create an issue in a repository. `callback(nil, issue)`; an error otherwise.
---@param request fathom.IssueRequest
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, issue: fathom.CreatedIssue|nil)
function M.issue_create(request, opts, callback)
  local function fail_soon(message)
    vim.schedule(function()
      callback(message)
    end)
  end
  if type(request) ~= "table" then
    return fail_soon("issue_create needs a request")
  end
  local owner, name = slug_split(request.slug)
  if not owner then
    return fail_soon(string.format("not a GitHub repository: %s", tostring(request.slug)))
  end
  if not nonempty(request.title) then
    return fail_soon("an issue needs a title")
  end
  if type(request.body) ~= "string" then
    return fail_soon("an issue body must be text")
  end

  local function create(repository_id)
    local variables = { repo = repository_id, title = request.title, body = request.body }
    M.graphql(M.ISSUE_MUTATION, variables, opts, function(err, data)
      if err then
        callback(err)
        return
      end
      local payload = type(data.createIssue) == "table" and data.createIssue or {}
      local issue = type(payload.issue) == "table" and payload.issue or nil
      local number = issue and tonumber(issue.number)
      if not issue or not number then
        callback("GitHub did not return the issue")
        return
      end
      callback(nil, { id = text(issue.id), number = number, url = text(issue.url) })
    end)
  end

  if nonempty(request.repository_id) then
    create(request.repository_id)
    return
  end
  M.graphql(M.REPOSITORY_ID_QUERY, { owner = owner, name = name }, opts, function(err, data)
    if err then
      callback(err)
      return
    end
    local repository = type(data.repository) == "table" and data.repository or nil
    if not repository or not nonempty(repository.id) then
      callback("no repository " .. request.slug .. " on GitHub")
      return
    end
    create(repository.id)
  end)
end

return M
