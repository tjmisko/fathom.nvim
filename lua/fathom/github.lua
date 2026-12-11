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

M.PULL_QUERY = [[
query($owner:String!,$name:String!,$number:Int!){
  rateLimit{cost remaining}
  repository(owner:$owner,name:$name){ pullRequest(number:$number){
    id title body headRefOid baseRefOid headRefName baseRefName state author{login}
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

---@param errors any
---@return string|nil
local function graphql_errors_describe(errors)
  if type(errors) ~= "table" or #errors == 0 then
    return nil
  end
  local messages = {}
  for _, e in ipairs(errors) do
    table.insert(messages, type(e) == "table" and tostring(e.message or "?") or tostring(e))
  end
  return table.concat(messages, "; ")
end

---Run one GraphQL request. `callback(nil, data, meta)` with the response's
---`data`; an error for a failed process, unreadable output, or GraphQL errors.
---@param query string
---@param variables table<string, string|number|boolean>
---@param opts fathom.GithubOpts|nil
---@param callback fun(err: string|nil, data: table|nil, meta: fathom.GraphqlMeta|nil)
function M.graphql(query, variables, opts, callback)
  local cmd = M.graphql_command(query, variables)
  process.process_run(runner, cmd, { timeout = opts and opts.timeout }, function(result)
    local ok, response = pcall(vim.json.decode, result.stdout, { luanil = { object = true, array = true } })
    if not ok or type(response) ~= "table" then
      response = nil
    end
    local graphql_err = response and graphql_errors_describe(response.errors)
    if result.code ~= 0 then
      local err = process.process_error("gh api graphql", result)
      if vim.trim(result.stderr) == "" and graphql_err then
        err = "gh api graphql failed: " .. graphql_err
      end
      callback(err)
      return
    end
    if not response then
      callback("gh api graphql gave unreadable output")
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

---@param value any
---@return string
local function text(value)
  return type(value) == "string" and value or ""
end

---@param value any
---@return table
local function list(value)
  return type(value) == "table" and value or {}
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

---Map the pull query's pullRequest into the cache shape (core/cache.lua),
---with all connection pages already merged into it.
---@param pr table
---@return table snapshot
function M.snapshot_from_pull_request(pr)
  local files = type(pr.files) == "table" and pr.files or {}
  local threads = type(pr.reviewThreads) == "table" and pr.reviewThreads or {}
  local comments = type(pr.comments) == "table" and pr.comments or {}
  return {
    id = text(pr.id),
    head_oid = text(pr.headRefOid),
    base_oid = text(pr.baseRefOid),
    title = text(pr.title),
    body = text(pr.body),
    state = text(pr.state),
    author = login(pr.author),
    base = text(pr.baseRefName),
    head = text(pr.headRefName),
    checks = {},
    reviews = {},
    pending_review = pending_review_map(pr.pending),
    threads = vim.tbl_map(thread_map, list(threads.nodes)),
    timeline = vim.tbl_map(issue_comment_map, list(comments.nodes)),
    files = vim.tbl_map(file_map, list(files.nodes)),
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
  M.graphql(M.PULL_QUERY, variables, opts, function(err, data, first_meta)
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
        callback(nil, M.snapshot_from_pull_request(pr), meta)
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

return M
