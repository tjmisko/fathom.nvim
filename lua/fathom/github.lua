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
    id title body headRefOid baseRefOid headRefName baseRefName isCrossRepository headRepository{nameWithOwner} state author{login}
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
---@field host string|nil the GitHub server; nil for github.com
---@field timeout integer|nil ms per request
---@field partial_ok (fun(data: table, errors: fathom.GraphqlError[]): boolean)|nil M.graphql: take data that came back with errors

---@class fathom.GraphqlMeta
---@field cost integer|nil
---@field remaining integer|nil

---Argv for `gh api graphql`: strings as -f (raw), numbers and booleans as -F
---(typed), so a repo named "123" stays a string.
---@param query string
---@param variables table<string, string|number|boolean>
---@param host string|nil the GitHub server; nil leaves it to gh
---@return string[]
function M.graphql_command(query, variables, host)
  local cmd = { "gh", "api", "graphql" }
  if host then
    vim.list_extend(cmd, { "--hostname", host })
  end
  vim.list_extend(cmd, { "-f", "query=" .. query })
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
  local cmd = M.graphql_command(query, variables, opts and opts.host)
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

---@param value any
---@return boolean|nil
local function boolean(value)
  if type(value) ~= "boolean" then
    return nil
  end
  return value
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
    -- Whether the head branch is a fork's, and whose; nil when not said.
    is_cross_repository = boolean(pr.isCrossRepository),
    head_repo = type(pr.headRepository) == "table" and text(pr.headRepository.nameWithOwner) or nil,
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

---A repository's parts: "owner/name", or "host:owner/name" on a server other
---than github.com.
---@param slug string
---@return string|nil owner
---@return string|nil name
---@return string|nil host nil for github.com
local function slug_split(slug)
  if type(slug) ~= "string" then
    return nil
  end
  local host, rest = slug:match("^([^/:]+):(.+)$")
  local owner, name = (rest or slug):match("^([^/]+)/([^/]+)$")
  return owner, name, owner and host or nil
end

---@param slug string
---@return string|nil host nil for github.com
function M.slug_host(slug)
  return (select(3, slug_split(slug)))
end

---The repository's page.
---@param slug string
---@return string
function M.slug_url(slug)
  local owner, name, host = slug_split(slug)
  return string.format("https://%s/%s", host or "github.com", owner and (owner .. "/" .. name) or slug)
end

---The repository as gh's -R takes it.
---@param slug string
---@return string
function M.slug_gh(slug)
  local owner, name, host = slug_split(slug)
  return host and string.format("%s/%s/%s", host, owner, name) or slug
end

---`opts` for requests to the server `host`.
---@param opts fathom.GithubOpts|nil
---@param host string|nil
---@return fathom.GithubOpts
local function opts_for(opts, host)
  return vim.tbl_extend("force", opts or {}, { host = host })
end

---Fetch the remaining pages of one connection into `pr[connection]`, one
---request at a time.
---@param variables table
---@param pr table the pull request, or whatever `connection.holder` reads
---@param connection { name: string, query: string, holder: (fun(data: table): table|nil)|nil }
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
      local page_pr, missing
      if connection.holder then
        page_pr = connection.holder(data)
      else
        page_pr, missing = pull_request_of(data, variables.owner .. "/" .. variables.name, variables.number)
      end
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
---@param slug string owner/name, or host:owner/name off github.com
---@param number integer
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, snapshot: table|nil, meta: fathom.PullMeta|nil)
function M.pull(slug, number, opts, callback)
  local owner, name, host = slug_split(slug)
  opts = opts_for(opts, host)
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
--      When GitHub refuses it over a line, it is made without threads and
--      they go with the next request, which names each one refused.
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
-- retried. When a create was sent and its id never recorded, your submitted
-- reviews are read too: you may have submitted fathom's in the browser.
-- A review that is already submitted takes no more comments: it is done when
-- it holds the whole plan, and an error says what it lacks when it does not.
--
-- A review is created only on proof that there is none: every part of the
-- check was read, and a recorded review is gone only when GitHub says
-- NOT_FOUND for it.

local REVIEW_COMMENT_NODE = "id body path line originalLine subjectType replyTo{id}"
local REVIEW_NODE = "id state viewerDidAuthor createdAt body commit{oid} comments(first:100){ pageInfo{hasNextPage endCursor} nodes{ "
  .. REVIEW_COMMENT_NODE
  .. " } }"
local THREAD_ROOT_NODE = "id diffSide comments(first:1){ nodes{ id } }"

local THREAD_ROOTS = { name = "reviewThreads", query = page_query("reviewThreads", THREAD_ROOT_NODE) }
local REVIEWS = { name = "reviews", query = page_query("reviews", REVIEW_NODE) }
local REVIEW_COMMENTS = {
  name = "comments",
  query = [[
query($review:ID!,$after:String!){
  node(id:$review){ ... on PullRequestReview{ comments(first:100, after:$after){ pageInfo{hasNextPage endCursor} nodes{ ]]
    .. REVIEW_COMMENT_NODE
    .. [[ } } } }
}
]],
  holder = function(data)
    return type(data.node) == "table" and data.node or nil
  end,
}

---The check query; with `with_review` it also reads the review `$review`,
---with `with_submitted` the reviews already submitted on the PR.
---@param with_review boolean
---@param with_submitted boolean|nil
---@return string
function M.submit_check_query(with_review, with_submitted)
  return string.format(
    [[
query($owner:String!,$name:String!,$number:Int!%s){
  repository(owner:$owner,name:$name){ pullRequest(number:$number){ id
    pending: reviews(first:1, states:[PENDING]){ nodes{ %s } }%s
    reviewThreads(first:100){ pageInfo{hasNextPage endCursor} nodes{ %s } }
  } }%s
}
]],
    with_review and ",$review:ID!" or "",
    REVIEW_NODE,
    with_submitted
        and ("\n    reviews(first:100, states:[APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED]){ pageInfo{hasNextPage endCursor} nodes{ " .. REVIEW_NODE .. " } }")
      or "",
    THREAD_ROOT_NODE,
    with_review and ("\n  ours: node(id:$review){ ... on PullRequestReview{ " .. REVIEW_NODE .. " } }") or ""
  )
end

local SIDES = { LEFT = true, RIGHT = true }
local EVENTS = { COMMENT = true, APPROVE = true, REQUEST_CHANGES = true }
local EVENT_STATES = { COMMENT = "COMMENTED", APPROVE = "APPROVED", REQUEST_CHANGES = "CHANGES_REQUESTED" }

---@param text string|nil
---@return string
local function body_normalize(text)
  return vim.trim((text or ""):gsub("\r\n", "\n"))
end

---@class fathom.SubmitMissing
---@field threads fathom.SubmitThread[] line threads not in the review
---@field files fathom.SubmitThread[]
---@field replies fathom.SubmitReply[]

---Is `comment` where the draft `item` goes: its line and side, or its file?
---@param comment table
---@param item fathom.SubmitThread
---@param side string|nil the side of the comment's thread, when known
---@return boolean
local function comment_in_place(comment, item, side)
  if not item.line then
    return comment.subjectType == "FILE" or (comment.subjectType == nil and comment.originalLine == nil and comment.line == nil)
  end
  if comment.subjectType == "FILE" or (side and item.side and side ~= item.side) then
    return false
  end
  return (comment.originalLine or comment.line) == item.line
end

---What of `plan` is not yet in a review: each comment there stands for at
---most one draft, matched by path, text and place (a reply by its thread);
---then, for comments left over, by path and text alone, so a comment GitHub
---puts elsewhere is not sent again.
---@param plan fathom.SubmitPlan
---@param review_node table the review as the check query reads it
---@param roots table<string, string> root comment id -> thread id
---@param sides table<string, string>|nil root comment id -> side of its thread
---@return fathom.SubmitMissing
---@return integer extra comments in the review that match no draft
---@return integer in_place line threads found where the plan puts them
function M.submit_missing(plan, review_node, roots, sides)
  local comments = type(review_node.comments) == "table" and list(review_node.comments.nodes) or {}
  local used, found = {}, {}
  local function take(item, matches)
    if found[item] then
      return
    end
    for index, comment in ipairs(comments) do
      if not used[index] and body_normalize(comment.body) == body_normalize(item.body) and matches(comment) then
        used[index], found[item] = true, true
        return
      end
    end
  end
  local in_place = 0
  for _, by_place in ipairs({ true, false }) do
    for _, group in ipairs({ "threads", "files" }) do
      for _, thread in ipairs(plan[group]) do
        take(thread, function(comment)
          return comment.replyTo == nil
            and comment.path == thread.path
            and (not by_place or comment_in_place(comment, thread, sides and sides[comment.id]))
        end)
        if by_place and group == "threads" and found[thread] then
          in_place = in_place + 1
        end
      end
    end
    for _, reply in ipairs(plan.replies) do
      take(reply, function(comment)
        if type(comment.replyTo) ~= "table" then
          return false
        end
        local thread_id = roots[comment.replyTo.id]
        return thread_id == reply.thread_id or (not by_place and thread_id == nil)
      end)
    end
  end
  local missing = {}
  for _, group in ipairs({ "threads", "files", "replies" }) do
    missing[group] = vim.tbl_filter(function(item)
      return not found[item]
    end, plan[group])
  end
  return missing, #comments - vim.tbl_count(used), in_place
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
---@field slug string owner/name, or host:owner/name off github.com
---@field number integer
---@field plan fathom.SubmitPlan
---@field review_id string|nil fathom's pending review, as recorded
---@field create_sent boolean|nil an earlier try recorded sending the create (see on_create_sent); only then may an unrecorded pending review be fathom's
---@field on_create_sent (fun(): boolean|nil, string|nil)|nil runs just before the create is sent; record it here, and return nil and a reason to stop without sending
---@field since integer|nil when this submit began, epoch seconds
---@field on_review_gone fun()|nil runs when GitHub says the recorded review is gone, before another create; forget its id and the "create sent" mark
---@field on_review_id fun(review_id: string)|nil runs as soon as fathom's pending review is known, before any further request; record it here

---@class fathom.SubmitFailure
---@field create_refused boolean|nil GitHub definitely refused the create (errors_definite): no review was made, so the "create sent" mark can be cleared
---@field refused table<string, string>|nil drafts GitHub definitely refused, by draft id (plan key), with its reason

---@field in_flight boolean|nil another submit of this PR is running; this one did nothing, so leave the record as it is
---@field submitted { review_id: string, lacks: string }|nil the review is already submitted, and lacks part of the plan; nothing more can be added to it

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

---What a submitted review lacks of the plan, for a message; nil when it is
---all there.
---@param plan fathom.SubmitPlan
---@param review_node table
---@param missing fathom.SubmitMissing
---@return string|nil
local function submitted_lacks(plan, review_node, missing)
  local places = {}
  for kind, group in pairs({ thread = missing.threads, file = missing.files, reply = missing.replies }) do
    for _, item in ipairs(group) do
      table.insert(places, entry_describe({ kind = kind, item = item }))
    end
  end
  table.sort(places)
  local lacks = {}
  if #places > 0 then
    table.insert(lacks, string.format("%d comment%s not in it (%s)", #places, #places == 1 and " is" or "s are", table.concat(places, ", ")))
  end
  if review_node.state ~= EVENT_STATES[plan.event] then
    local function words(name)
      return (name:lower():gsub("_", " "))
    end
    table.insert(lacks, string.format("it is %s, not %s", words(text(review_node.state)), words(EVENT_STATES[plan.event])))
  end
  if body_normalize(text(review_node.body)) ~= body_normalize(plan.body) then
    table.insert(lacks, "its body is not the one here")
  end
  return #lacks > 0 and table.concat(lacks, "; ") or nil
end

-- How far this machine's clock may be ahead of GitHub's.
local CLOCK_SLACK_S = 300

---@param data any
---@param field string
---@return string|nil
local function review_id_of(data, field)
  local payload = type(data) == "table" and data[field] or nil
  local review = type(payload) == "table" and payload.pullRequestReview or nil
  return type(review) == "table" and type(review.id) == "string" and review.id ~= "" and review.id or nil
end

-- How long gh may take for each request that writes. GitHub gives up on a
-- query after about 10 seconds, so by then the outcome is settled there.
M.WRITE_TIMEOUT_MS = 30000

---@type table<string, boolean> PRs being submitted from this Neovim
local submits_running = {}

---@param slug string
---@param number integer
---@return string
local function submit_key(slug, number)
  return string.format("%s#%d", slug:lower(), number)
end

---Is a submit of this PR running in this Neovim?
---@param slug string
---@param number integer
---@return boolean
function M.submit_running(slug, number)
  return submits_running[submit_key(slug, number)] == true
end

---Submit a review (see the section comment). `callback(nil, result)` once it
---is submitted, or was already; an error naming what failed otherwise, with
---a `failure` saying what GitHub definitely refused when it did. A failure
---after the pending review exists leaves it on GitHub, recorded through
---`on_review_id`; calling again with that id resumes it. One submit runs per
---PR. A request that gives no answer in time is one whose outcome is unknown.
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
  local owner, name, host = slug_split(request.slug)
  opts = opts_for(opts, host)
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
  if has_nul(plan) then
    return fail_soon(NUL_ERROR)
  end
  if M.submit_running(request.slug, number) then
    vim.schedule(function()
      callback(string.format("a submit of #%d is already running; wait for it to finish", number), nil, { in_flight = true })
    end)
    return
  end
  local key = submit_key(request.slug, number)
  submits_running[key] = true
  local answer = callback
  callback = function(...)
    submits_running[key] = nil
    answer(...)
  end
  opts = vim.tbl_extend("keep", opts or {}, { timeout = M.WRITE_TIMEOUT_MS })

  local meta = { cost = 0, requests = 0 }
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
    meta.requests = meta.requests + 1
    M.graphql_partial(query, variables, opts, function(err, data, field_errors)
      if err then
        callback("could not submit the review: " .. err)
        return
      end
      if not review_id_of(data, "submitPullRequestReview") then
        callback("GitHub did not submit the review: " .. (field_errors.submitPullRequestReview or "no answer"))
        return
      end
      callback(nil, { review_id = review_id, already = false, requests = meta.requests })
    end)
  end

  local function adds(review_id, missing)
    local mutation = M.submit_adds_mutation(review_id, missing)
    if not mutation then
      finish(review_id)
      return
    end
    meta.requests = meta.requests + 1
    M.graphql_partial(mutation.query, mutation.variables, opts, function(err, data, field_errors, errors)
      if err then
        callback("could not add the comments: " .. err)
        return
      end
      local alias_errors = {}
      for _, e in ipairs(errors) do
        local alias = e.path[1]
        if alias then
          alias_errors[alias] = alias_errors[alias] or {}
          table.insert(alias_errors[alias], e)
        end
      end
      local failed = {}
      local refused = {}
      for _, alias in ipairs(mutation.order) do
        local payload = data[alias]
        local ok = type(payload) == "table" and (type(payload.thread) == "table" or type(payload.comment) == "table")
        if not ok then
          local entry = mutation.aliases[alias]
          local reason = field_errors[alias]
          local definite = errors_definite(alias_errors[alias] or {})
          if not reason and type(payload) == "table" then
            -- It ran and made nothing: how GitHub answers for a line that is
            -- not in its diff.
            reason, definite = "GitHub did not place it", true
          end
          table.insert(failed, string.format("%s (%s)", entry_describe(entry), reason or "no answer"))
          if definite and type(entry.item.key) == "string" then
            refused[entry.item.key] = reason
          end
        end
      end
      if #failed > 0 then
        callback(
          string.format("%d of %d comments did not post: %s; <leader>Enter retries only those", #failed, #mutation.order, table.concat(failed, "; ")),
          nil,
          next(refused) and { refused = refused } or nil
        )
        return
      end
      finish(review_id)
    end)
  end

  local check

  -- A create may have landed that no answer told about.
  local create_unknown = create_sent and not recorded

  ---Create the pending review with `threads`: the plan's line threads, or
  ---none, to add them one by one, after GitHub refused the review over one.
  local function create(pr_id, threads)
    if request.on_create_sent then
      local marked, mark_err = request.on_create_sent()
      if not marked then
        callback("could not record the submit: " .. tostring(mark_err))
        return
      end
    end
    create_sent = true
    local query, variables = M.submit_create_mutation(pr_id, plan.commit, threads)
    meta.requests = meta.requests + 1
    M.graphql_partial(query, variables, opts, function(err, data, field_errors, errors)
      local review_id = review_id_of(data, "addPullRequestReview")
      if review_id then
        record(review_id)
        if #errors > 0 then
          -- Created, but not cleanly: read it back and send only what is missing.
          check()
          return
        end
        adds(review_id, { threads = #threads == 0 and plan.threads or {}, files = plan.files, replies = plan.replies })
        return
      end
      local reason = err or ("GitHub did not create the review: " .. (field_errors.addPullRequestReview or "no answer"))
      local message = err and ("could not create the review: " .. err) or reason
      if not errors_definite(errors) then
        -- It may have been made all the same: the mark stays, and the next
        -- try looks for it.
        callback(message)
        return
      end
      local pending_exists = reason:lower():find("pending review", 1, true) ~= nil
      if #threads > 0 and errors[1].type == "UNPROCESSABLE" and not pending_exists then
        create(pr_id, {})
        return
      end
      -- A pending review in the way may be from the create nobody answered.
      local refused = not (pending_exists and create_unknown)
      callback(message, nil, refused and { create_refused = true } or nil)
    end)
  end

  local function check_failed(reason)
    callback("could not check GitHub before submitting: " .. reason)
  end

  ---Read the rest of a review's comments and of the PR's threads, then
  ---compare the review with the plan.
  local function compare(pr, review, done)
    if type(review.comments) ~= "table" or type(pr.reviewThreads) ~= "table" then
      check_failed("the review's comments are missing from the answer")
      return
    end
    connection_pages_fetch({ review = review.id }, review, REVIEW_COMMENTS, opts, meta, function(comments_err)
      if comments_err then
        check_failed(comments_err)
        return
      end
      connection_pages_fetch({ owner = owner, name = name, number = number }, pr, THREAD_ROOTS, opts, meta, function(threads_err)
        if threads_err then
          check_failed(threads_err)
          return
        end
        local roots, sides = {}, {}
        for _, thread in ipairs(list(pr.reviewThreads.nodes)) do
          local first = type(thread.comments) == "table" and list(thread.comments.nodes)[1] or nil
          if type(first) == "table" and type(first.id) == "string" then
            roots[first.id], sides[first.id] = thread.id, thread.diffSide
          end
        end
        done(M.submit_missing(plan, review, roots, sides))
      end)
    end)
  end

  ---Fathom's review is submitted already: done, or an error saying what of
  ---the plan it lacks.
  local function submitted(pr, review)
    record(review.id)
    compare(pr, review, function(missing)
      local lacks = submitted_lacks(plan, review, missing)
      if lacks then
        callback("the review is already submitted on GitHub, but " .. lacks, nil, { submitted = { review_id = review.id, lacks = lacks } })
        return
      end
      callback(nil, { review_id = review.id, already = true, requests = meta.requests })
    end)
  end

  ---The submitted review that came from a create whose answer was lost: yours,
  ---on this commit, with one of the plan's comments in place; or, for a plan
  ---without line comments, one with no comments made since this submit began.
  local function submitted_find(pr, done)
    if type(pr.reviews) ~= "table" then
      check_failed("your reviews are missing from the answer")
      return
    end
    connection_pages_fetch({ owner = owner, name = name, number = number }, pr, REVIEWS, opts, meta, function(err)
      if err then
        check_failed(err)
        return
      end
      local since = os.date("!%Y-%m-%dT%H:%M:%SZ", (request.since or 0) - CLOCK_SLACK_S)
      for _, review in ipairs(list(pr.reviews.nodes)) do
        if review.viewerDidAuthor == true and review.state ~= "PENDING" and oid(review.commit) == plan.commit then
          local _, _, in_place = M.submit_missing(plan, review, {})
          local empty = type(review.comments) == "table" and #list(review.comments.nodes) == 0
          if in_place > 0 or (#plan.threads == 0 and empty and text(review.createdAt) >= since) then
            done(review)
            return
          end
        end
      end
      done(nil)
    end)
  end

  local function pending_foreign(pending)
    local comments = type(pending.comments) == "table" and #list(pending.comments.nodes) or 0
    callback(string.format(
      "you already have a pending review on #%d (%d comment%s) that fathom did not start; GitHub allows one, so submit or discard it on GitHub, then retry",
      number,
      comments,
      comments == 1 and "" or "s"
    ))
  end

  local function resume(review, missing)
    record(review.id)
    adds(review.id, missing)
  end

  ---No recorded review: take over the pending one when it is from a create
  ---whose answer was lost, else make a new one.
  local function unrecorded(pr)
    local pending = list(pr.pending.nodes)[1]
    if pending and pending.viewerDidAuthor == false then
      pending = nil
    end
    if not create_sent then
      if pending then
        pending_foreign(pending)
        return
      end
      create(pr.id, plan.threads)
      return
    end
    local function submitted_or_create()
      submitted_find(pr, function(review)
        if review then
          submitted(pr, review)
          return
        end
        if pending then
          pending_foreign(pending)
          return
        end
        create(pr.id, plan.threads)
      end)
    end
    if not pending or oid(pending.commit) ~= plan.commit or body_normalize(text(pending.body)) ~= "" then
      submitted_or_create()
      return
    end
    compare(pr, pending, function(missing, extra)
      if extra > 0 then
        submitted_or_create()
        return
      end
      resume(pending, missing)
    end)
  end

  check = function()
    local variables = { owner = owner, name = name, number = number, review = recorded }
    local query = M.submit_check_query(recorded ~= nil, create_sent and not recorded)
    meta.requests = meta.requests + 1
    M.graphql_partial(query, variables, opts, function(err, data, _, errors)
      if err then
        check_failed(err)
        return
      end
      local gone = false
      for _, e in ipairs(errors) do
        if recorded and e.type == "NOT_FOUND" and #e.path == 1 and e.path[1] == "ours" then
          gone = true
        else
          check_failed(e.message)
          return
        end
      end
      local pr, missing_err = pull_request_of(data, request.slug, number)
      if not pr then
        callback(missing_err)
        return
      end
      if type(pr.id) ~= "string" or type(pr.pending) ~= "table" then
        check_failed("the pull request is incomplete in the answer")
        return
      end
      if not recorded then
        unrecorded(pr)
        return
      end
      if gone then
        -- You discarded it on GitHub. What a later create leaves is told
        -- from this one by forgetting this one's marks.
        recorded, create_sent = nil, false
        if request.on_review_gone then
          request.on_review_gone()
        end
        unrecorded(pr)
        return
      end
      local ours = type(data.ours) == "table" and data.ours or {}
      if type(ours.id) ~= "string" or type(ours.state) ~= "string" then
        check_failed("GitHub did not say what became of the review this submit started")
        return
      end
      if ours.state ~= "PENDING" then
        submitted(pr, ours)
        return
      end
      compare(pr, ours, function(missing)
        resume(ours, missing)
      end)
    end)
  end

  check()
end

-- PR comments and issues ------------------------------------------------------
--
-- Posted at once, one request each (an issue needs the repository's id; one
-- more request when the caller does not have it). Creating only (rule 3).
-- When the answer to a post is lost it may be on GitHub all the same, so
-- posting the same text there again first looks for it.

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

M.COMMENTS_RECENT_QUERY = [[
query($id:ID!){ node(id:$id){
  ... on PullRequest{ comments(last:50){ nodes{ id body createdAt author{login} url viewerDidAuthor } } }
  ... on Issue{ comments(last:50){ nodes{ id body createdAt author{login} url viewerDidAuthor } } } } }
]]

M.ISSUES_RECENT_QUERY = [[
query($id:ID!){ node(id:$id){ ... on Repository{
  issues(first:50, orderBy:{field:CREATED_AT, direction:DESC}){ nodes{ id number url title body createdAt viewerDidAuthor } } } } }
]]

---@type table<string, integer> when a post whose outcome is unknown was first sent, by what it says and where
local posts_unknown = {}

---@class fathom.Post
---@field subject string node id of what it is posted on
---@field title string|nil an issue's title
---@field body string
---@field mutation string
---@field variables table<string, string>
---@field node_of fun(data: table): table|nil the node GitHub made
---@field recent { query: string, connection: string } where the newest ones are listed

---Send a post at most once. `callback(nil, node)`; `callback(nil, nil)` when
---GitHub answered without saying what it made; an error otherwise.
---@param post fathom.Post
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, node: table|nil)
local function post_send(post, opts, callback)
  opts = vim.tbl_extend("keep", opts or {}, { timeout = M.WRITE_TIMEOUT_MS })
  local key = vim.json.encode({ post.subject, post.title or "", post.body })
  local function send()
    local sent_at = posts_unknown[key] or os.time()
    M.graphql_partial(post.mutation, post.variables, opts, function(err, data, _, errors)
      local node = data and post.node_of(data)
      local settled = node ~= nil or errors_definite(errors)
      posts_unknown[key] = not settled and sent_at or nil
      if node or (not err and #errors == 0) then
        callback(nil, node)
        return
      end
      callback(err or ("GitHub: " .. table.concat(vim.tbl_map(function(e)
        return e.message
      end, errors), "; ")))
    end)
  end
  if not posts_unknown[key] then
    send()
    return
  end
  M.graphql(post.recent.query, { id = post.subject }, opts, function(err, data)
    local connection = not err and type(data.node) == "table" and data.node[post.recent.connection] or nil
    if type(connection) ~= "table" then
      callback("the last try may have posted, and looking for it failed: " .. (err or "no answer"))
      return
    end
    local since = os.date("!%Y-%m-%dT%H:%M:%SZ", posts_unknown[key] - CLOCK_SLACK_S)
    for _, node in ipairs(list(connection.nodes)) do
      if
        node.viewerDidAuthor == true
        and text(node.createdAt) >= since
        and body_normalize(node.body) == body_normalize(post.body)
        and (post.title == nil or vim.trim(text(node.title)) == vim.trim(post.title))
      then
        posts_unknown[key] = nil
        callback(nil, node)
        return
      end
    end
    send()
  end)
end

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
  post_send({
    subject = subject_id,
    body = body,
    mutation = M.COMMENT_MUTATION,
    variables = { subject = subject_id, body = body },
    recent = { query = M.COMMENTS_RECENT_QUERY, connection = "comments" },
    node_of = function(data)
      local payload = type(data.addComment) == "table" and data.addComment or {}
      local edge = type(payload.commentEdge) == "table" and payload.commentEdge or {}
      return type(edge.node) == "table" and nonempty(edge.node.id) and edge.node or nil
    end,
  }, opts, function(err, node)
    if err then
      callback(err)
      return
    end
    if not node then
      callback("GitHub did not return the comment")
      return
    end
    local comment = issue_comment_map(node)
    comment.url = text(node.url)
    callback(nil, comment)
  end)
end

---@class fathom.IssueRequest
---@field slug string owner/name, or host:owner/name off github.com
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
  local owner, name, host = slug_split(request.slug)
  opts = opts_for(opts, host)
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
    post_send({
      subject = repository_id,
      title = request.title,
      body = request.body,
      mutation = M.ISSUE_MUTATION,
      variables = { repo = repository_id, title = request.title, body = request.body },
      recent = { query = M.ISSUES_RECENT_QUERY, connection = "issues" },
      node_of = function(data)
        local payload = type(data.createIssue) == "table" and data.createIssue or {}
        return type(payload.issue) == "table" and tonumber(payload.issue.number) and payload.issue or nil
      end,
    }, opts, function(err, issue)
      if err then
        callback(err)
        return
      end
      if not issue then
        callback("GitHub did not return the issue")
        return
      end
      callback(nil, { id = text(issue.id), number = tonumber(issue.number), url = text(issue.url) })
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

-- Merging --------------------------------------------------------------------
--
-- The one change made to what is already on GitHub, and only when asked on
-- the merge screen (ui/merge.lua).

M.MERGE_STATUS_QUERY = [[
query($owner:String!,$name:String!,$number:Int!){
  repository(owner:$owner,name:$name){
    mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed viewerPermission
    pullRequest(number:$number){ id state isDraft mergeable mergeStateStatus headRefOid baseRefName }
  }
}
]]

M.READY_MUTATION = [[
mutation($id:ID!){ markPullRequestReadyForReview(input:{pullRequestId:$id}){ pullRequest{ id isDraft } } }
]]

-- The method is an enum, so it is written into the query.
M.MERGE_MUTATION = [[
mutation($id:ID!,$commit:GitObjectID!){
  mergePullRequest(input:{pullRequestId:$id, expectedHeadOid:$commit, mergeMethod:%s}){ pullRequest{ id state } }
}
]]

local MERGE_METHODS = { MERGE = "mergeCommitAllowed", SQUASH = "squashMergeAllowed", REBASE = "rebaseMergeAllowed" }
local PERMISSIONS_PUSH = { ADMIN = true, MAINTAIN = true, WRITE = true }

---@class fathom.MergeStatus
---@field id string
---@field state "OPEN"|"CLOSED"|"MERGED"
---@field is_draft boolean
---@field mergeable "MERGEABLE"|"CONFLICTING"|"UNKNOWN"
---@field merge_state string GitHub's mergeStateStatus: CLEAN, BLOCKED, BEHIND, DIRTY, UNSTABLE, ...
---@field head_oid string
---@field base string
---@field can_push boolean
---@field methods string[] the merge methods the repository allows

---Read whether a PR can be merged now.
---@param request { slug: string, number: integer }
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, status: fathom.MergeStatus|nil)
function M.merge_status(request, opts, callback)
  local owner, name, host = slug_split(request.slug)
  if not owner then
    vim.schedule(function()
      callback(string.format("not a GitHub repository: %s", tostring(request.slug)))
    end)
    return
  end
  opts = vim.tbl_extend("keep", opts_for(opts, host), { timeout = M.WRITE_TIMEOUT_MS })
  M.graphql(M.MERGE_STATUS_QUERY, { owner = owner, name = name, number = request.number }, opts, function(err, data)
    if err then
      callback(err)
      return
    end
    local repository = type(data.repository) == "table" and data.repository or {}
    local pr = repository.pullRequest
    if type(pr) ~= "table" or not nonempty(pr.id) then
      callback(string.format("GitHub did not return #%d", request.number))
      return
    end
    local methods = {}
    for _, method in ipairs({ "MERGE", "SQUASH", "REBASE" }) do
      if repository[MERGE_METHODS[method]] == true then
        table.insert(methods, method)
      end
    end
    callback(nil, {
      id = pr.id,
      state = text(pr.state),
      is_draft = pr.isDraft == true,
      mergeable = text(pr.mergeable),
      merge_state = text(pr.mergeStateStatus),
      head_oid = text(pr.headRefOid),
      base = text(pr.baseRefName),
      can_push = PERMISSIONS_PUSH[repository.viewerPermission] == true,
      methods = methods,
    })
  end)
end

---Merge a PR, at `commit` only: GitHub refuses when its head is another. A
---draft is marked ready first, and whether it can be merged is then read
---again. After any error the PR is read too, for the merge may have landed.
---`callback(nil, status)` once merged; else the error, and the status when read.
---@param request { slug: string, number: integer, commit: string, method: "MERGE"|"SQUASH"|"REBASE", status: fathom.MergeStatus, blocker: fun(status: fathom.MergeStatus): string|nil }
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, status: fathom.MergeStatus|nil)
function M.merge(request, opts, callback)
  assert(MERGE_METHODS[request.method], "unknown merge method")
  local _, _, host = slug_split(request.slug)
  local write_opts = vim.tbl_extend("keep", opts_for(opts, host), { timeout = M.WRITE_TIMEOUT_MS })

  local function failed(err)
    M.merge_status(request, opts, function(_, status)
      if status and status.state == "MERGED" and status.head_oid == request.commit then
        callback(nil, status)
        return
      end
      callback(err, status)
    end)
  end
  local function merge(status)
    local variables = { id = status.id, commit = request.commit }
    M.graphql(string.format(M.MERGE_MUTATION, request.method), variables, write_opts, function(err, data)
      if err then
        failed(err)
        return
      end
      local payload = type(data.mergePullRequest) == "table" and data.mergePullRequest or {}
      if type(payload.pullRequest) ~= "table" or payload.pullRequest.state ~= "MERGED" then
        failed("GitHub did not say that it merged the PR")
        return
      end
      callback(nil, status)
    end)
  end

  if not request.status.is_draft then
    merge(request.status)
    return
  end
  M.graphql(M.READY_MUTATION, { id = request.status.id }, write_opts, function(err)
    if err then
      failed("could not mark it ready: " .. err)
      return
    end
    M.merge_status(request, opts, function(status_err, status)
      if not status then
        callback(status_err)
        return
      end
      local blocked = request.blocker(status)
      if blocked then
        callback("marked ready, but not merged", status)
        return
      end
      merge(status)
    end)
  end)
end

return M
