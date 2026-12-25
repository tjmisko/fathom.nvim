-- Pull request reviews: pick a PR, review its branch in the checkout that has
-- it, and submit the comments with gh.
--
-- Opening never waits on GitHub when there is a cache (rule 1): the diff is
-- drawn from the local worktree and refs, and the fetch and the cache
-- refresh run in the background. A PR never seen before waits only on git
-- fetch.
local M = {}

local config = require("fathom.config")
local focus = require("fathom.focus")
local git = require("fathom.git")
local pr_base = require("fathom.pr_base")
local pr_branch = require("fathom.pr_branch")
local github = require("fathom.github")
local cache = require("fathom.core.cache")

-- A fetch the open waits on gives up after this; background work too.
M.FETCH_TIMEOUT_MS = 120000
M.PULL_TIMEOUT_MS = 60000
-- A first open (no cache) waits this long for gh to name base and head,
-- unless pr.first_open_wait_ms says otherwise.
M.FIRST_OPEN_WAIT_MS = 300
-- A diff that has to be reopened without your asking waits until no key was
-- typed for this long, and looks this often.
M.REOPEN_IDLE_MS = 1000
M.REOPEN_POLL_MS = 100

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "fathom.nvim" })
end

---@class FathomPrRepo
---@field root string checkout that git and gh run in
---@field remote string remote the PRs live on
---@field url string
---@field slug string owner/name, or host:owner/name off github.com: what names it in stored files and to github.lua
---@field name string owner/name
---@field host string|nil the GitHub server; nil for github.com

---@class FathomPrSession
---@field kind "pr"
---@field number integer
---@field repo FathomPrRepo
---@field title string
---@field head string
---@field state string
---@field worktree string
---@field tab integer
---@field prompt_buf integer|nil the file buffer :Fathom was called from; an agent prompt when detected
---@field quit_after boolean :Fathom ran from the command line
---@field base string the branch the PR merges into, e.g. origin/main; a ref with its last commit once the branch is gone
---@field base_name string|nil that branch's name, e.g. main
---@field base_shown string|nil the commit the diff's old side starts from; nil follows `base`
---@field base_pr string|nil the commit the whole PR starts from, as GitHub's diff does; differs from base_shown when a merged PR is compared against one of its commits
---@field windows integer[]|nil the review windows last seen, see review_windows
---@field snapshot fathom.Cache|nil the PR as last read from GitHub; nil until a cache or refresh has it
---@field pr_oid string the PR head commit the review opened on
---@field names FathomPrNames the PR's branches, as GitHub last named them
---@field heads string[] the PR head commits seen, for telling whose the branch is
---@field pr_oid_remote string|nil a newer PR head found by the background fetch
---@field refresh_error string|nil why the last refresh from GitHub failed
---@field fetch_error string|nil why the background fetch failed
---@field head_fetch_started boolean|nil the head branch gh named has been looked for (see _head_fetch_apply)
---@field pr_moved { oid: string, count: integer|nil, rewritten: boolean, own: boolean|nil }|nil what the last moved-head notice said
---@field worktree_commits_own boolean|nil the review's commit has commits no PR head fathom saw has; only then does following a rewritten head need force
---@field head_oid_fetching string|nil a head GitHub named that a background fetch is getting
---@field forward_running boolean|nil :Fathom forward is moving the review
---@field move_pending { id: string }|nil the draft <leader>m on the finish screen picked; :Fathom move puts it on the cursor line
---@field refresh_running boolean|nil a pull from GitHub is running (the open's, R in the overview, or :Fathom pull)
---@field pull_report boolean|nil :Fathom pull is waiting to say how the running pull ends
---@field refreshed_at integer|nil when a pull last landed in this session
---@field comment_posts table[]|nil PR comments posted from the overview this session (ui/overview.lua)
---@field merged_said boolean|nil the user knows the PR is merged
---@field base_next { ref: string, name: string, oid: string|nil }|nil another base GitHub named, to reopen the diff against (reopen_when_idle)
---@field reopen_waiting boolean|nil a reopen waits until you are back in the diff
---@field view_reopening boolean|nil reset_view is opening the review's new tab; it is current but not yet `tab`

---@type FathomPrSession|nil
M.session = nil

---The open that is under way, from :Fathom until its session starts or it
---fails. While it asks something (`asking`: a picker is up), another open may
---take its place: a picker can be closed without an answer.
---@type { asking: boolean }|nil
M.opening = nil

M._proc = "/proc"

-- Progress: one line with a spinner in the bottom-right corner while gh and
-- git run. A float of its own, not messages: with cmdheight=0 or ui2 every
-- echo stacks up in the message area and stays there after the review opens.
local progress = {}
do
  local frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
  local timer, text, frame, buf, win = nil, nil, 0, nil, nil

  local function render()
    if not text then
      return
    end
    frame = frame % #frames + 1
    local line = " " .. frames[frame] .. " " .. text .. " "
    if not (buf and vim.api.nvim_buf_is_valid(buf)) then
      buf = vim.api.nvim_create_buf(false, true)
      vim.bo[buf].bufhidden = "wipe"
    end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
    local statusline = vim.o.laststatus > 0 and 1 or 0
    local win_config = {
      relative = "editor",
      anchor = "SE",
      row = math.max(1, vim.o.lines - vim.o.cmdheight - statusline),
      col = vim.o.columns,
      width = math.max(1, math.min(vim.api.nvim_strwidth(line), vim.o.columns)),
      height = 1,
      focusable = false,
      zindex = 250,
    }
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_set_config(win, win_config)
      return
    end
    win_config.style = "minimal"
    win_config.noautocmd = true
    win = vim.api.nvim_open_win(buf, false, win_config)
  end

  ---@param msg string the current step
  function progress.set(msg)
    text = msg
    render()
    if timer then
      return
    end
    timer = vim.uv.new_timer()
    timer:start(100, 100, vim.schedule_wrap(render))
  end

  function progress.stop()
    if timer then
      timer:stop()
      timer:close()
      timer = nil
    end
    text = nil
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    win, buf = nil, nil
  end

  ---@return integer|nil the spinner's window while it shows
  function progress.win()
    return win and vim.api.nvim_win_is_valid(win) and win or nil
  end
end
M._progress = progress

-- Async steps run in a coroutine; fail() ends one with a message.

local function fail(msg)
  error({ review = msg }, 0)
end

---@param fn fun()
---@param on_error fun(msg: string)|nil instead of a notification
local function spawn(fn, on_error)
  coroutine.wrap(function()
    local ok, err = xpcall(fn, function(e)
      return type(e) == "table" and e or debug.traceback(e)
    end)
    if not ok then
      progress.stop()
      local msg = type(err) == "table" and err.review or tostring(err)
      if on_error then
        on_error(msg)
        return
      end
      notify(msg, vim.log.levels.ERROR)
    end
  end)()
end
M._spawn = spawn

---Call `fn(..., callback)` from a coroutine and wait for the callback; returns
---what the callback was given.
---@param fn function
---@return any ...
local function await(fn, ...)
  local co = coroutine.running()
  local args = vim.F.pack_len(...)
  local results, waiting = nil, false
  args.n = args.n + 1
  args[args.n] = function(...)
    results = vim.F.pack_len(...)
    if waiting then
      coroutine.resume(co)
    end
  end
  fn(vim.F.unpack_len(args))
  if not results then
    waiting = true
    coroutine.yield()
  end
  return vim.F.unpack_len(results)
end

---@return vim.SystemCompleted
local function system(cmd, opts)
  local co = coroutine.running()
  local ok, err = pcall(vim.system, cmd, vim.tbl_extend("force", { text = true }, opts or {}), function(result)
    vim.schedule(function()
      coroutine.resume(co, result)
    end)
  end)
  if not ok then
    return { code = 127, signal = 0, stdout = "", stderr = tostring(err) }
  end
  return coroutine.yield()
end

---@return string stdout, trimmed
local function must(cmd, opts)
  local result = system(cmd, opts)
  if result.code ~= 0 then
    local stderr = vim.trim(result.stderr or "")
    fail(table.concat(cmd, " ", 1, math.min(#cmd, 3)) .. " failed" .. (stderr ~= "" and (": " .. stderr) or ""))
  end
  return vim.trim(result.stdout or "")
end

local function select(items, opts)
  local co = coroutine.running()
  vim.ui.select(items, opts, function(choice)
    vim.schedule(function()
      coroutine.resume(co, choice)
    end)
  end)
  return coroutine.yield()
end

---@param path string
---@return any
local function read_json(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or #lines == 0 then
    return nil
  end
  local ok_json, data = pcall(vim.json.decode, table.concat(lines, "\n"))
  return ok_json and data or nil
end

---@param path string
---@return string|nil
local function read_line(path)
  local ok, lines = pcall(vim.fn.readfile, path, "", 1)
  return ok and lines[1] ~= "" and lines[1] or nil
end

---`18`, `#18` or `owner/repo#18`; nil for no argument.
---@param arg string|nil
---@return { number: integer, slug?: string }|nil spec
---@return string|nil err
function M.parse_spec(arg)
  arg = vim.trim(arg or "")
  if arg == "" then
    return nil
  end
  local number = arg:match("^#?(%d+)$")
  if number then
    return { number = tonumber(number) }
  end
  local slug, n = arg:match("^([%w._-]+/[%w._-]+)#(%d+)$")
  if slug then
    return { number = tonumber(n), slug = slug }
  end
  return nil, "Not a pull request: " .. arg .. " (use 18 or owner/repo#18)"
end

---owner/name of a remote URL, for https, ssh and scp-like forms.
---@param url string
---@return string|nil
function M.slug_of(url)
  url = url:gsub("/+$", ""):gsub("%.git$", "")
  return url:match("([^/:]+/[^/:]+)$")
end

---The host in a remote URL; nil for a local path.
---@param url string
---@return string|nil host lower case, without user or port
---@return boolean ssh
function M.host_of(url)
  local scheme, authority = url:match("^(%a[%w+.-]*)://([^/]*)")
  if not scheme then
    scheme, authority = "ssh", url:match("^([^/:]+):")
  end
  if not authority or scheme == "file" then
    return nil, false
  end
  local host = authority:gsub("^.*@", ""):gsub(":%d+$", ""):lower()
  if not host:match("^%w[%w.-]*$") then
    return nil, false
  end
  return host, scheme:find("ssh", 1, true) ~= nil
end

local GITHUB_HOSTS = { ["github.com"] = true, ["www.github.com"] = true, ["ssh.github.com"] = true }

---The GitHub server a remote is on; nil for github.com and for a remote that
---names no server. An ssh host may be an alias from ssh's config. In a
---coroutine.
---@param url string
---@return string|nil
local function github_host(url)
  local host, ssh = M.host_of(url)
  if not host or GITHUB_HOSTS[host] then
    return nil
  end
  if ssh then
    local result = system({ "ssh", "-G", host })
    host = result.code == 0 and ("\n" .. result.stdout):match("\nhostname (%S+)") or host
    if GITHUB_HOSTS[host] or not host:find(".", 1, true) then
      return nil
    end
  end
  return host
end

---Where a repository's PR reviews keep their state: one pr-N dir each.
---@param url string
---@return string
function M.state_root(url)
  local base = vim.env.XDG_STATE_HOME
  if not base or base == "" then
    base = vim.env.HOME .. "/.local/state"
  end
  return base .. "/fathom/" .. url:gsub("[^%w._-]", "_")
end

---@param dir string
---@return string|nil
local function git_root(dir)
  local result = system({ "git", "-C", dir, "rev-parse", "--show-toplevel" })
  return result.code == 0 and vim.trim(result.stdout) or nil
end

---upstream when it exists (a fork's PRs live there), else origin.
---@param root string
---@return FathomPrRepo|nil
local function repo_at(root)
  for _, remote in ipairs({ "upstream", "origin" }) do
    local result = system({ "git", "-C", root, "config", "--get", "remote." .. remote .. ".url" })
    local url = vim.trim(result.stdout or "")
    if result.code == 0 and url ~= "" then
      local name = M.slug_of(url)
      local host = name and github_host(url) or nil
      return { root = root, remote = remote, url = url, slug = host and (host .. ":" .. name) or name or url, name = name or url, host = host }
    end
  end
  return nil
end

---@param slug string|nil owner/name; nil for the repository of the cwd
---@return FathomPrRepo
local function resolve_repo(slug)
  local cwd_root = git_root(vim.fn.getcwd())
  if not slug then
    if not cwd_root then
      fail("Not in a git repository")
    end
    return repo_at(cwd_root) or fail("No upstream or origin remote in " .. cwd_root)
  end
  local candidates = { cwd_root }
  for _, dir in ipairs((config.get().pr or {}).repo_dirs or {}) do
    vim.list_extend(candidates, vim.fn.glob(vim.fn.expand(dir) .. "/*/", false, true))
  end
  for _, dir in ipairs(candidates) do
    local root = dir and git_root(dir)
    local repo = root and repo_at(root)
    if repo and repo.name:lower() == slug:lower() then
      return repo
    end
  end
  return fail("No local checkout of " .. slug .. " (see pr.repo_dirs)")
end

---@param dir string
---@return integer
function M.edit_count(dir)
  local result = vim.system({ "git", "-C", dir, "status", "--porcelain" }, { text = true }):wait()
  if result.code ~= 0 then
    return 0
  end
  return #vim.split(vim.trim(result.stdout), "\n", { trimempty = true })
end

---Drafts, reviewed files and your edits of a PR's review: the drafts in its
---review file, the reviewed marks beside it, and the edits in the worktree
---its state dir names. A file that cannot be read counts nothing.
---@param slug string owner/name
---@param number integer
---@param state string the PR's state dir
---@param opts? { skip_edits: boolean } skip_edits: count no edits, without running git status
---@return { comments: integer, reviewed: integer, edits: integer }
function M.counts(slug, number, state, opts)
  local review = require("fathom.core.review").review_load_pr(slug, number)
  local review_path = require("fathom.core.storage").review_pr_path(slug, number)
  local reviewed_path = review_path and review_path:gsub("%.json$", ".reviewed.json") or nil
  local worktree = not (opts and opts.skip_edits) and read_line(state .. "/worktree") or nil
  return {
    comments = review and #review.drafts or 0,
    reviewed = vim.tbl_count(require("fathom.reviewed").marks_load(reviewed_path)),
    edits = worktree and vim.fn.isdirectory(worktree) == 1 and M.edit_count(worktree) or 0,
  }
end

---@param counts { comments: integer, reviewed: integer, edits: integer }
---@return string
function M.describe(counts)
  return string.format("%d comments, %d reviewed, %d edited", counts.comments, counts.reviewed, counts.edits)
end

---@param counts { comments: integer, reviewed: integer, edits: integer }
---@return boolean
local function has_work(counts)
  return counts.comments + counts.reviewed + counts.edits > 0
end

---Process ids from `pid` up to init.
---@param proc string
---@param pid integer
---@return table<integer, true>
function M.ancestors(proc, pid)
  local seen = {}
  while pid and pid > 1 and not seen[pid] do
    seen[pid] = true
    local stat = read_line(proc .. "/" .. pid .. "/stat")
    pid = stat and tonumber(stat:match("%)%s+%S+%s+(%d+)")) or nil
  end
  return seen
end

---True when a Claude Code process runs in `dir` or below it. Claude processes
---that started this Neovim are waiting on it, so they don't count.
---@param dir string
---@param proc? string
---@param skip? table<integer, true>
---@return boolean
function M.agent_running(dir, proc, skip)
  proc = proc or M._proc
  skip = skip or M.ancestors(M._proc, vim.fn.getpid())
  dir = vim.uv.fs_realpath(dir) or dir
  for name, kind in vim.fs.dir(proc) do
    local pid = tonumber(name)
    if pid and kind == "directory" and not skip[pid] and read_line(proc .. "/" .. name .. "/comm") == "claude" then
      local cwd = vim.uv.fs_readlink(proc .. "/" .. name .. "/cwd")
      if cwd and (cwd == dir or cwd:sub(1, #dir + 1) == dir .. "/") then
        return true
      end
    end
  end
  return false
end

---@class FathomPrNames
---@field head string the PR's head branch; "" when not known
---@field base string the branch it merges into
---@field cross boolean|nil the head branch is in a fork; nil when not known
---@field head_repo string|nil owner/name the head branch is in, when known

---Branch names from a cached snapshot; nil when it has none.
---@param snapshot table|nil
---@return FathomPrNames|nil
local function names_of(snapshot)
  if type(snapshot) ~= "table" or type(snapshot.base) ~= "string" or snapshot.base == "" then
    return nil
  end
  local head = type(snapshot.head) == "string" and snapshot.head or ""
  local cross = snapshot.is_cross_repository
  if head == snapshot.base then
    -- No repository merges a branch into itself.
    cross = true
  end
  return { head = head, base = snapshot.base, cross = cross, head_repo = snapshot.head_repo }
end
M._names_of = names_of

---Refspecs for the one fetch an open makes: the PR head, the base branch,
---and the head branch when it is known and may be on the remote. The head
---branch is a glob, so one that is not there matches nothing instead of
---failing the fetch. Without names, the PR head alone; never every branch.
---@param remote string
---@param number integer
---@param names FathomPrNames|nil
---@return string[]
function M.fetch_refspecs(remote, number, names)
  local refspecs = { string.format("+refs/pull/%d/head:%s", number, pr_branch.head_ref(remote, number)) }
  if not names then
    return refspecs
  end
  if names.base ~= "" then
    table.insert(refspecs, string.format("+refs/heads/%s:refs/remotes/%s/%s", names.base, remote, names.base))
  end
  if names.head ~= "" and names.head ~= names.base and names.cross ~= true then
    table.insert(refspecs, string.format("+refs/heads/%s*:refs/remotes/%s/%s*", names.head, remote, names.head))
  end
  return refspecs
end

---The PR head fetched last; nil when there is none here. One an earlier
---fathom kept under refs/remotes is moved to where it is kept now. In a
---coroutine.
---@param repo FathomPrRepo
---@param number integer
---@return string|nil
local function local_head_oid(repo, number)
  local ref = pr_branch.head_ref(repo.remote, number)
  local _, oid = await(git.rev_parse, repo.root, ref)
  if oid then
    return oid
  end
  local _, oid_old = await(git.rev_parse, repo.root, pr_branch.head_ref_old(repo.remote, number))
  if not oid_old or await(git.git_run, repo.root, { "update-ref", ref, oid_old }, nil) then
    return nil
  end
  return oid_old
end

---The commit GitHub names as a PR's base.
---@param snapshot table|nil
---@return string|nil
local function base_oid_of(snapshot)
  local oid = snapshot and snapshot.base_oid
  return pr_base.is_commit(oid) and oid or nil
end

---The one fetch an open makes (fetch_refspecs). git refuses all of it when
---the base branch is gone, as after a stacked PR's base merged: then the rest
---is fetched, and the commit the branch was last at, as GitHub names it.
---@param repo FathomPrRepo
---@param number integer
---@param names FathomPrNames|nil
---@param base_oid string|nil
---@param callback fun(err: string|nil)
local function pr_fetch(repo, number, names, base_oid, callback)
  local opts = { timeout = M.FETCH_TIMEOUT_MS }
  git.fetch(repo.root, repo.remote, M.fetch_refspecs(repo.remote, number, names), opts, function(err)
    local base_named = names and names.base ~= "" and "refs/heads/" .. names.base or nil
    if not err or not base_named or not err:find(base_named, 1, true) then
      callback(err)
      return
    end
    local rest = vim.tbl_extend("force", names, { base = "" })
    git.fetch(repo.root, repo.remote, M.fetch_refspecs(repo.remote, number, rest), opts, function(rest_err)
      if rest_err or not base_oid then
        callback(rest_err)
        return
      end
      local refspec = "+" .. base_oid .. ":" .. pr_branch.base_ref(repo.remote, number)
      git.fetch(repo.root, repo.remote, { refspec }, opts, function()
        callback(nil)
      end)
    end)
  end)
end

---The base to compare a PR with: its branch, else the commit that branch was
---last at. nil when neither is here. In a coroutine.
---@param repo FathomPrRepo
---@param number integer
---@param base string the branch
---@param base_oid string|nil what GitHub names as its commit
---@return string|nil a revision
local function base_ref_find(repo, number, base, base_oid)
  local branch = repo.remote .. "/" .. base
  local _, branch_oid = await(git.rev_parse, repo.root, branch)
  if branch_oid then
    return branch
  end
  local kept = pr_branch.base_ref(repo.remote, number)
  local _, named = await(git.rev_parse, repo.root, base_oid or kept)
  if not named then
    return nil
  end
  if base_oid then
    await(git.git_run, repo.root, { "update-ref", kept, named }, nil)
  end
  return kept
end

---The local PR head commit when both refs the diff needs exist; nil when
---either is missing. In a coroutine.
---@param repo FathomPrRepo
---@param number integer
---@param names FathomPrNames|nil
---@param base_oid string|nil what GitHub names as the base's commit
---@return string|nil pr_oid
---@return string|nil base_ref
local function local_pr_oid(repo, number, names, base_oid)
  local base_ref = names and base_ref_find(repo, number, names.base, base_oid) or nil
  if not base_ref then
    return nil
  end
  return local_head_oid(repo, number), base_ref
end

---The remote's default branch without fetching any branch: the local
---<remote>/HEAD (set by clone), else a local <remote>/main or master, else
---what the remote's HEAD names (ls-remote), else "main". In a coroutine.
---@param repo FathomPrRepo
---@return string
local function base_default(repo)
  local remote = repo.remote
  local _, base = await(git.remote_default_branch, repo.root, remote)
  if base then
    return base
  end
  for _, candidate in ipairs({ "main", "master" }) do
    local _, oid = await(git.rev_parse, repo.root, remote .. "/" .. candidate)
    if oid then
      return candidate
    end
  end
  local _, queried = await(git.remote_head_query, repo.root, remote, { timeout = M.FETCH_TIMEOUT_MS })
  return queried or "main"
end

---Head without GitHub: the one remote-tracking branch already here that
---points at the PR's head commit, "" when none does (a fork, or never
---fetched) or several do. In a coroutine.
---@param repo FathomPrRepo
---@param number integer
---@param base string
---@return FathomPrNames
local function names_guess(repo, number, base)
  local remote = repo.remote
  local pr_oid = local_head_oid(repo, number)
  if not pr_oid then
    return { head = "", base = base }
  end
  local _, branches = await(git.refs_pointing_at, repo.root, "refs/remotes/" .. remote .. "/", pr_oid)
  local heads = vim.tbl_filter(function(branch)
    return branch ~= base and branch ~= "HEAD" and not branch:match("^pr/%d+$")
  end, branches or {})
  return { head = #heads == 1 and heads[1] or "", base = base }
end

---How long a first open (no cache) waits for gh to name base and head.
---@return integer ms
function M.first_open_wait_ms()
  local wait = (config.get().pr or {}).first_open_wait_ms
  if type(wait) ~= "number" or wait ~= wait or wait < 0 then
    return M.FIRST_OPEN_WAIT_MS
  end
  return math.floor(math.min(wait, M.FETCH_TIMEOUT_MS))
end

---Wait in a coroutine until the refresh lands or `ms` pass, whichever is
---first, without blocking the main loop: the coroutine yields and a timer
---or the refresh resumes it.
---@param refresh FathomPrRefresh
---@param ms integer
---@return boolean landed
function M._refresh_wait(refresh, ms)
  if refresh.done then
    return true
  end
  if ms <= 0 then
    return false
  end
  local co = coroutine.running()
  local timer = assert(vim.uv.new_timer())
  local resumed = false
  local function resume()
    if resumed then
      return
    end
    resumed = true
    timer:stop()
    if not timer:is_closing() then
      timer:close()
    end
    refresh.on_done = nil
    coroutine.resume(co)
  end
  refresh.on_done = function()
    vim.schedule(resume)
  end
  timer:start(ms, 0, vim.schedule_wrap(resume))
  coroutine.yield()
  return refresh.done
end

---@class FathomPrFacts what is known of a PR when a branch is held against it
---@field names FathomPrNames
---@field heads string[] PR head commits seen, the newest first
---@field base_ref string the branch it merges into, e.g. origin/main
---@field base_whole string|nil the commit the whole PR starts from

---The branch and remote settings of a repository. In a coroutine.
---@param root string
---@return FathomGitSettings
local function git_settings(root)
  -- git exits 1 when nothing matches.
  local _, text = await(git.git_run, root, { "config", "-z", "--get-regexp", pr_branch.SETTINGS_PATTERN }, nil)
  return pr_branch.settings_parse(text)
end

---@param root string
---@param ancestor string
---@param commit string
---@return boolean false too when either is not here
local function is_ancestor(root, ancestor, commit)
  return await(git.git_run, root, { "merge-base", "--is-ancestor", ancestor, commit }, nil) == nil
end

---Whether `commit` is on the PR's line of commits: one of its heads, one of
---its commits, or built on it. Commits the base branch has too say nothing:
---every branch has those. In a coroutine.
---@param root string
---@param commit string
---@param facts FathomPrFacts
---@return boolean
local function commit_of_pr(root, commit, facts)
  if vim.tbl_contains(facts.heads, commit) then
    return true
  end
  for _, head in ipairs(facts.heads) do
    if is_ancestor(root, commit, head) and not is_ancestor(root, commit, facts.base_whole or facts.base_ref) then
      return true
    end
    if is_ancestor(root, head, commit) and not is_ancestor(root, head, facts.base_ref) then
      return true
    end
  end
  return false
end

---Whether a local branch at `tip` belongs to the PR. Its name is no
---evidence. What is: its settings name the PR; it pulls from the PR's head
---branch while that branch is the PR's; or its commits are the PR's, unless
---the head branch is a fork's, whose name yours only happens to share. In a
---coroutine.
---@param repo FathomPrRepo
---@param number integer
---@param branch string
---@param tip string
---@param facts FathomPrFacts
---@return boolean
local function branch_belongs(repo, number, branch, tip, facts)
  local names = facts.names
  local own = branch == pr_branch.name_own(number)
  if not own and branch ~= names.head then
    return false
  end
  local settings = git_settings(repo.root)
  local branch_settings = settings.branches[branch] or {}
  if pr_branch.names_pr(branch_settings, repo, number) then
    return true
  end
  if own or not names.cross then
    if commit_of_pr(repo.root, tip, facts) then
      return true
    end
  end
  if not pr_branch.tracks_head(branch_settings, settings, repo, names) then
    return false
  end
  if commit_of_pr(repo.root, tip, facts) then
    return true
  end
  -- Another history than the PR's (one of the two was rewritten). With
  -- nothing of its own past the base there is nothing of the PR on it.
  if is_ancestor(repo.root, tip, facts.base_whole or facts.base_ref) then
    return false
  end
  -- A name used again after its PR merged tracks another PR's branch.
  local _, remote_tip = await(git.rev_parse, repo.root, string.format("refs/remotes/%s/%s", branch_settings.remote, names.head))
  return remote_tip ~= nil and commit_of_pr(repo.root, remote_tip, facts)
end

---The names with `cross` settled, when GitHub has not said, by the remote
---having the head branch at the PR's head commit. In a coroutine.
---@param repo FathomPrRepo
---@param facts FathomPrFacts
---@return FathomPrNames
local function names_settle(repo, facts)
  local names = facts.names
  if names.cross ~= nil or names.head == "" or names.head == names.base then
    return names
  end
  local _, remote_tip = await(git.rev_parse, repo.root, string.format("refs/remotes/%s/%s", repo.remote, names.head))
  if remote_tip ~= facts.heads[1] then
    return names
  end
  return vim.tbl_extend("force", names, { cross = false })
end

---@param a string|nil
---@param b string|nil
---@return boolean
local function same_path(a, b)
  if not a or not b then
    return false
  end
  return (vim.uv.fs_realpath(a) or a) == (vim.uv.fs_realpath(b) or b)
end

---The checkout to review a PR in: the one that has a branch of the PR's
---(branch_belongs), else a new worktree at the PR's head. The PR's head
---branch is used only when it is this repository's; a fork's PR, or one
---nobody can place, gets the branch pr-<n>. Worktrees are kept after a
---review, so a reopen finds the same one. In a coroutine.
---@param repo FathomPrRepo
---@param number integer
---@param facts FathomPrFacts heads[1] is the PR's head here
---@param recorded string|nil the worktree the PR's last review was in
---@return string worktree
---@return string branch checked out there
local function worktree_ensure(repo, number, facts, recorded)
  local names = names_settle(repo, facts)
  facts = vim.tbl_extend("force", facts, { names = names })
  local own = pr_branch.name_own(number)
  local candidates = { own }
  if names.head ~= "" and names.head ~= own then
    table.insert(candidates, 1, names.head)
  end
  local branch, existing = nil, {}
  for _, candidate in ipairs(candidates) do
    local err, path = await(git.worktree_find_branch, repo.root, candidate)
    if err then
      fail(err)
    end
    local _, tip = await(git.rev_parse, repo.root, "refs/heads/" .. candidate)
    existing[candidate] = tip ~= nil
    local made_for_it = candidate == own and same_path(path, recorded)
    if tip and (made_for_it or branch_belongs(repo, number, candidate, tip, facts)) then
      if path then
        if candidate == own then
          await(git.git_run, repo.root, { "config", "branch." .. own .. ".fathom-pr", pr_branch.mark(repo.slug, number) }, nil)
        end
        return path, candidate
      end
      branch = branch or candidate
    end
  end
  local head_usable = names.cross == false and names.head ~= ""
  if not branch and head_usable and not existing[names.head] then
    branch = names.head
  end
  if not branch then
    if existing[own] then
      fail(string.format("The branch %s is not known to be #%d's, so it is left alone; rename it, then open #%d again", own, number, number))
    end
    branch = own
    if existing[names.head] then
      notify(string.format("Your branch %s is not known to be #%d's, so #%d is reviewed on %s", names.head, number, number, own))
    end
  end

  progress.set("Review #" .. number .. ": creating a worktree…")
  local start = pr_branch.head_ref(repo.remote, number)
  local upstream = nil
  if head_usable then
    local _, upstream_oid = await(git.rev_parse, repo.root, repo.remote .. "/" .. names.head)
    upstream = upstream_oid and (repo.remote .. "/" .. names.head) or nil
  end
  local worktree_cmd = (config.get().pr or {}).worktree_cmd
  local err, path = await(git.worktree_create, repo.root, {
    branch = branch,
    start = start,
    cmd = worktree_cmd and worktree_cmd(branch, start) or nil,
    upstream = upstream,
  })
  if err then
    fail(err)
  end
  -- A worktree_cmd may ignore the revision it is given.
  local _, created = await(git.rev_parse, path, "HEAD")
  if created and not existing[branch] and not commit_of_pr(repo.root, created, facts) then
    fail(string.format(
      "pr.worktree_cmd made %s at %s, not at #%d's head %s; it must start the branch at the revision it is given",
      path,
      created:sub(1, 7),
      number,
      facts.heads[1]:sub(1, 7)
    ))
  end
  if branch == own then
    await(git.git_run, repo.root, { "config", "branch." .. own .. ".fathom-pr", pr_branch.mark(repo.slug, number) }, nil)
  end
  return path, branch
end

---Number of changed files in a checkout, without blocking. In a coroutine.
---@param dir string
---@return integer
local function edit_count_async(dir)
  local result = system({ "git", "-C", dir, "status", "--porcelain" })
  if result.code ~= 0 then
    return 0
  end
  return #vim.split(vim.trim(result.stdout), "\n", { trimempty = true })
end

---@class FathomPrRefresh
---@field done boolean
---@field snapshot fathom.Cache|nil
---@field err string|nil
---@field on_done fun()|nil

---Start reading the PR from GitHub into the cache. Never waited on by an
---open; `on_done` runs when it lands.
---@param repo FathomPrRepo
---@param number integer
---@return FathomPrRefresh
local function refresh_start(repo, number)
  local refresh = { done = false }
  github.pull(repo.slug, number, { timeout = M.PULL_TIMEOUT_MS }, function(err, snapshot)
    refresh.done = true
    if err then
      refresh.err = err
    else
      local stored = cache.cache_replace(repo.slug, number, snapshot)
      refresh.snapshot = stored or snapshot
    end
    if refresh.on_done then
      refresh.on_done()
    end
  end)
  return refresh
end

-- PR list: shown at once from the last run, refreshed from gh.

---@class FathomPrItem
---@field number integer
---@field title string
---@field head string
---@field base string
---@field author string
---@field paused? string

---Paused reviews first, in list order.
---@param items FathomPrItem[]
---@param root string state root
---@param slug string owner/name
---@return FathomPrItem[]
function M.order(items, root, slug)
  local paused, rest = {}, {}
  for _, item in ipairs(items) do
    local counts = M.counts(slug, item.number, root .. "/pr-" .. item.number)
    item.paused = has_work(counts) and M.describe(counts) or nil
    table.insert(item.paused and paused or rest, item)
  end
  return vim.list_extend(paused, rest)
end

---@param repo FathomPrRepo
---@return FathomPrItem[]|nil items
---@return string|nil err
local function fetch_list(repo)
  local result = system({
    "gh", "pr", "list", "-R", github.slug_gh(repo.slug), "-L", "200", "--json", "number,title,headRefName,baseRefName,author",
  }, { cwd = repo.root })
  if result.code ~= 0 then
    return nil, vim.trim(result.stderr or "")
  end
  local ok, data = pcall(vim.json.decode, result.stdout)
  if not ok or type(data) ~= "table" then
    return nil, "unreadable gh output"
  end
  return vim.tbl_map(function(pr)
    return {
      number = pr.number,
      title = pr.title or "",
      head = pr.headRefName or "",
      base = pr.baseRefName or "",
      author = type(pr.author) == "table" and pr.author.login or "",
    }
  end, data)
end

---@param item FathomPrItem
---@return string text
---@return table highlights
local function display(item)
  local number = "#" .. item.number
  local parts = { { number, "Number" }, { "  " .. item.title } }
  if item.paused then
    table.insert(parts, { "  ⏸ paused · " .. item.paused, "WarningMsg" })
  end
  table.insert(parts, { string.format("  %s → %s · @%s", item.head, item.base, item.author), "Comment" })
  local text, highlights = "", {}
  for _, part in ipairs(parts) do
    if part[2] then
      table.insert(highlights, { { #text, #text + #part[1] }, part[2] })
    end
    text = text .. part[1]
  end
  return text, highlights
end

local previews = {}

---@param repo FathomPrRepo
---@param number integer
---@param buf integer
local function preview(repo, number, buf)
  local key = repo.slug .. "#" .. number
  local function show(lines)
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.bo[buf].filetype = "markdown"
    end
  end
  if previews[key] then
    show(previews[key])
    return
  end
  show({ "Loading #" .. number .. "…" })
  vim.system({ "gh", "pr", "view", tostring(number), "-R", github.slug_gh(repo.slug) }, { text = true, cwd = repo.root }, function(result)
    vim.schedule(function()
      local text = result.code == 0 and result.stdout or (result.stderr or "")
      previews[key] = vim.split(text, "\n")
      show(previews[key])
    end)
  end)
end

---Pick a PR: Telescope when installed, else vim.ui.select.
---@param repo FathomPrRepo
---@return integer|nil
local function pick(repo)
  -- Every PR head, in the background, so whichever is chosen opens from
  -- local refs. Fetches into one repository queue, so an open's own fetch
  -- runs after this one.
  git.fetch(repo.root, repo.remote, {
    "+refs/pull/*/head:" .. pr_branch.head_ref(repo.remote, "*"),
  }, { timeout = M.FETCH_TIMEOUT_MS }, function() end)
  local root = M.state_root(repo.url)
  local cache = root .. "/prs.json"
  local cached = read_json(cache)
  local co = coroutine.running()
  local chosen = false
  local function done(number)
    if chosen then
      return
    end
    chosen = true
    vim.schedule(function()
      coroutine.resume(co, number)
    end)
  end
  local function save(items)
    vim.fn.mkdir(root, "p")
    vim.fn.writefile({ vim.json.encode(items) }, cache)
  end

  local has_telescope = pcall(require, "telescope")
  if not has_telescope then
    local items = type(cached) == "table" and cached or nil
    if not items then
      progress.set("Loading pull requests…")
    end
    local fresh, err = fetch_list(repo)
    progress.stop()
    if fresh then
      save(fresh)
      items = fresh
    elseif not items then
      fail("gh pr list failed: " .. err)
    end
    local choice = select(M.order(items, root, repo.slug), {
      prompt = "Pull request",
      format_item = function(item)
        return (display(item))
      end,
    })
    return choice and choice.number
  end

  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local sorters = require("telescope.config").values.generic_sorter
  local previewers = require("telescope.previewers")
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  local function finder(items)
    return finders.new_table({
      results = M.order(items, root, repo.slug),
      entry_maker = function(item)
        return {
          value = item,
          ordinal = "#" .. item.number .. " " .. item.title .. " " .. item.head .. " " .. item.author,
          display = function()
            return display(item)
          end,
        }
      end,
    })
  end

  local title = repo.slug .. " pull requests"
  local picker = pickers.new({}, {
    prompt_title = title .. " (loading…)",
    finder = finder(type(cached) == "table" and cached or {}),
    sorter = sorters({}),
    previewer = previewers.new_buffer_previewer({
      define_preview = function(self, entry)
        preview(repo, entry.value.number, self.state.bufnr)
      end,
    }),
    attach_mappings = function(prompt_buf)
      actions.select_default:replace(function()
        local entry = action_state.get_selected_entry()
        -- Choose before closing: close wipes the prompt at once, and its
        -- BufWipeout would otherwise answer first, with nothing.
        done(entry and entry.value.number)
        actions.close(prompt_buf)
      end)
      vim.api.nvim_create_autocmd("BufWipeout", {
        buffer = prompt_buf,
        once = true,
        callback = function()
          done(nil)
        end,
      })
      return true
    end,
  })
  picker:find()

  local function set_title(text)
    pcall(function()
      picker.layout.prompt.border:change_title(text)
    end)
    pcall(function()
      picker.prompt_border:change_title(text)
    end)
  end
  local frames, frame = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }, 0
  local spinner = vim.uv.new_timer()
  spinner:start(0, 100, vim.schedule_wrap(function()
    frame = frame % #frames + 1
    set_title(title .. " " .. frames[frame])
  end))
  local function stop_spinner()
    if not spinner:is_closing() then
      spinner:stop()
      spinner:close()
    end
  end

  vim.schedule(function()
    spawn(function()
      local fresh, err = fetch_list(repo)
      stop_spinner()
      if chosen then
        if fresh then
          save(fresh)
        end
        return
      end
      if not fresh then
        set_title(title .. " (gh failed)")
        notify("gh pr list failed: " .. err, vim.log.levels.ERROR)
        return
      end
      save(fresh)
      set_title(title)
      pcall(function()
        picker:refresh(finder(fresh), { reset_prompt = false })
      end)
    end)
  end)

  local number = coroutine.yield()
  stop_spinner()
  return number
end

---@param tab integer
---@param fn fun()
local function in_tab(tab, fn)
  local current = vim.api.nvim_get_current_tabpage()
  if tab == current then
    return fn()
  end
  -- noautocmd: TabEnter would set the review up again mid-way
  vim.cmd("noautocmd " .. vim.api.nvim_tabpage_get_number(tab) .. "tabnext")
  fn()
  vim.cmd("noautocmd " .. vim.api.nvim_tabpage_get_number(current) .. "tabnext")
end

-- Typed :q, :wq and the like, in the review tab. A window-closing command
-- (false) finishes the review only from the last review window; elsewhere it
-- keeps its meaning, so a fugitive or help window closes as usual. Quitting
-- everything (true) always finishes it. With a bang (:qa!) they keep their
-- meaning. By the full name Neovim gives a command, however short it is typed.
local EXIT_COMMANDS = {
  quit = { all = false, writes = false },
  wq = { all = false, writes = true },
  xit = { all = false, writes = true },
  exit = { all = false, writes = true },
  qall = { all = true, writes = false },
  quitall = { all = true, writes = false },
  wqall = { all = true, writes = true },
  xall = { all = true, writes = true },
}

---What the command line's abbreviations make of a line that is one word; the
---line itself when they leave it alone.
---@param line string
---@return string
local function abbreviation_expand(line)
  if line == "" or line:find("%s") then
    return line
  end
  local abbreviation = vim.fn.maparg(line, "c", true, true)
  if abbreviation.expr ~= 1 then
    return abbreviation.rhs or line
  end
  local ok, expanded
  if abbreviation.callback then
    ok, expanded = pcall(abbreviation.callback)
  else
    ok, expanded = pcall(vim.api.nvim_eval, abbreviation.rhs)
  end
  return ok and type(expanded) == "string" and expanded or line
end

---The exit command a command line is, nil when it is none, or one with a
---bang, a file name, a range or another command after it.
---@param line string
---@return { all: boolean, writes: boolean }|nil
local function exit_command_of(line)
  local ok, parsed = pcall(vim.api.nvim_parse_cmd, abbreviation_expand(vim.trim(line)), {})
  if not ok or parsed.bang or #(parsed.args or {}) > 0 or #(parsed.range or {}) > 0 or (parsed.nextcmd or "") ~= "" then
    return nil
  end
  return EXIT_COMMANDS[parsed.cmd]
end

---The windows codediff opened for the review that are still open: the two
---diff panes and the file panel. Closing a diff pane ends codediff's own
---session, so the windows seen last time stand in once it is gone.
---@param session FathomPrSession
---@return integer[]
function M.review_windows(session)
  local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
  local diff = ok and lifecycle.get_session(session.tab)
  if diff then
    local seen = { diff.original_win, diff.modified_win }
    local panel = diff.panel and diff.panel.view
    if panel and panel.winid then
      table.insert(seen, panel.winid)
    end
    session.windows = seen
  end
  local open = {}
  for _, win in ipairs(session.windows or {}) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == session.tab then
      table.insert(open, win)
    end
  end
  return open
end

---True when closing the current window would leave no review window open.
---@return boolean
local function in_last_review_window()
  local windows = M.review_windows(M.session or require("fathom.review_local").session)
  local current = vim.api.nvim_get_current_win()
  if not vim.tbl_contains(windows, current) then
    return false
  end
  return #windows == 1
end

---@return string keys for <CR> on the command line
function M.cmdline_enter()
  -- A mapping that does not remap leaves the word typed last unexpanded;
  -- <C-]> has Vim expand it, as a plain <CR> does.
  local enter = "<C-]><CR>"
  local command = vim.fn.getcmdtype() == ":" and exit_command_of(vim.fn.getcmdline()) or nil
  if command == nil then
    return enter
  end
  local exit = "<C-u>Fathom exit" .. (command.writes and " write" or "") .. (command.writes and command.all and " all" or "") .. "<CR>"
  if M.session and M.session.view_reopening then
    -- The new tab is current but not yet the review's: a plain :wqa there
    -- would quit Neovim. M.exit says to wait instead.
    return exit
  end
  if not M.in_review() then
    return enter
  end
  if not command.all and not in_last_review_window() then
    local session = M.session or require("fathom.review_local").session
    if command.writes and vim.tbl_contains(M.review_windows(session), vim.api.nvim_get_current_win()) then
      -- The base side is a revision, not a file: :wq there would stop at E382.
      return vim.bo.buftype == "" and "<C-u>update | quit<CR>" or "<C-u>quit<CR>"
    end
    return enter
  end
  return exit
end

local exit_keys_ns = vim.api.nvim_create_namespace("fathom_exit_keys")
---@type integer|nil
local exit_keys_augroup = nil

---ZZ in the last review window. It cannot be stopped once Vim quits the
---window, so another window on the same buffer takes the review over, and
---the finish screen opens from there. ZZ itself still writes and closes.
local function exit_zz()
  if not M.in_review() or not in_last_review_window() then
    return
  end
  local win = vim.api.nvim_get_current_win()
  local session = M.session or require("fathom.review_local").session
  local opened, win_kept = pcall(vim.api.nvim_open_win, 0, false, { split = "below", win = win, noautocmd = true })
  if not opened then
    return
  end
  table.insert(session.windows, win_kept)
  vim.schedule(function()
    if not vim.api.nvim_win_is_valid(win_kept) then
      return
    end
    if vim.api.nvim_win_is_valid(win) then
      -- The write failed, and with it the quit.
      vim.api.nvim_win_close(win_kept, true)
      return
    end
    vim.api.nvim_set_current_win(win_kept)
    M.exit(false)
  end)
end

---Notice ZZ while a review is open, without mapping it: QuitPre says a window
---is being quit, the two keys before it say by what.
local function exit_keys_watch()
  local before, last = "", ""
  vim.on_key(function(key)
    before, last = last, key
  end, exit_keys_ns)
  exit_keys_augroup = vim.api.nvim_create_augroup("fathom_exit_keys", { clear = true })
  vim.api.nvim_create_autocmd("QuitPre", {
    group = exit_keys_augroup,
    callback = function()
      if before == "Z" and last == "Z" then
        before, last = "", ""
        exit_zz()
      end
    end,
  })
end

local function exit_keys_unwatch()
  vim.on_key(nil, exit_keys_ns)
  if exit_keys_augroup then
    vim.api.nvim_del_augroup_by_id(exit_keys_augroup)
    exit_keys_augroup = nil
  end
end

---@type table|nil the <CR> command-line mapping in place before the review
local saved_enter = nil

local function map_enter()
  if saved_enter ~= nil then
    return
  end
  exit_keys_watch()
  local existing = vim.fn.maparg("<CR>", "c", false, true)
  saved_enter = next(existing) and existing or false
  vim.keymap.set("c", "<CR>", M.cmdline_enter, { expr = true, desc = "fathom.nvim: :q and :wq finish the review" })
end

local function unmap_enter()
  if saved_enter == nil then
    return
  end
  exit_keys_unwatch()
  pcall(vim.keymap.del, "c", "<CR>")
  if saved_enter then
    vim.fn.mapset("c", false, saved_enter)
  end
  saved_enter = nil
end

-- A local review maps :q and :wq the same way.
M._enter_map = map_enter
M._enter_unmap = unmap_enter

local function reset_review_state()
  unmap_enter()
  pcall(function()
    require("fathom.ui.thread").close()
    require("fathom.ui.signs").clear_all()
  end)
  focus.set(nil)
  require("fathom.reviewed").reset()
end

---Codediff tabs open now, so a new one can be told apart from them.
---@return table<integer, boolean>
local function codediff_tabs()
  local diff_tab = require("fathom.diff_tab")
  local tabs = {}
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if diff_tab.session(tab) then
      tabs[tab] = true
    end
  end
  return tabs
end

---The codediff tab that is not in `existing`, once it exists.
---@param existing table<integer, boolean>
---@return integer|nil
local function wait_for_review_tab(existing)
  local co = coroutine.running()
  local diff_tab = require("fathom.diff_tab")
  local deadline = vim.uv.now() + 15000
  local function find()
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      if not existing[tab] and diff_tab.session(tab) then
        return tab
      end
    end
  end
  local function poll()
    local tab = find()
    if tab or vim.uv.now() > deadline then
      coroutine.resume(co, tab)
    else
      vim.defer_fn(poll, 20)
    end
  end
  vim.schedule(poll)
  return coroutine.yield()
end

---Wait until the command-line window (q:) is closed: no tab can be opened,
---closed or entered while it is up. In a coroutine.
local function cmdwin_wait()
  local co = coroutine.running()
  while vim.fn.getcmdwintype() ~= "" do
    vim.defer_fn(function()
      coroutine.resume(co)
    end, 50)
    coroutine.yield()
  end
end

---Open codediff on `head` against `base` in `worktree`, in a tab of its own.
---Runs in a coroutine; the current tab and every working directory are left
---as they were.
---@param worktree string
---@param head string
---@param base string
---@return integer|nil tab
local function open_review_tab(worktree, head, base)
  local origin_tab = vim.api.nvim_get_current_tabpage()
  local existing = codediff_tabs()
  existing[origin_tab] = true
  cmdwin_wait()
  -- codediff finds the repository from the current buffer's file, and the
  -- buffer :Fathom was called from may be outside it: start from a blank tab,
  -- with a directory of its own.
  vim.cmd("tabnew")
  local scratch_tab = vim.api.nvim_get_current_tabpage()
  vim.cmd.tcd(vim.fn.fnameescape(worktree))
  require("fathom").open_branch(head, base, { session = false })
  -- codediff opens its tab once git answers.
  local tab = wait_for_review_tab(existing)
  cmdwin_wait()
  if tab and not vim.api.nvim_tabpage_is_valid(tab) then
    tab = nil
  end
  if vim.api.nvim_tabpage_is_valid(scratch_tab) and scratch_tab ~= tab then
    vim.cmd("noautocmd " .. vim.api.nvim_tabpage_get_number(scratch_tab) .. "tabclose")
  end
  if tab then
    require("fathom.keymaps").native_keys_keep(tab)
    in_tab(tab, function()
      vim.cmd.tcd(vim.fn.fnameescape(worktree))
    end)
  end
  return tab
end

---What the PR head moving says: "#18 moved 2 commits ahead", how to move
---the review forward, and that not moving keeps the commit read. A rewritten
---head is followed by plain :Fathom forward unless the worktree has commits
---of its own (`own`); only then is `force` named.
---@param number integer
---@param moved { oid: string, count: integer|nil, rewritten: boolean, own: boolean|nil }
---@param pinned string the commit the review is on
---@param key string|nil the forward key, when mapped
---@return string
function M.moved_message(number, moved, pinned, key)
  local how = key and (key .. " or :Fathom forward") or ":Fathom forward"
  local keep = string.format("or keep reviewing %s", pinned:sub(1, 7))
  if moved.rewritten and moved.own then
    return string.format(
      "#%d was rewritten (now %s) and the worktree has commits of its own; :Fathom forward force moves the review to it and takes them off the branch, %s",
      number,
      moved.oid:sub(1, 7),
      keep
    )
  end
  if moved.rewritten then
    return string.format("#%d was rewritten (now %s); %s moves the review to it, %s", number, moved.oid:sub(1, 7), how, keep)
  end
  if not moved.count then
    return string.format("#%d moved to %s; %s moves the review to it, %s", number, moved.oid:sub(1, 7), how, keep)
  end
  return string.format(
    "#%d moved %d commit%s ahead; %s moves the review to it, %s",
    number,
    moved.count,
    moved.count == 1 and "" or "s",
    how,
    keep
  )
end

---The forward key from the config, nil when it is off.
---@return string|nil
local function forward_key()
  local key = (config.get().keymaps or {}).forward
  return type(key) == "string" and key ~= "" and key or nil
end

---Record and announce a PR head past the one the review is pinned to: how
---many commits ahead, or rewritten when neither commit contains the other.
---A PR head the review's commit already contains (the worktree has commits
---GitHub does not) is recorded but not announced. Local git only.
---@param session FathomPrSession
---@param oid string
local function pr_moved_notify(session, oid)
  session.pr_oid_remote = oid
  local pinned = session.pr_oid
  git.git_run(session.worktree, { "merge-base", "--is-ancestor", oid, pinned }, nil, function(not_behind)
    if M.session ~= session or session.pr_oid_remote ~= oid then
      return
    end
    if not not_behind then
      return
    end
    git.git_run(session.worktree, { "rev-list", "--count", pinned .. ".." .. oid }, nil, function(count_err, stdout)
      if M.session ~= session or session.pr_oid_remote ~= oid then
        return
      end
      git.git_run(session.worktree, { "merge-base", "--is-ancestor", pinned, oid }, nil, function(not_ancestor)
        if M.session ~= session or session.pr_oid_remote ~= oid then
          return
        end
        if not not_ancestor then
          -- GitHub's PR head contains the review's commit.
          session.worktree_commits_own = false
        end
        local count = not count_err and tonumber(vim.trim(stdout or "")) or nil
        local rewritten = not_ancestor ~= nil
        session.pr_moved = { oid = oid, count = count, rewritten = rewritten, own = rewritten and session.worktree_commits_own == true }
        notify(M.moved_message(session.number, session.pr_moved, pinned, forward_key()))
      end)
    end)
  end)
end

---Fetch for a first open, with no cache to name base and head. gh gets a
---short wait (pr.first_open_wait_ms) to name them; if it does, the fetch is
---exactly the PR head, the base and the head branch. If not, the PR head and
---the remote's default branch, never every branch; a different base named
---later reopens the diff (_refresh_apply). In a coroutine.
---@param repo FathomPrRepo
---@param number integer
---@param refresh FathomPrRefresh
---@return FathomPrNames
function M._names_first_open(repo, number, refresh)
  M._refresh_wait(refresh, M.first_open_wait_ms())
  local answered = names_of(refresh.snapshot)
  local fetch_names = answered or { head = "", base = base_default(repo) }
  local err = await(pr_fetch, repo, number, fetch_names, base_oid_of(refresh.snapshot))
  if err then
    fail(err)
  end
  if answered then
    return answered
  end
  -- gh may have answered during the fetch; its names win when their refs are here.
  answered = names_of(refresh.snapshot)
  if answered and local_pr_oid(repo, number, answered, base_oid_of(refresh.snapshot)) then
    return answered
  end
  return names_guess(repo, number, fetch_names.base)
end

-- How many commits the picker of a merged PR lists; fewer when nothing says
-- where the PR began, since older ones are then not the PR's.
local BASE_COMMITS_LIMIT = 200
local BASE_COMMITS_LIMIT_GUESS = 50

---The commit a review's old side starts from, and the one the whole PR does.
---They differ only for a merged PR, where a picker over its commits asks; its
---choice is nil when the picker was closed. In a coroutine.
---@param repo FathomPrRepo
---@param number integer
---@param base_ref string
---@param base string the branch, as the picker names it
---@param pr_oid string
---@param snapshot fathom.Cache|nil
---@return string|nil base_shown
---@return string|nil base_whole
---@return boolean merged
local function base_choose(repo, number, base_ref, base, pr_oid, snapshot)
  local base_oid = snapshot and snapshot.base_oid or nil
  local whole, contained = await(pr_base.find, repo.root, base_ref, pr_oid, base_oid)
  if not contained and not (snapshot and snapshot.state == "MERGED") then
    return whole, whole, false
  end
  local repository = require("fathom.repo")
  local revisions = { "--first-parent", whole and (whole .. ".." .. pr_oid) or pr_oid }
  local limit = whole and BASE_COMMITS_LIMIT or BASE_COMMITS_LIMIT_GUESS
  local commits = vim.tbl_filter(function(commit)
    return commit.hash ~= pr_oid
  end, repository.commits_list(repo.root, limit, revisions))
  local title = string.format("#%d is already merged into %s: compare against", number, base)
  if not whole and #commits == 0 then
    fail(string.format("#%d is already merged, and nothing here shows where it began", number))
  end
  local review = require("fathom.core.review").review_load_pr(repo.slug, number)
  progress.stop()
  local picked = await(require("fathom.ui.picker").base_pick, {
    title = title,
    whole = whole and repository.commits_list(repo.root, 1, { whole })[1] or nil,
    commits = commits,
    preferred = review and review.base or nil,
  })
  return picked, whole or picked, true
end

---A review saved on another commit than the one it opens on (the worktree
---got commits, or was reset, since): carry its drafts to that commit as
---:Fathom forward would, marking what cannot be carried outdated. Left alone
---while a submit is recorded. Local git only. In a coroutine.
---@param slug string
---@param number integer
---@param worktree string
---@param commit string the commit the review opens on
---@param base string|nil the commit its old side starts from; old-side drafts made against another are carried to it
---@param base_whole string|nil the commit the whole PR starts from, which a review that recorded no commit was made against
---@return string|nil message when drafts became outdated or the review could not be saved
function M._review_carry_to_head(slug, number, worktree, commit, base, base_whole)
  local core_review = require("fathom.core.review")
  local review = core_review.review_load_pr(slug, number)
  if not review or review.submission then
    return nil
  end
  local base_old = pr_base.is_commit(review.base) and review.base or base_whole
  local base_moved = base ~= nil and base_old ~= nil and base_old ~= base
  if review.commit == commit and not base_moved then
    return nil
  end
  local head_moved = review.commit ~= commit
  local base_diff = nil
  if base_moved then
    local base_err, text = await(git.diff_text, worktree, base_old, base, nil)
    base_diff = text
    for _, draft in ipairs(base_err and review.drafts or {}) do
      -- The old base is gone: nothing says where its lines went.
      if draft.anchor and draft.anchor.line and draft.anchor.side == "LEFT" then
        draft.outdated = true
      end
    end
  end
  local diff_err, diff = await(git.diff_text, worktree, review.commit, commit, nil)
  local result
  if diff_err then
    -- The review's commit is gone: nothing can be carried.
    result = { carried = {}, outdated = {} }
    for _, draft in ipairs(review.drafts) do
      if draft.anchor then
        draft.outdated = true
        table.insert(result.outdated, draft.id)
      end
    end
    review.commit = commit
  else
    result = core_review.review_carry(review, commit, diff, nil, { base_diff = base_diff })
  end
  if not result then
    return nil
  end
  if base then
    review.base = base
  end
  local ok, save_err = core_review.review_save(review)
  if not ok then
    return "Could not save the review: " .. tostring(save_err)
  end
  if #result.outdated == 0 then
    return nil
  end
  if base_moved and not head_moved then
    return string.format(
      "#%d is compared against %s now: %d outdated (fix them on the finish screen before GitHub)",
      number,
      base:sub(1, 7),
      #result.outdated
    )
  end
  return string.format(
    "#%d's review moved to %s, the worktree's commit: %d outdated (fix them on the finish screen before GitHub)",
    number,
    commit:sub(1, 7),
    #result.outdated
  )
end

---The PR head commits seen, each once, the local one first.
---@param oid string
---@param ... table|nil snapshots
---@return string[]
local function heads_seen(oid, ...)
  local heads = { oid }
  local snapshots = vim.F.pack_len(...)
  for index = 1, snapshots.n do
    local snapshot = snapshots[index]
    local head = snapshot and snapshot.head_oid
    if type(head) == "string" and head ~= "" and not vim.tbl_contains(heads, head) then
      table.insert(heads, head)
    end
  end
  return heads
end

---@param repo FathomPrRepo
---@param number integer
---@param opts { prompt_buf: integer|nil, quit_after: boolean, opening: { asking: boolean } }
---@return boolean opened
local function open_pr(repo, number, opts)
  local remote = repo.remote
  local root = M.state_root(repo.url)
  local state = root .. "/pr-" .. number
  local label = "Review #" .. number .. ": "

  -- GitHub first, in the background; nothing below waits on it.
  local refresh = refresh_start(repo, number)
  local cached = cache.cache_read(repo.slug, number)
  local names = names_of(cached)

  -- With a cache and the refs it names, draw now and fetch behind. Else
  -- (first open, or refs gone) wait on the one fetch; a first open gives gh
  -- only a short head start to name the branches (_names_first_open).
  local pr_oid, base_ref = local_pr_oid(repo, number, names, base_oid_of(cached))
  local fetch = nil
  if not pr_oid then
    progress.set(label .. "fetching…")
    if names then
      -- The cache names them but the refs are gone: fetch exactly those.
      local err = await(pr_fetch, repo, number, names, base_oid_of(cached))
      if err then
        fail(err)
      end
    else
      names = M._names_first_open(repo, number, refresh)
    end
    pr_oid, base_ref = local_pr_oid(repo, number, names, base_oid_of(refresh.snapshot or cached))
    if not pr_oid then
      fail(string.format("Could not find the head of #%d and %s/%s after fetching", number, remote, names.base))
    end
  else
    fetch = M._fetch_behind_start(repo, number, names, base_oid_of(cached))
  end
  ---@cast names FathomPrNames
  ---@cast base_ref string

  opts.opening.asking = true
  local base_shown, base_whole, merged = base_choose(repo, number, base_ref, names.base, pr_oid, refresh.snapshot or cached)
  if M.opening ~= opts.opening then
    return false
  end
  opts.opening.asking = false
  if merged and not base_shown then
    return false
  end

  local snapshot_now = refresh.snapshot or cached
  local names_now = names_of(snapshot_now)
  if names_now and names_now.head == names.head and names_now.base == names.base then
    -- GitHub answered meanwhile, and says whose branch it is.
    names = names_now
  end
  local heads = heads_seen(pr_oid, cached, refresh.snapshot)
  local facts = { names = names, heads = heads, base_ref = base_ref, base_whole = base_whole }
  local recorded = read_line(state .. "/worktree")
  local worktree, head = worktree_ensure(repo, number, facts, recorded)
  if vim.fn.isdirectory(worktree) == 0 then
    fail("No checkout for " .. head)
  end
  if M.agent_running(worktree) then
    fail("A Claude session is still running in " .. worktree .. "; stop it first")
  end
  local edits = edit_count_async(worktree)
  local resuming = same_path(recorded, worktree)
  -- On first open, changes already there would get mixed into yours.
  if not resuming and edits > 0 then
    fail(worktree .. " has uncommitted changes; commit or stash them first")
  end
  -- A paused review resumes until it is abandoned on the finish screen.
  local counts = M.counts(repo.slug, number, state, { skip_edits = true })
  counts.edits = resuming and edits or 0
  if has_work(counts) then
    notify("Resuming #" .. number .. ": " .. M.describe(counts))
  end
  local ahead_behind = must({ "git", "-C", worktree, "rev-list", "--left-right", "--count", pr_branch.head_ref(remote, number) .. "...HEAD" })
  local behind, ahead = ahead_behind:match("(%d+)%s+(%d+)")
  if behind ~= "0" or ahead ~= "0" then
    notify(string.format("%s in %s is %s ahead, %s behind the PR head", head, worktree, ahead, behind), vim.log.levels.WARN)
  end
  -- The review is pinned to the commit on screen: the worktree's HEAD. A
  -- local PR ref past it (a kept worktree, an earlier fetch) is a moved head.
  local pr_oid_local = pr_oid
  local head_err, worktree_oid = await(git.rev_parse, worktree, "HEAD")
  if head_err then
    fail(head_err)
  end
  pr_oid = worktree_oid
  local pr_oid_remote = nil
  if behind ~= "0" then
    pr_oid_remote = pr_oid_local
  end
  -- Commits of the worktree's own: the review's commit is in no PR head seen
  -- (the local PR ref, or the head a pull last recorded, which still names
  -- it when the ref was already moved by a force-push fetched elsewhere).
  local worktree_commits_own = ahead ~= "0"
  for _, seen in ipairs({ cached or false, refresh.snapshot or false }) do
    if seen and seen.head_oid == worktree_oid then
      worktree_commits_own = false
    end
  end

  vim.fn.mkdir(state, "p")
  vim.fn.writefile({ worktree }, state .. "/worktree")
  local carry_message = M._review_carry_to_head(repo.slug, number, worktree, pr_oid, base_shown, base_whole)
  if carry_message then
    notify(carry_message, vim.log.levels.WARN)
  end
  progress.stop()

  local snapshot = refresh.snapshot or cached
  focus.set(focus.parse_body(snapshot and snapshot.body or ""))
  require("fathom.reviewed").reset()

  local tab = open_review_tab(worktree, head, base_shown or base_ref)
  if not tab then
    reset_review_state()
    fail("The review of #" .. number .. " did not open")
  end

  map_enter()
  local session = {
    kind = "pr",
    number = number,
    repo = repo,
    title = snapshot and snapshot.title or "",
    head = head,
    state = state,
    worktree = worktree,
    tab = tab,
    prompt_buf = opts.prompt_buf,
    quit_after = opts.quit_after,
    base = base_ref,
    base_name = names.base,
    base_shown = base_shown,
    base_pr = base_whole,
    merged_said = merged,
    snapshot = snapshot,
    pr_oid = pr_oid,
    names = names,
    heads = heads,
    worktree_commits_own = worktree_commits_own,
    refresh_running = not refresh.done,
  }
  M.session = session
  if pr_oid_remote then
    pr_moved_notify(session, pr_oid_remote)
  end
  M.review_windows(session)
  -- Background work that landed while the diff opened applies now; the rest
  -- applies when it lands.
  refresh.on_done = function()
    M._refresh_apply(session, refresh)
  end
  if refresh.done then
    M._refresh_apply(session, refresh)
  end
  if fetch then
    fetch.on_done = function()
      M._fetch_apply(session, fetch)
    end
    if fetch.done then
      M._fetch_apply(session, fetch)
    end
  end
  return true
end

---@class FathomPrFetch
---@field done boolean
---@field err string|nil
---@field oid string|nil the PR head after the fetch
---@field on_done fun()|nil

---The open's fetch, behind a review drawn from local refs. Never waited on;
---`on_done` runs when it lands.
---@param repo FathomPrRepo
---@param number integer
---@param names FathomPrNames|nil nil fetches the PR head alone
---@param base_oid string|nil what GitHub names as the base's commit
---@return FathomPrFetch
function M._fetch_behind_start(repo, number, names, base_oid)
  local fetch = { done = false }
  local function land()
    fetch.done = true
    if fetch.on_done then
      fetch.on_done()
    end
  end
  pr_fetch(repo, number, names, base_oid, function(err)
    if err then
      fetch.err = err
      land()
      return
    end
    git.rev_parse(repo.root, pr_branch.head_ref(repo.remote, number), function(_, oid)
      fetch.oid = oid
      land()
    end)
  end)
  return fetch
end

---Bring a session up to date with a background fetch that landed: a new PR
---head is announced; the review stays on the commit it opened on.
---@param session FathomPrSession
---@param fetch FathomPrFetch
function M._fetch_apply(session, fetch)
  if M.session ~= session then
    return
  end
  if fetch.err then
    session.fetch_error = fetch.err
    return
  end
  if fetch.oid and fetch.oid == session.pr_oid then
    session.worktree_commits_own = false
  end
  if not fetch.oid or fetch.oid == session.pr_oid or fetch.oid == session.pr_oid_remote then
    return
  end
  pr_moved_notify(session, fetch.oid)
end

---Bring a session up to date with a refresh that landed: title and body from
---the new snapshot. A base other than the one the diff was drawn against
---(guessed on a first open) reopens the diff against the right one.
---@param session FathomPrSession
---@param refresh FathomPrRefresh
function M._refresh_apply(session, refresh)
  session.refresh_running = false
  if M.session ~= session then
    return
  end
  -- :Fathom pull asked to hear how this one ends.
  local report = session.pull_report
  session.pull_report = nil
  if refresh.err then
    session.refresh_error = refresh.err
    if report then
      notify(string.format("Could not pull #%d: %s", session.number, refresh.err), vim.log.levels.WARN)
    elseif not session.snapshot then
      notify(string.format("Could not read #%d from GitHub: %s", session.number, refresh.err), vim.log.levels.WARN)
    end
    return
  end
  local previous = session.snapshot
  local snapshot = refresh.snapshot
  session.snapshot = snapshot
  session.refresh_error = nil
  session.refreshed_at = os.time()
  session.title = snapshot.title
  if report then
    notify(string.format("Pulled #%d from GitHub", session.number))
  end
  -- Threads in the diff are drawn from the snapshot.
  pcall(function()
    require("fathom.ui.signs").refresh()
  end)
  if not previous or previous.body ~= snapshot.body then
    -- Applies to the file panel from its next attach (the next open or
    -- :Fathom view reset).
    focus.set(focus.parse_body(snapshot.body))
  end
  if snapshot.state == "MERGED" and not session.merged_said then
    session.merged_said = true
    notify(string.format("#%d is already merged into %s", session.number, snapshot.base))
  end
  session.names = names_of(snapshot) or session.names
  local repo = session.repo
  M._head_fetch_apply(session, snapshot)
  M._head_oid_apply(session, snapshot)
  local base = repo.remote .. "/" .. snapshot.base
  if snapshot.base == "" or base == session.base or snapshot.base == session.base_name then
    return
  end
  if session.base_next and session.base_next.ref == base then
    return
  end
  local base_next = { ref = base, name = snapshot.base, oid = snapshot.base_oid }
  session.base_next = base_next
  local refspec = string.format("+refs/heads/%s:refs/remotes/%s/%s", snapshot.base, repo.remote, snapshot.base)
  git.fetch(repo.root, repo.remote, { refspec }, { timeout = M.FETCH_TIMEOUT_MS }, function(err)
    if M.session ~= session or session.base_next ~= base_next then
      return
    end
    if err then
      -- The next pull tries again.
      session.base_next = nil
      notify("Could not fetch " .. snapshot.base .. ": " .. err, vim.log.levels.WARN)
      return
    end
    notify(string.format("#%d merges into %s; the diff reopens against it once you are in it and not typing", session.number, snapshot.base))
    M._reopen_when_idle(session)
  end)
end

---Compare the review with the base GitHub named (session.base_next): carry its
---old-side drafts there and show the diff. In a coroutine.
---@param session FathomPrSession
local function base_next_apply(session)
  local base_next = session.base_next
  local commit = await(pr_base.find, session.worktree, base_next.ref, session.pr_oid, base_next.oid)
  if M.session ~= session or session.base_next ~= base_next then
    return
  end
  local shown = session.base_shown
  session.base_next = nil
  session.base, session.base_name = base_next.ref, base_next.name
  session.base_shown, session.base_pr = commit, commit
  local message = M._review_carry_to_head(session.repo.slug, session.number, session.worktree, session.pr_oid, commit, shown)
  if message then
    notify(message, vim.log.levels.WARN)
  end
end

---Whether `win` is a float of fathom's: a comment being written, the finish
---screen, the overview, a thread, the key list.
---@param win integer
---@return boolean
local function win_is_fathom_float(win)
  if vim.api.nvim_win_get_config(win).relative == "" then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  return vim.bo[buf].filetype:match("^fathom") ~= nil or vim.api.nvim_buf_get_name(buf):match("^fathom://") ~= nil
end

---Whether the review's tab has a float of fathom's open, or the cursor is in
---any float. Closing the tab would close it, with what is written in it.
---@param session FathomPrSession
---@return boolean
local function review_float_open(session)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(session.tab)) do
    if win_is_fathom_float(win) then
      return true
    end
  end
  return vim.api.nvim_win_get_config(0).relative ~= ""
end

---Whether the review's tab can be replaced without getting in your way: it is
---current, in Normal mode with nothing pending, and has no float open.
---@param session FathomPrSession
---@return boolean
local function review_idle(session)
  local mode = vim.api.nvim_get_mode()
  return vim.api.nvim_get_current_tabpage() == session.tab
    and mode.mode == "n"
    and not mode.blocking
    and vim.fn.getcmdwintype() == ""
    and vim.fn.reg_recording() == ""
    and not session.forward_running
    and not session.view_reopening
    and not review_float_open(session)
end

---Reopen the review's diff, which you did not ask for just now, as soon as it
---does not take the cursor, a comment or a half-typed command from you. Waits
---as long as that takes, or until the review closes.
---@param session FathomPrSession
function M._reopen_when_idle(session)
  if session.reopen_waiting then
    return
  end
  session.reopen_waiting = true
  local reopen_keys_ns = vim.api.nvim_create_namespace("")
  local key_last = vim.uv.now()
  vim.on_key(function()
    key_last = vim.uv.now()
  end, reopen_keys_ns)
  local function poll()
    if M.session ~= session then
      vim.on_key(nil, reopen_keys_ns)
      return
    end
    if vim.uv.now() - key_last < M.REOPEN_IDLE_MS or not review_idle(session) then
      vim.defer_fn(poll, M.REOPEN_POLL_MS)
      return
    end
    vim.on_key(nil, reopen_keys_ns)
    session.reopen_waiting = nil
    M.reset_view()
  end
  poll()
end

---Read the PR from GitHub again in the background (R in the overview) and
---apply it like the open's refresh. Does nothing while one is running.
---@param session FathomPrSession
---@return boolean started
function M.refresh(session)
  if session.refresh_running or M.session ~= session then
    return false
  end
  session.refresh_running = true
  local refresh = refresh_start(session.repo, session.number)
  refresh.on_done = function()
    M._refresh_apply(session, refresh)
  end
  if refresh.done then
    M._refresh_apply(session, refresh)
  end
  return true
end

---Pull the open PR review from GitHub in the background, as R in the
---overview does (:Fathom pull, the pull key): the cache, the freshness, and a
---moved head announced as usual. Says when it lands or why it failed; a pull
---already running reports instead of starting a second.
---@return boolean started false outside a PR review
function M.pull()
  local session = M.session
  if not session then
    notify("Not in a pull request review", vim.log.levels.WARN)
    return false
  end
  session.pull_report = true
  if session.refresh_running then
    return true
  end
  M.refresh(session)
  return true
end

---A pull that names a PR head other than the review's commit and the moved
---head already announced: fetch the PR head in the background, then announce
---it as a background fetch would (_fetch_apply).
---@param session FathomPrSession
---@param snapshot fathom.Cache
function M._head_oid_apply(session, snapshot)
  local oid = type(snapshot.head_oid) == "string" and snapshot.head_oid or ""
  if oid ~= "" and oid == session.pr_oid then
    session.worktree_commits_own = false
  end
  if oid == "" or oid == session.pr_oid or oid == session.pr_oid_remote or oid == session.head_oid_fetching then
    return
  end
  session.head_oid_fetching = oid
  local fetch = M._fetch_behind_start(session.repo, session.number, nil)
  fetch.on_done = function()
    if session.head_oid_fetching == oid then
      session.head_oid_fetching = nil
    end
    M._fetch_apply(session, fetch)
  end
end

---A head branch gh named after the open (a late answer on a first open) that
---was not fetched: fetch it in the background, and when the worktree's
---branch tracks nothing or only the PR ref (created as pr-<n> for want of a
---name, or before the head branch was here), make it track the head branch.
---Not for a fork's branch: one here of the same name is someone else's. Runs
---once per session.
---@param session FathomPrSession
---@param snapshot fathom.Cache
function M._head_fetch_apply(session, snapshot)
  local head = type(snapshot.head) == "string" and snapshot.head or ""
  if head == "" or head == snapshot.base or session.head_fetch_started or snapshot.is_cross_repository ~= false then
    return
  end
  if session.head ~= head and session.head ~= pr_branch.name_own(session.number) then
    return
  end
  session.head_fetch_started = true
  local repo = session.repo
  local tracking = repo.remote .. "/" .. head
  local function upstream_set()
    git.rev_parse(repo.root, tracking, function(err)
      if err or M.session ~= session then
        return
      end
      local branch = session.head
      git.git_run(session.worktree, { "rev-parse", "--abbrev-ref", branch .. "@{upstream}" }, nil, function(no_upstream, stdout)
        local upstream = vim.trim(stdout or "")
        local pr_ref = repo.remote .. "/pr/" .. session.number
        if M.session ~= session or (not no_upstream and upstream ~= pr_ref) then
          return
        end
        git.git_run(session.worktree, { "branch", "--quiet", "--set-upstream-to=" .. tracking, branch }, nil, function() end)
      end)
    end)
  end
  git.rev_parse(repo.root, tracking, function(missing)
    if M.session ~= session then
      return
    end
    if not missing then
      upstream_set()
      return
    end
    local refspec = string.format("+refs/heads/%s*:refs/remotes/%s/%s*", head, repo.remote, head)
    git.fetch(repo.root, repo.remote, { refspec }, { timeout = M.FETCH_TIMEOUT_MS }, function(err)
      if M.session ~= session then
        return
      end
      if err then
        session.fetch_error = err
        return
      end
      upstream_set()
    end)
  end)
end

---Fetch, find or create the worktree, and refresh the cache for a PR,
---without drawing anything (`fathom prefetch`, headless). Unlike an open it
---waits for GitHub, so the worktree gets the real branch name.
---@param arg string `18`, `#18` or `owner/repo#18`
---@param callback fun(err: string|nil, result: { worktree: string, branch: string, cache_error: string|nil }|nil)
function M.prefetch(arg, callback)
  local spec, spec_err = M.parse_spec(arg)
  if not spec then
    vim.schedule(function()
      callback(spec_err or "prefetch needs a pull request")
    end)
    return
  end
  spawn(function()
    local repo = resolve_repo(spec.slug)
    local refresh = refresh_start(repo, spec.number)
    if not refresh.done then
      local co = coroutine.running()
      refresh.on_done = function()
        coroutine.resume(co)
      end
      coroutine.yield()
    end
    local names = names_of(refresh.snapshot) or names_of(cache.cache_read(repo.slug, spec.number))
    local base = names and names.base or base_default(repo)
    local base_oid = base_oid_of(refresh.snapshot)
    local err = await(pr_fetch, repo, spec.number, names or { head = "", base = base }, base_oid)
    if err then
      fail(err)
    end
    names = names or names_guess(repo, spec.number, base)
    local head_oid, base_ref = local_pr_oid(repo, spec.number, names, base_oid)
    if not head_oid or not base_ref then
      fail(string.format("Could not find the head of #%d and %s/%s after fetching", spec.number, repo.remote, names.base))
    end
    local base_whole = await(pr_base.find, repo.root, base_ref, head_oid, base_oid)
    local facts = { names = names, heads = heads_seen(head_oid, refresh.snapshot), base_ref = base_ref, base_whole = base_whole }
    local recorded = read_line(M.state_root(repo.url) .. "/pr-" .. spec.number .. "/worktree")
    local worktree, branch = worktree_ensure(repo, spec.number, facts, recorded)
    progress.stop()
    callback(nil, { worktree = worktree, branch = branch, cache_error = refresh.err })
  end, function(msg)
    callback(msg)
  end)
end

---The buffer :Fathom was called from, when it is a file. The finish screen
---offers it as the agent prompt only when agent.agent_detect names its agent.
---@return integer|nil
local function prompt_buffer()
  local buf = vim.api.nvim_get_current_buf()
  if vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) ~= "" then
    return buf
  end
  return nil
end

local setup_done = false

local function setup()
  if setup_done then
    return
  end
  setup_done = true
  vim.api.nvim_create_autocmd("TabClosed", {
    group = vim.api.nvim_create_augroup("fathom_pr", { clear = true }),
    callback = function()
      if M.session and not vim.api.nvim_tabpage_is_valid(M.session.tab) then
        M.session = nil
        reset_review_state()
      end
    end,
  })
end

---The open review: the PR review, else the local review.
---@return table|nil
local function session_active()
  return M.session or require("fathom.review_local").session
end

---True in a window of the review tab (a PR's or a local one), outside
---floats (the comment popup and the finish screen keep :q and :wq).
---@return boolean
function M.in_review()
  local session = session_active()
  return session ~= nil
    and vim.api.nvim_get_current_tabpage() == session.tab
    and vim.api.nvim_win_get_config(0).relative == ""
end

---Whether an open is under way that another must wait for; says so. One that
---only asks something gives way.
---@return boolean
function M.opening_blocks()
  if not M.opening then
    return false
  end
  if M.opening.asking then
    M.opening = nil
    return false
  end
  notify("A review is already opening", vim.log.levels.WARN)
  return true
end

---Open a PR review: `arg` is nil (pick one), `18`, `#18` or `owner/repo#18`.
---@param arg? string
function M.open(arg)
  setup()
  if M.session and vim.api.nvim_tabpage_is_valid(M.session.tab) then
    vim.api.nvim_set_current_tabpage(M.session.tab)
    notify("Already reviewing #" .. M.session.number .. "; :wqa to finish it first", vim.log.levels.WARN)
    return
  end
  -- One review at a time: drafts and :q go to whichever session is open.
  local local_session = require("fathom.review_local").session
  if local_session and vim.api.nvim_tabpage_is_valid(local_session.tab) then
    vim.api.nvim_set_current_tabpage(local_session.tab)
    notify("Already in a local review; :wqa to finish it first", vim.log.levels.WARN)
    return
  end
  local spec, err = M.parse_spec(arg)
  if err then
    notify(err, vim.log.levels.ERROR)
    return
  end
  if M.opening_blocks() then
    return
  end
  local opening = { asking = false }
  M.opening = opening
  local opts = { prompt_buf = prompt_buffer(), quit_after = vim.v.vim_did_enter == 0, opening = opening }
  spawn(function()
    local repo = resolve_repo(spec and spec.slug)
    opening.asking = spec == nil
    local number = spec and spec.number or pick(repo)
    if M.opening ~= opening then
      return
    end
    opening.asking = false
    local opened = number and open_pr(repo, number, opts)
    if M.opening ~= opening then
      return
    end
    M.opening = nil
    if not opened and opts.quit_after then
      vim.cmd("qa")
    end
  end, function(msg)
    if M.opening == opening then
      M.opening = nil
    end
    notify(msg, vim.log.levels.ERROR)
  end)
end

---Close the review tab and forget the session. Quits Neovim when :Fathom ran
---from the command line.
---@param ended FathomPrSession|nil the session to close; nothing happens when it is not the open one. nil closes the open one
function M.close_session(ended)
  local session = M.session
  if not session or (ended ~= nil and ended ~= session) then
    return
  end
  M.session = nil
  if vim.api.nvim_tabpage_is_valid(session.tab) then
    if #vim.api.nvim_list_tabpages() > 1 then
      vim.api.nvim_set_current_tabpage(session.tab)
      vim.cmd("tabclose")
    end
  end
  require("fathom.diff_tab").session_detach()
  reset_review_state()
  vim.cmd("silent! checktime")
  if session.quit_after then
    vim.cmd("silent! wall")
    vim.cmd("qa")
  end
end

---:wq / :q in the review tab (a PR's or a local one): save if asked, then
---show the finish screen.
---@param write boolean save the file in this window, as :wq does
---@param all boolean|nil save every file, as :wqa does
function M.exit(write, all)
  if M.session and M.session.view_reopening then
    notify("The review is reopening; finish it once the diff shows", vim.log.levels.WARN)
    return
  end
  local session = session_active()
  if not session or vim.api.nvim_get_current_tabpage() ~= session.tab then
    notify("Not in a review", vim.log.levels.WARN)
    return
  end
  if write and all then
    vim.cmd("silent! wall")
  elseif write and vim.bo.buftype == "" then
    vim.cmd("silent! update")
  end
  local unsaved = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buf].modified and vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) ~= "" then
      table.insert(unsaved, vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":~:."))
    end
  end
  if #unsaved > 0 then
    notify("Unsaved changes in " .. table.concat(unsaved, ", ") .. " (:wqa saves them, :qa! drops them)", vim.log.levels.ERROR)
    return
  end
  require("fathom.ui.finish").open(session)
end

-- Moving the review forward ------------------------------------------------------

---Files under `dir` with changes that are only in a buffer.
---@param dir string
---@return string[] names, as shown to the user
local function files_unsaved(dir)
  local root = (vim.uv.fs_realpath(dir) or dir) .. "/"
  local names = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.bo[buf].modified and vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) or ""
    local parent = name ~= "" and vim.fs.dirname(name) or ""
    if name ~= "" and ((vim.uv.fs_realpath(parent) or parent) .. "/"):sub(1, #root) == root then
      table.insert(names, vim.fn.fnamemodify(name, ":~:."))
    end
  end
  return names
end

---End a :Fathom forward that would leave a buffer's changes on top of a file
---from another commit.
---@param worktree string
local function forward_unsaved_check(worktree)
  local unsaved = files_unsaved(worktree)
  if #unsaved > 0 then
    fail("Unsaved changes in " .. table.concat(unsaved, ", ") .. "; write and commit them, or undo them, before moving the review")
  end
end

---Move the review to the PR's new head (:Fathom forward): carry every draft
---from the review's commit to the new head with `git diff pinned new` (and
---old-side lines with the diff between the two merge bases with the base,
---when the base moved), mark the rest outdated with their old anchors, move
---the worktree to the new head, and reopen the diff there. Local only.
---Refused while the worktree has unsaved or uncommitted changes, is not on
---the review's branch and commit, has an untracked file where the new head
---has one, or a submit is recorded. A head that does not contain the
---review's commit (rewritten) is followed with `git reset --keep`; that
---needs `force` only when the worktree has commits of its own
---(session.worktree_commits_own), which the reset takes off the branch.
---@param arg string|nil "force"
function M.forward(arg)
  local session = M.session
  if not session then
    notify("Not in a pull request review", vim.log.levels.WARN)
    return
  end
  if arg ~= nil and arg ~= "" and arg ~= "force" then
    notify("Unknown forward option: " .. arg .. " (try :Fathom forward force)", vim.log.levels.ERROR)
    return
  end
  if session.forward_running then
    return
  end
  if session.view_reopening then
    notify("The review is reopening; move it once the diff shows", vim.log.levels.WARN)
    return
  end
  if review_float_open(session) then
    notify("Close the window over the diff first, then :Fathom forward", vim.log.levels.WARN)
    return
  end
  local force = arg == "force"
  session.forward_running = true
  local function done()
    session.forward_running = nil
  end
  spawn(function()
    local repo, worktree, number = session.repo, session.worktree, session.number
    local pinned = session.pr_oid
    local _, new = await(git.rev_parse, repo.root, pr_branch.head_ref(repo.remote, number))
    if not new then
      fail(string.format("The head of #%d was never fetched; :Fathom pull, then try again", number))
    end
    if new == pinned then
      done()
      notify(string.format("#%d is still at %s, the commit this review is on", number, pinned:sub(1, 7)))
      return
    end
    local head_err, worktree_head = await(git.rev_parse, worktree, "HEAD")
    if head_err or worktree_head ~= pinned then
      fail(string.format("%s is not at %s, the commit this review is on; move it back first", worktree, pinned:sub(1, 7)))
    end
    local _, branch = await(git.git_run, worktree, { "symbolic-ref", "--quiet", "--short", "HEAD" }, nil)
    branch = vim.trim(branch or "")
    if branch ~= session.head then
      fail(string.format(
        "%s has %s checked out, not %s, the branch this review is on; switch back first",
        worktree,
        branch ~= "" and branch or "no branch",
        session.head
      ))
    end
    -- Moving the review moves this branch, so it has to be the PR's.
    local facts = { names = session.names, heads = session.heads, base_ref = session.base, base_whole = session.base_pr }
    if not branch_belongs(repo, number, session.head, pinned, facts) then
      fail(string.format(
        "The branch %s is not known to be #%d's, so it is not moved; finish this review and open #%d again to review it on a branch of its own",
        session.head,
        number,
        number
      ))
    end
    forward_unsaved_check(worktree)
    if edit_count_async(worktree) > 0 then
      fail(string.format(
        "%s has uncommitted changes; moving the review would carry them onto %s, a commit they were not made on. Commit or stash them first",
        worktree,
        new:sub(1, 7)
      ))
    end
    local core_review = require("fathom.core.review")
    local saved, saved_err = core_review.review_load_pr(repo.slug, number)
    if saved_err then
      fail("Could not read the review: " .. saved_err)
    end
    local submission = saved and saved.submission
    if submission and submission.state == "submitting" then
      fail("A submit to GitHub was interrupted; resume it on the finish screen before moving the review")
    end
    if submission and submission.state == "done" then
      fail("This review was submitted to GitHub; <leader>x on the finish screen archives it")
    end
    local not_ancestor = await(git.git_run, worktree, { "merge-base", "--is-ancestor", pinned, new }, nil)
    -- A rewritten head is safe to follow (reset --keep) when the worktree has
    -- no commits of its own; else the reset takes them off the branch.
    if not_ancestor and not force and session.worktree_commits_own then
      fail(string.format(
        "#%d no longer contains %s and %s has commits of its own; :Fathom forward force resets %s to %s, taking them off the branch",
        number,
        pinned:sub(1, 7),
        worktree,
        session.head,
        new:sub(1, 7)
      ))
    end
    -- From the review's own commit: the same as pinned once the open carried it.
    local from = saved and saved.commit or pinned
    local diff_err, head_diff = await(git.diff_text, worktree, from, new, nil)
    if diff_err then
      fail("Could not read the new commits: " .. diff_err)
    end
    local base_diff = nil
    local snapshot = session.snapshot
    local base_whole = await(pr_base.find, worktree, session.base, new, snapshot and snapshot.base_oid or nil)
    -- A commit picked to compare against stays, while the new head has it.
    local base_new = base_whole
    if session.base_shown ~= session.base_pr then
      local gone = await(git.git_run, worktree, { "merge-base", "--is-ancestor", session.base_shown, new }, nil)
      base_new = gone and base_whole or session.base_shown
    end
    local base_old = saved and pr_base.is_commit(saved.base) and saved.base or session.base_shown
    if base_old and base_new and base_old ~= base_new then
      local base_err, text = await(git.diff_text, worktree, base_old, base_new, nil)
      if base_err then
        fail("Could not read how the base moved: " .. base_err)
      end
      base_diff = text
    end

    local review = saved
      or core_review.review_new({ repo = repo.slug, pr = number, commit = pinned, base = base_new or session.base, head = session.head })
    if not review then
      fail("Could not start a review for #" .. number)
    end
    local result, carry_err = core_review.review_carry(review, new, head_diff, nil, { base_diff = base_diff })
    if not result then
      fail("Could not move the drafts: " .. tostring(carry_err))
    end

    local blocked_err, blocked = await(git.untracked_in_the_way, worktree, pinned, new)
    if blocked_err or #blocked > 0 then
      fail(blocked_err or string.format(
        "%s of #%d would replace %s in %s, which git does not track; move %s away first",
        new:sub(1, 7),
        number,
        table.concat(vim.list_slice(blocked, 1, 5), ", ") .. (#blocked > 5 and string.format(" and %d more", #blocked - 5) or ""),
        worktree,
        #blocked == 1 and "it" or "them"
      ))
    end
    -- Again: you may have typed while git answered.
    forward_unsaved_check(worktree)
    if M.session ~= session then
      done()
      return
    end
    if review_float_open(session) then
      fail("A window opened over the diff while the review was being moved; close it, then :Fathom forward again")
    end
    if not_ancestor then
      must({ "git", "-C", worktree, "reset", "--keep", "--quiet", new })
    else
      must({ "git", "-C", worktree, "merge", "--ff-only", "--no-overwrite-ignore", "--quiet", new })
    end
    if saved then
      review.base = base_new or review.base
      local ok, save_err = core_review.review_save(review)
      if not ok then
        notify("Could not save the review: " .. tostring(save_err), vim.log.levels.WARN)
      end
    end
    session.pr_oid = new
    table.insert(session.heads, 1, new)
    session.base_shown, session.base_pr = base_new, base_whole
    session.pr_oid_remote = nil
    session.pr_moved = nil
    session.worktree_commits_own = false
    session.move_pending = nil
    done()
    local outdated = #result.outdated
    notify(string.format(
      "Moved #%d to %s: %d draft%s carried%s",
      number,
      new:sub(1, 7),
      #result.carried,
      #result.carried == 1 and "" or "s",
      outdated > 0 and string.format(", %d outdated (fix on the finish screen before GitHub)", outdated) or ""
    ))
    vim.cmd("silent! checktime")
    if M.session ~= session then
      return
    end
    if review_idle(session) then
      M.reset_view()
      return
    end
    M._reopen_when_idle(session)
  end, function(msg)
    done()
    notify(msg, vim.log.levels.ERROR)
  end)
end

---Put the draft picked with <leader>m on the finish screen on the cursor line, or
---on `range` (:'<,'>Fathom move). This is how an outdated draft is fixed.
---In a PR review or a local one.
---@param range { [1]: integer, [2]: integer }|nil first and last line
function M.draft_move(range)
  local drafts = require("fathom.drafts")
  local session = session_active()
  if not session then
    notify("Not in a review", vim.log.levels.WARN)
    return
  end
  local pending = session.move_pending
  if not pending then
    notify("Nothing to move: press <leader>m on a draft on the finish screen first", vim.log.levels.WARN)
    return
  end
  local diff_tab = require("fathom.diff_tab")
  local file, line, side = diff_tab.cursor_position()
  if not file or not line then
    notify("Put the cursor on a line of the diff first", vim.log.levels.WARN)
    return
  end
  local first, last = line, line
  if range then
    first, last = math.min(range[1], range[2]), math.max(range[1], range[2])
  end
  local anchor, refusal = drafts.anchor_at_lines(file, side, first, last, drafts.target_of(session))
  if not anchor then
    notify(tostring(refusal), vim.log.levels.WARN)
    return
  end
  local moved, move_err = drafts.draft_move(pending.id, anchor, drafts.target_of(session))
  if not moved then
    if move_err and move_err:match("^no draft") then
      session.move_pending = nil
      notify("That draft is gone", vim.log.levels.WARN)
      return
    end
    notify("Could not move the draft: " .. tostring(move_err), vim.log.levels.WARN)
    return
  end
  session.move_pending = nil
  pcall(function()
    require("fathom.ui.signs").refresh()
  end)
  notify(string.format("Moved the draft to %s:%d", file, first))
end

---@class FathomPrArchiveItem
---@field path string the archived file
---@field label string what the picker shows

---The archive file name stem of a review: "pr-<n>" for a PR, else the local
---review's file name without ".json".
---@param slug string
---@param which integer|string a PR number, or a stem
---@return string|nil
local function archive_stem(slug, which)
  if type(which) == "number" then
    return "pr-" .. which
  end
  return type(which) == "string" and which ~= "" and which or nil
end

---The archived drafts and reviews of one review (PR `which`, or the local
---review whose file stem is `which`), newest first, labelled for a picker:
---"issue a.txt:4 - first line (deleted 2026-12-11 09:00)" for a draft
---deleted, "review, 3 drafts (archived …)" for a whole review. Files that
---cannot be read, and other reviews' files, are left out.
---@param slug string owner/name
---@param which integer|string
---@return FathomPrArchiveItem[]
function M.restore_items(slug, which)
  local core_review = require("fathom.core.review")
  local stem = archive_stem(slug, which)
  local items = {}
  if not stem then
    return items
  end
  for _, path in ipairs(core_review.review_archive_list(slug)) do
    local name = vim.fs.basename(path)
    local rest = name:sub(#stem + 1)
    local ours = name:sub(1, #stem) == stem
      and (rest:match("^%-draft%-%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d") or rest:match("^%-%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d"))
    if ours then
      local archived = core_review.review_archive_read(path)
      if archived then
        local when = os.date("%Y-%m-%d %H:%M", archived.updated or 0)
        local label
        if archived.archived_draft and archived.drafts[1] then
          local draft = archived.drafts[1]
          local anchor = draft.anchor
          local where = "reply"
          if anchor then
            local old = anchor.side == "LEFT" and "~" or ""
            where = anchor.line and string.format("%s:%s%d", anchor.path, old, anchor.line) or anchor.path
          end
          local first = vim.trim(draft.body):match("^[^\n]*") or ""
          label = string.format("%s %s - %s (deleted %s)", draft.type, where, first, when)
        else
          local count = #archived.drafts
          label = string.format("review, %d draft%s (archived %s)", count, count == 1 and "" or "s", when)
        end
        table.insert(items, { path = path, label = label })
      end
    end
  end
  return items
end

---:Fathom restore: pick a draft deleted (dd on the finish screen, d, :Fathom
---delete), or an archived review, of the review open now (a PR's or a local one), and bring it
---back. A draft joins the live review; a whole review comes back only when
---there is no live one. Not while the finish screen is open: its copy of
---the review would overwrite the restored draft.
function M.restore()
  local session = session_active()
  if not session then
    notify("Open the review first, then :Fathom restore", vim.log.levels.WARN)
    return
  end
  if require("fathom.ui.finish")._current() then
    notify("Close the finish screen (:q) first, then :Fathom restore", vim.log.levels.WARN)
    return
  end
  local name = session.kind == "local" and "the local review" or ("#" .. session.number)
  local which = session.number
  local slug = session.repo.slug
  if session.kind == "local" then
    local path = require("fathom.core.storage").review_local_path(session.target.repo, session.target.key)
    which = path and vim.fn.fnamemodify(path, ":t:r") or nil
    slug = session.target.repo
  end
  local items = M.restore_items(slug, which)
  if #items == 0 then
    notify("Nothing archived for " .. name)
    return
  end
  vim.ui.select(items, {
    prompt = "Restore into " .. name,
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if not choice or session_active() ~= session then
      return
    end
    local restored, err = require("fathom.core.review").review_restore(choice.path)
    if not restored then
      notify("Could not restore it: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    pcall(function()
      require("fathom.ui.signs").refresh()
    end)
    notify("Restored " .. choice.label)
  end)
end

local resetting = false

---Let go of codediff's session for a review tab that was closed without
---autocmds (reset_view). codediff's cleanup deletes the session's revision
---buffers unless another session has recorded them as its own. The new
---review tab reuses a revision buffer by name (same commit, same path) and
---shows it before its session records it; deleting it then closes that pane,
---and closing a pane ends the new diff. A buffer still shown in a window is
---left to the tab that shows it.
---@param tab integer the closed tab
function M._review_tab_release(tab)
  local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
  if not ok then
    return
  end
  local diff = lifecycle.get_session(tab)
  if not diff then
    return
  end
  for _, field in ipairs({ "original_bufnr", "modified_bufnr", "result_bufnr" }) do
    local buf = diff[field]
    if type(buf) == "number" and vim.api.nvim_buf_is_valid(buf) and #vim.fn.win_findbuf(buf) > 0 then
      diff[field] = -1
    end
  end
  pcall(lifecycle.cleanup, tab)
end

---Close a review tab that lost its review while it opened: its diff would be
---codediff's alone.
---@param tab integer|nil
local function review_tab_discard(tab)
  if not tab or not vim.api.nvim_tabpage_is_valid(tab) then
    return
  end
  if #vim.api.nvim_list_tabpages() == 1 then
    vim.cmd("tabnew")
  end
  vim.cmd(vim.api.nvim_tabpage_get_number(tab) .. "tabclose")
  local diff_tab = require("fathom.diff_tab")
  if diff_tab.current() == tab then
    diff_tab.session_detach()
  end
end

---:Fathom view reset: put back the two diff panes and the file panel, in a
---fresh tab that replaces the review tab. Comments, reviewed marks and edits
---are kept; other windows in the review tab (fugitive, help) close with it.
function M.reset_view()
  local session = M.session
  if not session or not vim.api.nvim_tabpage_is_valid(session.tab) then
    notify("Not in a pull request review", vim.log.levels.WARN)
    return
  end
  if resetting then
    return
  end
  if review_float_open(session) then
    notify("Close the window over the diff first, then :Fathom view reset", vim.log.levels.WARN)
    return
  end
  resetting = true
  session.view_reopening = true
  spawn(function()
    local old_tab = session.tab
    local ok, tab = pcall(function()
      if session.base_next then
        base_next_apply(session)
      end
      return open_review_tab(session.worktree, session.head, session.base_shown or session.base)
    end)
    resetting = false
    session.view_reopening = nil
    if not ok then
      error(tab, 0)
    end
    if M.session ~= session or not vim.api.nvim_tabpage_is_valid(old_tab) then
      -- The review was closed meanwhile.
      review_tab_discard(tab)
      return
    end
    if not tab then
      fail("The review of #" .. session.number .. " did not reopen")
    end
    session.tab = tab
    session.windows = nil
    M.review_windows(session)
    -- noautocmd: the review's TabClosed handlers would end the session.
    local closed, close_err = pcall(vim.cmd, "noautocmd " .. vim.api.nvim_tabpage_get_number(old_tab) .. "tabclose")
    if not closed then
      -- A window in it has changes Vim will not drop ('nohidden', a scratch buffer).
      vim.api.nvim_set_current_tabpage(tab)
      notify("The old review tab is still open: " .. tostring(close_err):gsub("^.-(E%d+)", "%1"), vim.log.levels.WARN)
      return
    end
    -- codediff missed TabClosed too: let go of the old tab's diff.
    M._review_tab_release(old_tab)
    vim.api.nvim_set_current_tabpage(tab)
  end)
end

return M
