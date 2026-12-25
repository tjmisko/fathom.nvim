-- Async git: fetch, worktrees, diffs, revisions. Every call goes through an
-- injectable runner and answers through a callback on the main loop; nothing
-- here waits on a process.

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

---@class fathom.GitOpts
---@field timeout integer|nil ms

---Run `git -C root <args>`.
---@param root string
---@param args string[]
---@param opts fathom.GitOpts|nil
---@param callback fun(err: string|nil, stdout: string)
function M.git_run(root, args, opts, callback)
  local cmd = { "git", "-C", root }
  vim.list_extend(cmd, args)
  process.process_run(runner, cmd, { timeout = opts and opts.timeout }, function(result)
    if result.code ~= 0 then
      callback(process.process_error("git " .. (args[1] or ""), result), result.stdout)
      return
    end
    callback(nil, result.stdout)
  end)
end

-- Fetches into one repository run one at a time: two fetches writing the
-- same refs at once fail on git's ref locks.
---@type table<string, { running: boolean, waiting: fun()[] }>
local fetch_queues = {}

---@param root string
local function fetch_queue_next(root)
  local queue = fetch_queues[root]
  local job = queue and table.remove(queue.waiting, 1)
  if not job then
    fetch_queues[root] = nil
    return
  end
  queue.running = true
  job()
end

---One `git fetch` of several refspecs from `remote`. Fetches into the same
---repository queue behind each other.
---@param root string
---@param remote string
---@param refspecs string[]
---@param opts fathom.GitOpts|nil
---@param callback fun(err: string|nil)
function M.fetch(root, remote, refspecs, opts, callback)
  if type(remote) ~= "string" or remote == "" then
    vim.schedule(function()
      callback("git fetch needs a remote")
    end)
    return
  end
  if type(refspecs) ~= "table" or #refspecs == 0 then
    vim.schedule(function()
      callback("git fetch needs at least one refspec")
    end)
    return
  end
  local args = { "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", remote }
  vim.list_extend(args, refspecs)
  local queue = fetch_queues[root]
  if not queue then
    queue = { running = false, waiting = {} }
    fetch_queues[root] = queue
  end
  table.insert(queue.waiting, function()
    M.git_run(root, args, opts, function(err)
      queue.running = false
      fetch_queue_next(root)
      callback(err)
    end)
  end)
  if not queue.running then
    fetch_queue_next(root)
  end
end

---The commit `rev` names; an error when it names none.
---@param root string
---@param rev string
---@param callback fun(err: string|nil, oid: string|nil)
function M.rev_parse(root, rev, callback)
  M.git_run(root, { "rev-parse", "--verify", "--quiet", rev .. "^{commit}" }, nil, function(err, stdout)
    local oid = vim.trim(stdout or "")
    if err or oid == "" then
      callback("unknown revision " .. rev)
      return
    end
    callback(nil, oid)
  end)
end

---@class fathom.Worktree
---@field path string
---@field head string|nil commit checked out
---@field branch string|nil short branch name; nil when detached or bare

---Parse `git worktree list --porcelain`.
---@param text string
---@return fathom.Worktree[]
function M.worktree_list_parse(text)
  local worktrees, current = {}, nil
  for line in ((text or "") .. "\n"):gmatch("(.-)\r?\n") do
    if line:sub(1, 9) == "worktree " then
      current = { path = line:sub(10) }
      table.insert(worktrees, current)
    elseif current and line:sub(1, 5) == "HEAD " then
      current.head = line:sub(6)
    elseif current and line:sub(1, 18) == "branch refs/heads/" then
      current.branch = line:sub(19)
    end
  end
  return worktrees
end

---@param root string
---@param callback fun(err: string|nil, worktrees: fathom.Worktree[]|nil)
function M.worktree_list(root, callback)
  M.git_run(root, { "worktree", "list", "--porcelain" }, nil, function(err, stdout)
    if err then
      callback(err)
      return
    end
    callback(nil, M.worktree_list_parse(stdout))
  end)
end

---The checkout that has `branch` checked out; nil, nil when there is none.
---@param root string
---@param branch string
---@param callback fun(err: string|nil, path: string|nil)
function M.worktree_find_branch(root, branch, callback)
  M.worktree_list(root, function(err, worktrees)
    if err then
      callback(err)
      return
    end
    for _, worktree in ipairs(worktrees) do
      if worktree.branch == branch then
        callback(nil, worktree.path)
        return
      end
    end
    callback(nil, nil)
  end)
end

---@class fathom.WorktreeSpec
---@field branch string branch to check out; created at `start` when missing
---@field start string revision a new branch starts at
---@field path string|nil where to put it; default <root>-<branch> beside root
---@field cmd string[]|nil argv that creates the worktree and prints its path last (pr.worktree_cmd)
---@field upstream string|nil remote-tracking branch to set as upstream

---Default worktree path for a branch: a sibling of the repository.
---@param root string
---@param branch string
---@return string
function M.worktree_path_default(root, branch)
  return vim.fs.dirname(root) .. "/" .. vim.fs.basename(root) .. "-" .. branch:gsub("/", "-")
end

---@param path string
---@param upstream string|nil
---@param callback fun(err: string|nil, path: string|nil)
local function worktree_upstream_set(path, upstream, callback)
  if not upstream then
    callback(nil, path)
    return
  end
  -- An upstream is a convenience; a worktree without one still reviews.
  M.git_run(path, { "branch", "--quiet", "--set-upstream-to=" .. upstream }, nil, function()
    callback(nil, path)
  end)
end

---Create a worktree for `spec.branch`, through `spec.cmd` when given.
---@param root string
---@param spec fathom.WorktreeSpec
---@param callback fun(err: string|nil, path: string|nil)
function M.worktree_create(root, spec, callback)
  if type(spec) ~= "table" or type(spec.branch) ~= "string" or spec.branch == "" then
    vim.schedule(function()
      callback("worktree needs a branch")
    end)
    return
  end
  if spec.cmd then
    process.process_run(runner, spec.cmd, { cwd = root }, function(result)
      if result.code ~= 0 then
        callback(process.process_error("pr.worktree_cmd", result))
        return
      end
      local lines = vim.split(vim.trim(result.stdout), "\n", { trimempty = true })
      local path = lines[#lines] and vim.trim(lines[#lines])
      if not path or path == "" then
        callback("pr.worktree_cmd printed no path")
        return
      end
      worktree_upstream_set(path, spec.upstream, callback)
    end)
    return
  end
  local path = spec.path or M.worktree_path_default(root, spec.branch)
  M.git_run(root, { "show-ref", "--verify", "--quiet", "refs/heads/" .. spec.branch }, nil, function(missing)
    local args = missing and { "worktree", "add", "--quiet", "-b", spec.branch, path, spec.start }
      or { "worktree", "add", "--quiet", path, spec.branch }
    M.git_run(root, args, nil, function(err)
      if err then
        callback(err)
        return
      end
      worktree_upstream_set(path, spec.upstream, callback)
    end)
  end)
end

---Unified diff text between two commits; with `opts.merge_base`, from their
---merge base (`from...to`), as a PR shows it.
---@param root string
---@param from string
---@param to string
---@param opts { merge_base: boolean|nil }|nil
---@param callback fun(err: string|nil, text: string|nil)
function M.diff_text(root, from, to, opts, callback)
  local range = (opts and opts.merge_base) and { from .. "..." .. to } or { from, to }
  -- -M: follow renames whatever diff.renames says; anchors carry across them.
  local args = { "diff", "--no-color", "--no-ext-diff", "-M" }
  vim.list_extend(args, range)
  table.insert(args, "--")
  M.git_run(root, args, nil, function(err, stdout)
    if err then
      callback(err)
      return
    end
    callback(nil, stdout)
  end)
end

---@param root string
---@param path string relative to root
---@return string|nil what is in the way of a file at `path`: something there already, or a parent that is no directory
local function path_blocked(root, path)
  if vim.uv.fs_lstat(root .. "/" .. path) then
    return path
  end
  for parent in vim.fs.parents(path) do
    local stat = parent ~= "." and vim.uv.fs_stat(root .. "/" .. parent) or nil
    if stat then
      return stat.type ~= "directory" and parent or nil
    end
  end
  return nil
end

---The files git does not track, ignored ones too, that moving a clean
---checkout from one commit to another would write over. git itself replaces
---ignored files without a word.
---@param root string the top of the checkout
---@param from string
---@param to string
---@param callback fun(err: string|nil, paths: string[]|nil)
function M.untracked_in_the_way(root, from, to, callback)
  local args = { "diff", "--name-only", "--no-renames", "--diff-filter=A", "-z", from, to, "--" }
  M.git_run(root, args, nil, function(err, stdout)
    if err then
      callback(err)
      return
    end
    local blocked = {}
    for _, path in ipairs(vim.split(stdout, "\0", { plain = true, trimempty = true })) do
      local what = path_blocked(root, path)
      if what and not vim.tbl_contains(blocked, what) then
        table.insert(blocked, what)
      end
    end
    if #blocked == 0 then
      callback(nil, {})
      return
    end
    -- A tracked file may be there too: one the move takes away.
    local list = { "--literal-pathspecs", "ls-files", "--others", "-z", "--" }
    M.git_run(root, vim.list_extend(list, blocked), nil, function(list_err, others)
      if list_err then
        callback(list_err)
        return
      end
      callback(nil, vim.split(others, "\0", { plain = true, trimempty = true }))
    end)
  end)
end

---Short names of the refs under `prefix` that point at `oid`, sorted.
---@param root string
---@param prefix string e.g. "refs/remotes/origin/"
---@param oid string
---@param callback fun(err: string|nil, names: string[]|nil)
function M.refs_pointing_at(root, prefix, oid, callback)
  M.git_run(root, { "for-each-ref", "--points-at=" .. oid, "--format=%(refname)", prefix }, nil, function(err, stdout)
    if err then
      callback(err)
      return
    end
    local names = {}
    for _, ref in ipairs(vim.split(stdout, "\n", { trimempty = true })) do
      table.insert(names, ref:sub(#prefix + 1))
    end
    table.sort(names)
    callback(nil, names)
  end)
end

---The branch `remote`'s HEAD points at locally (set by clone), e.g. "main";
---nil, nil when it is not set.
---@param root string
---@param remote string
---@param callback fun(err: string|nil, branch: string|nil)
function M.remote_default_branch(root, remote, callback)
  M.git_run(root, { "symbolic-ref", "--quiet", "refs/remotes/" .. remote .. "/HEAD" }, nil, function(err, stdout)
    local ref = vim.trim(stdout or "")
    local prefix = "refs/remotes/" .. remote .. "/"
    if err or ref:sub(1, #prefix) ~= prefix then
      callback(nil, nil)
      return
    end
    callback(nil, ref:sub(#prefix + 1))
  end)
end

---The branch `remote`'s HEAD names on the remote itself, read with
---`git ls-remote --symref` (one round trip, no refs written). nil, nil when
---the remote does not say.
---@param root string
---@param remote string
---@param opts fathom.GitOpts|nil
---@param callback fun(err: string|nil, branch: string|nil)
function M.remote_head_query(root, remote, opts, callback)
  M.git_run(root, { "ls-remote", "--symref", remote, "HEAD" }, opts, function(err, stdout)
    if err then
      callback(err)
      return
    end
    for line in ((stdout or "") .. "\n"):gmatch("(.-)\r?\n") do
      local branch = line:match("^ref: refs/heads/(%S+)%s+HEAD$")
      if branch then
        callback(nil, branch)
        return
      end
    end
    callback(nil, nil)
  end)
end

return M
