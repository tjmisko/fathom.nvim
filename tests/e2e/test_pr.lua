-- :Fathom N reviews a pull request in the checkout that has its branch, and
-- :q / :wq in its last window, or :qa anywhere in it, end it on the finish screen. gh is a stub; git is real.
local E = dofile("tests/e2e/helpers.lua")()
local child, eq, expect_match, expect_no_match = E.child, E.eq, E.expect_match, E.expect_no_match

local saved_path = vim.env.PATH

-- origin has main and feature; PR 7 points at feature. repo is a clone with
-- main checked out; agent is a worktree with feature.
local T_DIR, repo, agent, origin

-- gh api graphql answers the pull from graphql.json; it hangs while
-- graphql.hang exists (until the case's dir is deleted) and answers a second
-- late while graphql.slow exists. The submit's requests are logged to
-- check.log, create.log, adds.log and submit.log; review.pending and
-- review.submitted stand for the review on GitHub, submit.fail makes the
-- last request fail, and create.fail loses the create before it lands.
local GH = [[#!/usr/bin/env bash
dir=$(dirname "$0")/..
echo "$1 $2" >> "$dir/calls.log"
review='{"id":"PRR_7","state":"STATE","viewerDidAuthor":true,"commit":{"oid":"x"},"comments":{"nodes":[]}}'
case "$1 $2" in
  "api graphql")
    echo "$*" >> "$dir/graphql.log"
    case "$*" in
      *mergeStateStatus*)
        [ -f "$dir/merged" ] && { echo "gh: read after the merge" >&2; exit 1; }
        cat "$dir/merge.json" ;;
      *mergePullRequest*)
        echo "$*" >> "$dir/merge.log"
        [ -f "$dir/merge.fail" ] && { echo '{"data":null,"errors":[{"type":"UNPROCESSABLE","message":"merge refused"}]}'; exit 1; }
        touch "$dir/merged"
        echo '{"data":{"mergePullRequest":{"pullRequest":{"id":"PR_7","state":"MERGED"}}}}' ;;
      *submitPullRequestReview*)
        echo "$*" >> "$dir/submit.log"
        if [ -f "$dir/submit.fail" ]; then
          echo '{"data":{"submitPullRequestReview":null},"errors":[{"path":["submitPullRequestReview"],"message":"review failed"}]}'
          echo "gh: review failed" >&2; exit 1
        fi
        rm -f "$dir/review.pending"; touch "$dir/review.submitted"
        echo '{"data":{"submitPullRequestReview":{"pullRequestReview":{"id":"PRR_7","state":"COMMENTED"}}}}' ;;
      *addPullRequestReviewThread*)
        echo "$*" >> "$dir/adds.log"
        out=""
        for alias in $(echo "$*" | grep -oE '[tfr][0-9]+: add' | cut -d: -f1); do
          out="$out\"$alias\":{\"thread\":{\"id\":\"T_$alias\"},\"comment\":{\"id\":\"C_$alias\"}},"
        done
        echo "{\"data\":{${out%,}}}" ;;
      *"addPullRequestReview(input"*)
        echo "$*" >> "$dir/create.log"
        [ -f "$dir/create.fail" ] && { echo "gh: connection reset" >&2; exit 1; }
        touch "$dir/review.pending"
        echo '{"data":{"addPullRequestReview":{"pullRequestReview":{"id":"PRR_7"}}}}' ;;
      *"comments(first:1)"*)
        echo "$*" >> "$dir/check.log"
        [ -f "$dir/check.fail" ] && { echo "gh: offline" >&2; exit 1; }
        pending='[]'; ours='null'
        [ -f "$dir/review.pending" ] && { pending="[${review/STATE/PENDING}]"; ours="${review/STATE/PENDING}"; }
        [ -f "$dir/review.submitted" ] && ours="${review/STATE/COMMENTED}"
        echo "{\"data\":{\"repository\":{\"pullRequest\":{\"id\":\"PR_7\",\"pending\":{\"nodes\":$pending},\"reviewThreads\":{\"nodes\":[]},\"reviews\":{\"nodes\":[]}}},\"ours\":$ours}}" ;;
      *)
        while [ -f "$dir/graphql.hang" ]; do sleep 0.1; done
        [ -f "$dir/graphql.slow" ] && sleep 1
        cat "$dir/graphql.json" ;;
    esac ;;
  "pr view") echo "title: Feature" ;;
  "pr list")
    [ -f "$dir/list.fail" ] && { echo "gh: offline" >&2; exit 1; }
    cat "$dir/list.json" ;;
esac
]]

local function log_read(name)
  local path = T_DIR .. "/" .. name
  return vim.fn.filereadable(path) == 1 and table.concat(vim.fn.readfile(path), "\n") or ""
end

-- How many times a submit request ran, by its log.
local function log_count(name)
  local count = 0
  for _ in log_read(name):gmatch("api graphql") do
    count = count + 1
  end
  return count
end

local function write_pr(body, base, head_oid)
  local pr = {
    id = "PR_7",
    title = "Feature",
    body = body or "",
    headRefOid = head_oid or "0000000000000000000000000000000000000007",
    baseRefOid = "0000000000000000000000000000000000000000",
    headRefName = "feature",
    baseRefName = base or "main",
    isCrossRepository = false,
    state = "OPEN",
    author = { login = "a" },
  }
  vim.fn.writefile({
    vim.json.encode({ data = { rateLimit = { cost = 1, remaining = 4999 }, repository = { pullRequest = pr } } }),
  }, T_DIR .. "/graphql.json")
end

local function setup_repos()
  T_DIR = E.tempdir()
  vim.fn.mkdir(T_DIR .. "/bin", "p")
  vim.fn.writefile(vim.split(GH, "\n"), T_DIR .. "/bin/gh")
  vim.fn.setfperm(T_DIR .. "/bin/gh", "rwxr-xr-x")
  vim.fn.writefile({
    vim.json.encode({ { number = 7, title = "Feature", headRefName = "feature", baseRefName = "main", author = { login = "a" } } }),
  }, T_DIR .. "/list.json")
  write_pr("")

  origin = T_DIR .. "/origin.git"
  vim.fn.system({ "git", "init", "-q", "--bare", origin })
  local seed = T_DIR .. "/seed"
  vim.fn.mkdir(seed, "p")
  E.git(seed, "init", "-q", "--initial-branch=main")
  vim.fn.writefile({ "one", "x", "y" }, seed .. "/a.txt")
  E.git(seed, "add", ".")
  E.git(seed, "commit", "-q", "-m", "base")
  E.git(seed, "checkout", "-q", "-b", "feature")
  vim.fn.writefile({ "two", "x", "y" }, seed .. "/a.txt")
  E.git(seed, "commit", "-q", "-am", "feature")
  E.git(seed, "push", "-q", origin, "main", "feature")
  E.git(origin, "update-ref", "refs/pull/7/head", "refs/heads/feature")
  repo = T_DIR .. "/repo"
  vim.fn.system({ "git", "clone", "-q", origin, repo })
  agent = T_DIR .. "/agent"
  E.git(repo, "worktree", "add", "-q", agent, "-b", "feature", "origin/feature")
end

-- Answers for vim.ui.select and confirm(), and a record of notifications.
local STUBS = [[
  _G.answers, _G.prompts, _G.notes = {}, {}, {}
  vim.ui.select = function(items, opts, cb)
    table.insert(_G.prompts, opts.prompt or "")
    local want = table.remove(_G.answers, 1)
    for _, item in ipairs(items) do
      local label = type(item) == "table" and type(item.label) == "string" and item.label or nil
      if item == want or (type(item) == "table" and item.number == want) or (label and type(want) == "string" and label:find(want, 1, true) == 1) then
        return cb(item)
      end
    end
    cb(nil)
  end
  vim.fn.confirm = function() return table.remove(_G.answers, 1) or 2 end
  vim.notify = function(msg) table.insert(_G.notes, msg) end
  package.loaded.telescope = nil
  package.preload.telescope = function() error("no telescope in tests") end
]]

local function start(dir)
  vim.env.PATH = T_DIR .. "/bin:" .. saved_path
  E.restart(dir or repo)
  child.lua(STUBS)
  child.lua([[require("fathom.pr")._proc = ...]], { T_DIR .. "/proc" })
  vim.fn.mkdir(T_DIR .. "/proc", "p")
end

local function answers(...)
  child.lua("_G.answers = { ... }", { ... })
end

local function notes()
  return table.concat(child.lua_get("_G.notes"), "\n")
end

local function state_dir()
  return child.lua_get([[require("fathom.pr").state_root(...) .. "/pr-7"]], { origin })
end

local IN_REVIEW = [[require("fathom.pr").session ~= nil]]
local ON_FINISH = [[vim.bo.filetype == "fathom_finish"]]
local NO_SESSION = [[require("fathom.pr").session == nil]]
-- The review's diff reopened (:Fathom forward, :Fathom view reset, a new
-- base): the new tab is the review's and current, with its three windows.
-- Three windows alone are also true of the old tab while the new one opens.
local REOPENED = [[(function()
  local pr = require("fathom.pr")
  local s = pr.session
  return s ~= nil and not s.view_reopening and vim.api.nvim_get_current_tabpage() == s.tab and #pr.review_windows(s) == 3
end)()]]

local function open_review(arg)
  child.cmd("Fathom " .. (arg or "7"))
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
end

local function finish_screen(cmd)
  child.type_keys(":" .. (cmd or "wqa") .. "<CR>")
  E.wait_for(ON_FINISH, "the finish screen")
end

-- The finish screen's header and list, as one text.
local function finish_text()
  return child.lua_get(E.FINISH_TEXT)
end

local function finish_wait_text(pattern, what)
  E.wait_for(string.format([[(function()
    local screen = require("fathom.ui.finish")._current()
    if not screen then return false end
    local lines = vim.api.nvim_buf_get_lines(screen.frame.header_buf, 0, -1, false)
    return table.concat(lines, "\n"):find(%q, 1, true) ~= nil
  end)()]], pattern), what)
end

local function dirty(dir)
  return vim.trim(vim.fn.system({ "git", "-C", dir, "status", "--porcelain" })) ~= ""
end

local function edit_agent()
  vim.fn.writefile({ "two", "x", "y", "tidied" }, agent .. "/a.txt")
end

local function fake_claude_in(dir, ppid_of)
  local pdir = T_DIR .. "/proc/4242"
  vim.fn.mkdir(pdir, "p")
  vim.fn.writefile({ "claude" }, pdir .. "/comm")
  vim.fn.writefile({ "4242 (claude) S 1 1 1" }, pdir .. "/stat")
  vim.uv.fs_symlink(dir, pdir .. "/cwd")
  if ppid_of then
    local cdir = T_DIR .. "/proc/" .. ppid_of
    vim.fn.mkdir(cdir, "p")
    vim.fn.writefile({ "nvim" }, cdir .. "/comm")
    vim.fn.writefile({ ppid_of .. " (nvim) S 4242 1 1" }, cdir .. "/stat")
  end
end

-- start() restarts the child once a case has set up the repositories
-- and the agent it needs.
local T = E.suite({
  before = setup_repos,
  after = function()
    vim.env.PATH = saved_path
    vim.fn.delete(T_DIR, "rf")
  end,
})

T["open"] = MiniTest.new_set()

T["open"]["should open the review in the agent worktree when one has the pr branch"] = function()
  start()
  open_review()
  eq(child.fn.getcwd(), agent)
  eq(child.fn.getcwd(-1, -1), repo)
end

T["open"]["should open from a buffer already being edited and leave it alone"] = function()
  start()
  child.cmd("edit " .. T_DIR .. "/prompt.md")
  child.api.nvim_buf_set_lines(0, 0, -1, false, { "draft" })
  open_review()
  child.cmd("tabfirst")
  eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { "draft" })
  eq(child.fn.getcwd(), repo)
end

T["open"]["should create a worktree when no checkout has the pr branch"] = function()
  E.git(repo, "worktree", "remove", agent)
  E.git(repo, "branch", "-q", "-D", "feature")
  start()
  open_review()
  local wt = T_DIR .. "/repo-feature"
  eq(child.fn.getcwd(), wt)
  eq(vim.trim(E.git(wt, "branch", "--show-current")), "feature")
  eq(vim.trim(E.git(wt, "rev-parse", "--abbrev-ref", "@{u}")), "origin/feature")
end

T["open"]["should use pr.worktree_cmd when it is set"] = function()
  E.git(repo, "worktree", "remove", agent)
  E.git(repo, "branch", "-q", "-D", "feature")
  start()
  local wt = T_DIR .. "/custom/feature"
  child.lua([[local wt = ...
  require("fathom.config").get().pr.worktree_cmd = function(branch, base)
    return { "sh", "-c", 'git worktree add -q -b "$1" "$2" "$3" && echo created && echo "$2"', "_", branch, wt, base }
  end]], { wt })
  open_review()
  eq(child.fn.getcwd(), wt)
end

-- A Telescope stand-in. Like the real one, actions.close wipes the prompt
-- buffer at once, so its BufWipeout fires inside the select action.
local FAKE_TELESCOPE = [[
  _G.fake_picker = nil
  local selected = {}
  local modules = {
    telescope = {},
    ["telescope.finders"] = { new_table = function(t) return t end },
    ["telescope.config"] = { values = { generic_sorter = function() return {} end } },
    ["telescope.previewers"] = { new_buffer_previewer = function(opts) return opts end },
    ["telescope.actions.state"] = {
      get_selected_entry = function() return { value = { number = 7 } } end,
    },
    ["telescope.actions"] = {
      select_default = { replace = function(_, fn) selected.fn = fn end },
      close = function(buf) vim.api.nvim_buf_delete(buf, { force = true }) end,
    },
    ["telescope.pickers"] = {
      new = function(_, opts)
        return {
          find = function()
            local buf = vim.api.nvim_create_buf(false, true)
            opts.attach_mappings(buf)
            _G.fake_picker = { buf = buf, select = selected.fn }
          end,
          refresh = function() end,
        }
      end,
    },
  }
  for name, mod in pairs(modules) do
    package.preload[name] = nil
    package.loaded[name] = mod
  end
]]

T["open"]["should open the pull request chosen with enter in the telescope picker"] = function()
  start()
  child.lua(FAKE_TELESCOPE)
  child.cmd("Fathom")
  E.wait_for([[_G.fake_picker ~= nil]], "the picker")
  child.lua([[_G.fake_picker.select()]])
  E.wait_for(IN_REVIEW, "a review session", 15000)
  eq(child.lua_get([[require("fathom.pr").session.number]]), 7)
end

T["open"]["should open nothing when the telescope picker closes without a choice"] = function()
  start()
  child.lua(FAKE_TELESCOPE)
  child.cmd("Fathom")
  E.wait_for([[_G.fake_picker ~= nil]], "the picker")
  child.lua([[vim.api.nvim_buf_delete(_G.fake_picker.buf, { force = true })]])
  vim.uv.sleep(500)
  eq(child.lua_get(IN_REVIEW), false)
  eq(child.fn.tabpagenr("$"), 1)
end

T["open"]["should leave no spinner or progress messages once the review is open"] = function()
  start()
  child.lua([[
    _G.echoes = 0
    local echo = vim.api.nvim_echo
    vim.api.nvim_echo = function(...) _G.echoes = _G.echoes + 1 return echo(...) end
  ]])
  open_review()
  eq(child.lua_get([[require("fathom.pr")._progress.win()]]), vim.NIL)
  eq(child.lua_get([[_G.echoes]]), 0)
end

T["open"]["should refuse when a claude process runs in the worktree"] = function()
  start()
  fake_claude_in(agent)
  child.cmd("Fathom 7")
  E.wait_for([[#_G.notes > 0]], "a notification")
  expect_match(notes(), "still running")
  eq(child.lua_get(IN_REVIEW), false)
end

T["open"]["should open when the claude process in the worktree started this neovim"] = function()
  start()
  fake_claude_in(agent, child.fn.getpid())
  open_review()
  eq(child.fn.getcwd(), agent)
end

T["open"]["should ignore claude processes running in other directories"] = function()
  start()
  fake_claude_in(repo)
  open_review()
end

T["open"]["should refuse on first open when the worktree has uncommitted changes"] = function()
  edit_agent()
  start()
  child.cmd("Fathom 7")
  E.wait_for([[#_G.notes > 0]], "a notification")
  expect_match(notes(), "uncommitted changes")
  eq(child.lua_get(IN_REVIEW), false)
end

T["open"]["should warn when the checkout is ahead of the pr head"] = function()
  edit_agent()
  E.git(agent, "commit", "-q", "-am", "unpushed")
  start()
  open_review()
  expect_match(notes(), "1 ahead, 0 behind")
end

-- The body now comes from the cache refresh, which may land after the diff
-- is drawn on a first open, so wait for it.
T["open"]["should order the file panel by the pr's review focus"] = function()
  write_pr("## Review focus\n### Core\n- `a.txt` — The change.\n")
  start()
  child.lua([[require("fathom.config").get().focus = { enabled = true }]])
  open_review()
  E.wait_for([[require("fathom.focus").current() ~= nil]], "the review focus")
  eq(child.lua_get([[require("fathom.focus").current().core[1].intent]]), "The change.")
end

-- The slug fathom keys the cache by: owner/name from the origin url.
local function slug()
  return require("fathom.pr").slug_of(origin)
end

local function cache_write(fields)
  child.lua([[
    local slug, fields = ...
    local snapshot = vim.tbl_extend("force", {
      head_oid = "cafe", title = "Cached title", body = "", base = "main", head = "feature", state = "OPEN",
    }, fields or {})
    assert(require("fathom.core.cache").cache_replace(slug, 7, snapshot))
  ]], { slug(), fields or {} })
end

local function remote_ref_exists(name)
  return vim.fn.system({ "git", "-C", repo, "rev-parse", "--verify", "--quiet", "refs/remotes/origin/" .. name }) ~= ""
end

local function gh_hang()
  vim.fn.writefile({}, T_DIR .. "/graphql.hang")
end

T["open fast"] = MiniTest.new_set()

T["open fast"]["should draw the diff from the cache while gh hangs"] = function()
  E.git(repo, "fetch", "-q", "origin", "+refs/pull/7/head:refs/fathom/origin/pr/7")
  gh_hang()
  start()
  cache_write()
  open_review()
  eq(child.fn.getcwd(), agent)
  eq(child.lua_get([[require("fathom.pr").session.title]]), "Cached title")
  eq(child.lua_get([[require("fathom.pr").session.base]]), "origin/main")
  -- gh was asked, and is still hanging.
  eq(vim.fn.filereadable(T_DIR .. "/graphql.log"), 1)
  eq(child.lua_get([[require("fathom.pr").session.snapshot.title]]), "Cached title")
end

T["open fast"]["should open a pr never seen before while gh hangs, waiting only on git fetch"] = function()
  E.git(repo, "worktree", "remove", agent)
  E.git(repo, "branch", "-q", "-D", "feature")
  gh_hang()
  start()
  open_review()
  -- Head and base found from the fetched branches, without GitHub.
  local wt = T_DIR .. "/repo-feature"
  eq(child.fn.getcwd(), wt)
  eq(vim.trim(E.git(wt, "branch", "--show-current")), "feature")
  eq(child.lua_get([[require("fathom.pr").session.base]]), "origin/main")
  eq(child.lua_get([[require("fathom.pr").session.title]]), "")
end

T["open fast"]["should fetch the head branch gh names late and make the pr-n branch track it"] = function()
  E.git(repo, "worktree", "remove", agent)
  E.git(repo, "branch", "-q", "-D", "feature")
  E.git(repo, "update-ref", "-d", "refs/remotes/origin/feature")
  vim.fn.writefile({}, T_DIR .. "/graphql.slow")
  start()
  open_review()
  local wt = T_DIR .. "/repo-pr-7"
  eq(child.fn.getcwd(), wt)
  E.wait_for(string.format([[vim.trim(vim.fn.system({ "git", "-C", %q, "rev-parse", "--abbrev-ref", "pr-7@{upstream}" })) == "origin/feature"]], wt), "pr-7 to track origin/feature", 10000)
  eq(remote_ref_exists("feature"), true)
end

T["open fast"]["should leave a branch that already tracks something alone when gh names the head"] = function()
  start()
  open_review()
  E.wait_for([[require("fathom.pr").session.head_fetch_started == true]], "the head check")
  child.lua([[vim.wait(300)]])
  eq(vim.trim(E.git(agent, "rev-parse", "--abbrev-ref", "feature@{upstream}")), "origin/feature")
end

T["open fast"]["should fetch only the pr head and the default branch, never every branch, when gh does not answer in time"] = function()
  E.git(origin, "branch", "unrelated", "main")
  gh_hang()
  start()
  child.lua([[require("fathom.config").get().pr.first_open_wait_ms = 50]])
  open_review()
  expect_match(vim.fn.system({ "git", "-C", repo, "rev-parse", "refs/fathom/origin/pr/7" }), "^%x+")
  eq(remote_ref_exists("unrelated"), false)
  eq(child.lua_get([[require("fathom.pr").session.base]]), "origin/main")
end

T["open fast"]["should fetch the base gh names when it answers within the wait, without reopening"] = function()
  E.git(origin, "branch", "develop", "main")
  E.git(origin, "branch", "unrelated", "main")
  write_pr("", "develop")
  start()
  child.lua([[require("fathom.config").get().pr.first_open_wait_ms = 5000]])
  open_review()
  eq(child.lua_get([[require("fathom.pr").session.base]]), "origin/develop")
  eq(remote_ref_exists("develop"), true)
  eq(remote_ref_exists("unrelated"), false)
  expect_no_match(notes(), "merges into")
end

T["open fast"]["should draw the diff without waiting the full first-open wait when gh answers"] = function()
  start()
  child.lua([[require("fathom.config").get().pr.first_open_wait_ms = 10000]])
  local started = vim.uv.now()
  open_review()
  eq(vim.uv.now() - started < 9000, true)
end

T["open fast"]["should fill the title and the cache when the refresh lands"] = function()
  start()
  open_review()
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the refresh")
  eq(child.lua_get([[require("fathom.pr").session.title]]), "Feature")
  eq(child.lua_get([[require("fathom.core.cache").cache_read(..., 7).title]], { slug() }), "Feature")
end

T["open fast"]["should replace a cached title with the refreshed one"] = function()
  E.git(repo, "fetch", "-q", "origin", "+refs/pull/7/head:refs/fathom/origin/pr/7")
  start()
  cache_write({ title = "Old title" })
  open_review()
  E.wait_for([[require("fathom.pr").session.title == "Feature"]], "the refreshed title")
end

T["open fast"]["should open from a corrupt cache as if there were none"] = function()
  gh_hang()
  start()
  local path = child.lua_get([[require("fathom.core.storage").cache_pr_path(...)]], { slug(), 7 })
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile({ "{not json" }, path)
  open_review()
  eq(child.fn.getcwd(), agent)
end

T["open fast"]["should fetch when the cache names refs that are not here"] = function()
  gh_hang()
  start()
  cache_write()
  -- refs/fathom/origin/pr/7 was never fetched.
  open_review()
  eq(vim.trim(E.git(repo, "rev-parse", "refs/fathom/origin/pr/7")), vim.trim(E.git(origin, "rev-parse", "feature")))
end

T["open fast"]["should reopen the diff against the base the refresh names"] = function()
  E.git(origin, "branch", "develop", "main")
  write_pr("", "develop")
  vim.fn.writefile({}, T_DIR .. "/graphql.slow")
  start()
  open_review()
  eq(child.lua_get([[require("fathom.pr").session.base]]), "origin/main")
  E.wait_for([[require("fathom.pr").session.base == "origin/develop"]], "the base from the refresh", 10000)
  -- The base is set before its fetch lands; the reopen follows the fetch.
  local deadline = vim.uv.now() + 10000
  while not remote_ref_exists("develop") and vim.uv.now() < deadline do
    vim.uv.sleep(50)
  end
  E.wait_for(REOPENED, "the reopened diff", 15000)
  expect_match(notes(), "#7 merges into develop")
  eq(vim.trim(E.git(repo, "rev-parse", "origin/develop")), vim.trim(E.git(origin, "rev-parse", "develop")))
end

T["open fast"]["should say so when the background fetch finds new commits"] = function()
  E.git(repo, "fetch", "-q", "origin", "+refs/pull/7/head:refs/fathom/origin/pr/7")
  local seed = T_DIR .. "/seed"
  vim.fn.writefile({ "three", "x", "y" }, seed .. "/a.txt")
  E.git(seed, "commit", "-q", "-am", "more")
  E.git(seed, "push", "-q", origin, "feature")
  E.git(origin, "update-ref", "refs/pull/7/head", "refs/heads/feature")
  gh_hang()
  start()
  cache_write()
  open_review()
  E.wait_for([[table.concat(_G.notes, "\n"):find("#7 moved 1 commit ahead", 1, true) ~= nil]], "the new commits notice")
end

T["open fast"]["should pin the review to the worktree head and say so when the pr ref moved past it"] = function()
  -- An earlier background fetch moved the PR head past the kept worktree.
  local seed = T_DIR .. "/seed"
  vim.fn.writefile({ "three", "x", "y" }, seed .. "/a.txt")
  E.git(seed, "commit", "-q", "-am", "more")
  E.git(seed, "push", "-q", origin, "feature")
  E.git(origin, "update-ref", "refs/pull/7/head", "refs/heads/feature")
  E.git(repo, "fetch", "-q", "origin", "+refs/pull/7/head:refs/fathom/origin/pr/7")
  local worktree_head = vim.trim(E.git(agent, "rev-parse", "HEAD"))
  local moved_head = vim.trim(E.git(repo, "rev-parse", "refs/fathom/origin/pr/7"))
  gh_hang()
  start()
  cache_write()
  open_review()
  eq(child.lua_get([[require("fathom.pr").session.pr_oid]]), worktree_head)
  eq(child.lua_get([[require("fathom.pr").session.pr_oid_remote]]), moved_head)
  E.wait_for([[table.concat(_G.notes, "\n"):find("#7 moved 1 commit ahead", 1, true) ~= nil]], "the new commits notice")
  expect_match(notes(), "<leader>vf or :Fathom forward moves the review to it, or keep reviewing " .. worktree_head:sub(1, 7), true)
end

T["open fast"]["should not announce a moved head when the worktree has an unpushed commit and the pr is unchanged"] = function()
  E.git(repo, "fetch", "-q", "origin", "+refs/pull/7/head:refs/fathom/origin/pr/7")
  local pr_head = vim.trim(E.git(repo, "rev-parse", "refs/fathom/origin/pr/7"))
  vim.fn.writefile({ "three", "local" }, agent .. "/a.txt")
  E.git(agent, "commit", "-q", "-am", "unpushed")
  local worktree_head = vim.trim(E.git(agent, "rev-parse", "HEAD"))
  gh_hang()
  start()
  cache_write()
  open_review()
  eq(child.lua_get([[require("fathom.pr").session.pr_oid]]), worktree_head)
  E.wait_for([[require("fathom.pr").session.pr_oid_remote ~= nil]], "the background fetch", 10000)
  -- A pull naming the unchanged PR head takes the other path in.
  child.lua([[
    local pr = require("fathom.pr")
    pr._head_oid_apply(pr.session, { head_oid = ... })
  ]], { pr_head })
  child.lua([[vim.wait(500)]])
  eq(child.lua_get([[require("fathom.pr").session.pr_moved]]), vim.NIL)
  local text = notes()
  eq(text:find("rewritten", 1, true), nil)
  eq(text:find("moved", 1, true), nil)
  eq(text:find("forward", 1, true), nil)
end

T["open fast"]["should keep a created worktree after the review and reuse it"] = function()
  E.git(repo, "worktree", "remove", agent)
  E.git(repo, "branch", "-q", "-D", "feature")
  start()
  open_review()
  local wt = T_DIR .. "/repo-feature"
  finish_screen("qa")
  child.type_keys("\\x")
  E.wait_for(NO_SESSION, "the review to end")
  eq(vim.fn.isdirectory(wt), 1)
  open_review()
  eq(child.fn.getcwd(), wt)
  eq(#vim.split(vim.trim(E.git(repo, "worktree", "list")), "\n"), 2)
end

T["open fast"]["should never call gh pr view when opening"] = function()
  start()
  open_review()
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the refresh")
  eq(vim.fn.readfile(T_DIR .. "/calls.log"), { "api graphql" })
  expect_match(table.concat(vim.fn.readfile(T_DIR .. "/graphql.log"), "\n"), "number=7")
end

T["open"]["should find owner/repo#n through pr.repo_dirs from outside the repo"] = function()
  local elsewhere = E.tempdir()
  start(elsewhere)
  child.lua([[require("fathom.config").get().pr.repo_dirs = { ... }]], { T_DIR })
  open_review(require("fathom.pr").slug_of(origin) .. "#7")
  eq(child.fn.getcwd(), agent)
end

T["open"]["should say so when no checkout has owner/repo"] = function()
  start()
  child.cmd("Fathom nobody/nothing#7")
  E.wait_for([[#_G.notes > 0]], "a notification")
  expect_match(notes(), "No local checkout of nobody/nothing")
end

T["open"]["should switch to the open review instead of starting a second one"] = function()
  start()
  open_review()
  child.cmd("tabfirst")
  child.cmd("Fathom 7")
  eq(child.lua_get(IN_REVIEW .. [[ and vim.api.nvim_get_current_tabpage() == require("fathom.pr").session.tab]]), true)
  expect_match(notes(), "Already reviewing #7")
end

T["open"]["should refuse a pr review and keep drafts in the local review file when a local review is open"] = function()
  start()
  vim.fn.writefile({ "one", "x", "y", "local edit" }, repo .. "/a.txt")
  child.cmd("Fathom open")
  E.wait_for([[require("fathom.review_local").session ~= nil]], "the local review session", 15000)
  E.wait_ready("a.txt")
  local local_tab = child.lua_get([[require("fathom.review_local").session.tab]])
  child.cmd("tabfirst")
  child.cmd("Fathom 7")
  expect_match(notes(), "Already in a local review")
  eq(child.lua_get([[require("fathom.pr").session == nil]]), true)
  eq(child.lua_get([[vim.api.nvim_get_current_tabpage()]]), local_tab)
  -- Nothing to wait for: a refused open starts no pull.
  vim.uv.sleep(200)
  eq(child.lua_get(NO_SESSION), true)

  E.wait_ready("a.txt")
  child.type_keys("4G", "\\va")
  E.wait_for(E.IN_POPUP, "comment popup")
  child.type_keys("stays local", "<C-s>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "the draft saved")
  local target = child.lua_get([[require("fathom.drafts").target_current()]])
  eq({ target.kind, target.key }, { "local", "main" })
  local file = child.lua_get([[require("fathom.core.storage").review_local_path(...)]], { target.repo, "main" })
  expect_match(table.concat(vim.fn.readfile(file), "\n"), "stays local", true)
  local pr_file = child.lua_get([[require("fathom.core.storage").review_pr_path(...)]], { target.repo, 7 })
  eq(vim.fn.filereadable(pr_file), 0)
end

T["picker"] = MiniTest.new_set()

T["picker"]["should open the chosen pr when :Fathom has no argument"] = function()
  start()
  answers(7)
  child.cmd("Fathom")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
end

T["picker"]["should fetch every pr head in the background when it opens"] = function()
  E.git(origin, "update-ref", "refs/pull/3/head", "refs/heads/main")
  start()
  child.lua([[vim.ui.select = function(items, opts, cb) _G.listed = items end]])
  child.cmd("Fathom")
  E.wait_for([[_G.listed ~= nil]], "the pr list")
  local deadline = vim.uv.now() + 10000
  while vim.fn.system({ "git", "-C", repo, "rev-parse", "--verify", "--quiet", "refs/fathom/origin/pr/3" }) == "" and vim.uv.now() < deadline do
    vim.uv.sleep(50)
  end
  eq(vim.trim(E.git(repo, "rev-parse", "refs/fathom/origin/pr/3")), vim.trim(E.git(origin, "rev-parse", "main")))
  eq(vim.trim(E.git(repo, "rev-parse", "refs/fathom/origin/pr/7")), vim.trim(E.git(origin, "rev-parse", "feature")))
end

T["picker"]["should list a paused review with edits first"] = function()
  vim.fn.writefile({
    vim.json.encode({
      { number = 3, title = "Other", headRefName = "other", baseRefName = "main", author = { login = "b" } },
      { number = 7, title = "Feature", headRefName = "feature", baseRefName = "main", author = { login = "a" } },
    }),
  }, T_DIR .. "/list.json")
  start()
  open_review()
  edit_agent()
  finish_screen("wqa")
  child.type_keys("\\q")
  E.wait_for(NO_SESSION, "the review to pause")
  child.lua([[
    local select = vim.ui.select
    vim.ui.select = function(items, opts, cb)
      _G.listed = vim.tbl_map(opts.format_item, items)
      cb(nil)
    end
  ]])
  child.cmd("Fathom")
  E.wait_for([[_G.listed ~= nil]], "the pr list")
  local listed = child.lua_get("_G.listed")
  expect_match(listed[1], "^#7 .*paused · 0 comments, 0 reviewed, 1 edited")
  expect_match(listed[2], "^#3 ")
end

T["picker"]["should use the saved list when gh fails"] = function()
  start()
  answers(7)
  child.cmd("Fathom")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
  finish_screen("qa")
  child.type_keys("\\x")
  E.wait_for(NO_SESSION, "the review to end")
  vim.fn.writefile({}, T_DIR .. "/list.fail")
  answers(7)
  child.cmd("Fathom")
  E.wait_for(IN_REVIEW, "a review session from the saved list", 15000)
end

T["picker"]["should report gh failing when nothing is saved"] = function()
  vim.fn.writefile({}, T_DIR .. "/list.fail")
  start()
  child.cmd("Fathom")
  E.wait_for([[#_G.notes > 0]], "a notification")
  expect_match(notes(), "gh pr list failed: gh: offline")
end

T["exit"] = MiniTest.new_set()

-- The review windows still open in the review tab.
local REVIEW_WINDOWS = [[#require("fathom.pr").review_windows(require("fathom.pr").session)]]

local function go_to_review_window(index)
  child.lua([[
    local pr = require("fathom.pr")
    vim.api.nvim_set_current_win(pr.review_windows(pr.session)[...])
  ]], { index })
end

T["exit"]["should open the finish screen on :q and :wq in the last review window"] = function()
  start()
  open_review()
  eq(child.lua_get(REVIEW_WINDOWS), 3)
  -- Closing a diff pane ends codediff's session, which closes the file panel.
  child.type_keys(":q<CR>")
  E.wait_for(REVIEW_WINDOWS .. " == 1", "the review windows to close")
  eq(child.lua_get(ON_FINISH), false)
  go_to_review_window(1)
  finish_screen("q")
  expect_match(finish_text(), "#7 Feature")
  -- Opened from the shell: no agent prompt to send to.
  expect_no_match(finish_text(), "Agent prompt")
  child.type_keys(":q<CR>")
  eq(child.lua_get(ON_FINISH), false)
  eq(child.lua_get(IN_REVIEW), true)
  finish_screen("wq")
end

T["exit"]["should close a read-only diff pane on :wq without writing it"] = function()
  start()
  open_review()
  child.lua([[
    local lifecycle = require("codediff.ui.lifecycle")
    local original = lifecycle.get_windows(require("fathom.pr").session.tab)
    vim.api.nvim_set_current_win(original)
  ]])
  local closed = child.api.nvim_get_current_win()
  child.type_keys(":wq<CR>")
  E.wait_for("not vim.api.nvim_win_is_valid(" .. closed .. ")", "the diff pane to close")
  eq(child.lua_get(REVIEW_WINDOWS) > 0, true)
  eq(child.lua_get(ON_FINISH), false)
  expect_no_match(child.cmd_capture("messages"), "E45")
end

T["exit"]["should close only the review window on :q while other review windows are open"] = function()
  start()
  open_review()
  local closed = child.api.nvim_get_current_win()
  child.type_keys(":q<CR>")
  E.wait_for(REVIEW_WINDOWS .. " == 1", "the review window to close")
  eq(child.api.nvim_win_is_valid(closed), false)
  eq(child.lua_get(ON_FINISH), false)
  eq(child.lua_get(IN_REVIEW), true)
end

T["exit"]["should open the finish screen on :qa from any window of the review tab"] = function()
  start()
  open_review()
  child.cmd("botright new")
  finish_screen("qa")
end

T["exit"]["should keep :q's meaning in a window of the review tab that is not the review's"] = function()
  start()
  open_review()
  child.cmd("botright new")
  local extra = child.api.nvim_get_current_win()
  child.type_keys(":q<CR>")
  eq(child.api.nvim_win_is_valid(extra), false)
  eq(child.lua_get(ON_FINISH), false)
  eq(child.lua_get(REVIEW_WINDOWS), 3)
end

T["exit"]["should write and close a file window of the review tab on :wq, like a commit message"] = function()
  start()
  open_review()
  local msg = T_DIR .. "/COMMIT_EDITMSG"
  child.cmd("botright split " .. vim.fn.fnameescape(msg))
  child.api.nvim_buf_set_lines(0, 0, -1, false, { "fix: a message" })
  child.type_keys(":wq<CR>")
  eq(vim.fn.readfile(msg), { "fix: a message" })
  eq(child.lua_get(ON_FINISH), false)
  eq(child.lua_get(REVIEW_WINDOWS), 3)
end

T["view"] = MiniTest.new_set()

T["view"]["should bring back both diff panes and the file panel after they were closed"] = function()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "kept note" })]])
  child.type_keys(":q<CR>")
  E.wait_for(REVIEW_WINDOWS .. " == 1", "a review window to close")
  child.cmd("botright new")
  local tabs = #child.api.nvim_list_tabpages()
  child.cmd("Fathom view reset")
  E.wait_for(REOPENED, "the review windows to come back", 15000)
  E.wait_ready("a.txt")
  eq(#child.api.nvim_list_tabpages(), tabs)
  eq(child.lua_get(IN_REVIEW .. [[ and vim.api.nvim_get_current_tabpage() == require("fathom.pr").session.tab]]), true)
  eq(child.lua_get([[require("codediff.ui.lifecycle").get_session(require("fathom.pr").session.tab) ~= nil]]), true)
  eq(child.lua_get([[require("fathom.drafts").review_current().drafts[1].body]]), "kept note")
  eq(child.fn.getcwd(), agent)
  eq(child.fn.getcwd(-1, -1), repo)
  finish_screen("qa")
end

T["view"]["should leave q, t and ]f to Vim when a pull request opens and when its view is reset"] = function()
  local CODEDIFF_MAPS = [[(function()
    local found = {}
    for _, buf in pairs({ require("codediff.ui.lifecycle").get_buffers(vim.api.nvim_get_current_tabpage()) }) do
      for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
        if vim.tbl_contains(require("fathom.keymaps").CODEDIFF_KEYS_NATIVE, map.lhs) then table.insert(found, map.lhs) end
      end
    end
    return found
  end)()]]
  start()
  open_review()
  eq(child.lua_get(CODEDIFF_MAPS), {})
  child.cmd("Fathom view reset")
  E.wait_for(REOPENED, "the reopened diff", 15000)
  E.wait_ready("a.txt")
  eq(child.lua_get(CODEDIFF_MAPS), {})
end

-- The review tab's diff: its codediff session and its revision (old side) buffer.
local OLD_SIDE = [[(function()
  local s = require("fathom.pr").session
  local diff = require("codediff.ui.lifecycle").get_session(s.tab)
  return { tab = s.tab, buf = diff.original_bufnr, name = vim.api.nvim_buf_get_name(diff.original_bufnr) }
end)()]]

T["view"]["should keep a revision buffer another tab shows when the closed review tab is let go"] = function()
  start()
  open_review()
  local old = child.lua_get(OLD_SIDE)
  expect_match(old.name, "^codediff://")
  -- What a reopened tab looks like before codediff records the buffer it
  -- reused: a window shows it, and no session names it.
  child.cmd("tabnew")
  child.cmd("split")
  child.api.nvim_win_set_buf(0, old.buf)
  local shown_in = child.api.nvim_get_current_win()
  child.cmd("noautocmd " .. child.api.nvim_tabpage_get_number(old.tab) .. "tabclose")
  child.lua([[require("fathom.pr")._review_tab_release(...)]], { old.tab })
  eq(child.lua_get([[require("codediff.ui.lifecycle").get_session(...) == nil]], { old.tab }), true)
  eq(child.api.nvim_buf_is_valid(old.buf), true)
  eq(child.api.nvim_win_is_valid(shown_in), true)
  eq(child.api.nvim_win_get_buf(shown_in), old.buf)
end

T["view"]["should delete the closed review tab's revision buffer when no window shows it"] = function()
  start()
  open_review()
  local old = child.lua_get(OLD_SIDE)
  child.cmd("tabnew")
  child.cmd("noautocmd " .. child.api.nvim_tabpage_get_number(old.tab) .. "tabclose")
  child.lua([[require("fathom.pr")._review_tab_release(...)]], { old.tab })
  eq(child.lua_get([[require("codediff.ui.lifecycle").get_session(...) == nil]], { old.tab }), true)
  eq(child.api.nvim_buf_is_valid(old.buf), false)
end

T["view"]["should do nothing when the tab has no codediff session"] = function()
  start()
  child.lua([[require("fathom.pr")._review_tab_release(vim.api.nvim_get_current_tabpage())]])
  child.lua([[require("fathom.pr")._review_tab_release(99999)]])
  eq(#child.api.nvim_list_tabpages(), 1)
end

-- The flake behind "timed out waiting for the reopened diff": the new tab shows
-- the old side's revision buffer (reused by name) before its session records
-- it, and only then is the old tab let go. Made certain here: the new session
-- is hidden from fathom until its pane shows that buffer, and codediff records
-- its buffers only after reset_view is done.
T["view"]["should keep the reopened diff when the new tab shows the old side's buffer before codediff records it"] = function()
  start()
  open_review()
  local old = child.lua_get(OLD_SIDE)
  child.lua([[
    local old_buf = ...
    local lifecycle = require("codediff.ui.lifecycle")
    local get_session, update_buffers = lifecycle.get_session, lifecycle.update_buffers
    local reviewing = require("fathom.pr").session.tab
    local function shows_old(tab)
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.api.nvim_win_get_buf(win) == old_buf then
          return true
        end
      end
      return false
    end
    -- Hidden from fathom only: codediff finds its own sessions this way too.
    lifecycle.get_session = function(tab)
      local sess = get_session(tab)
      local caller = debug.getinfo(2, "S").source
      if sess and caller:find("fathom/pr.lua", 1, true) and tab ~= reviewing and vim.api.nvim_tabpage_is_valid(tab) and not shows_old(tab) then
        return nil
      end
      return sess
    end
    lifecycle.update_buffers = function(...)
      local args = { ... }
      if args[1] == reviewing then
        return update_buffers(...)
      end
      vim.defer_fn(function()
        update_buffers(unpack(args))
      end, 300)
    end
  ]], { old.buf })
  child.cmd("Fathom view reset")
  E.wait_for(REOPENED, "the reopened diff", 15000)
  eq(child.lua_get([[require("codediff.ui.lifecycle").get_session(require("fathom.pr").session.tab) ~= nil]]), true)
  eq(child.api.nvim_buf_is_valid(old.buf), true)
  vim.uv.sleep(400) -- the deferred recording landed; the diff is still whole
  eq(child.lua_get(REOPENED), true)
end

T["view"]["should warn outside a pull request review"] = function()
  start()
  child.cmd("Fathom view reset")
  expect_match(notes(), "Not in a pull request review")
end

T["view"]["should hold :wqa and :q while the review reopens instead of quitting neovim"] = function()
  start()
  open_review()
  -- While reset_view opens it, the new tab is current but not yet the review's.
  child.lua([[require("fathom.pr").session.view_reopening = true]])
  child.cmd("tabnew")
  local tabs = #child.api.nvim_list_tabpages()
  child.type_keys(":wqa<CR>")
  child.type_keys(":q<CR>")
  eq(child.lua_get(IN_REVIEW), true)
  eq(#child.api.nvim_list_tabpages(), tabs)
  expect_match(notes(), "The review is reopening; finish it once the diff shows", true)
  child.lua([[require("fathom.pr").session.view_reopening = nil]])
end

T["view"]["should reject an unknown view action"] = function()
  start()
  child.cmd("Fathom view sideways")
  expect_match(notes(), "Unknown view action: sideways")
end

T["exit"]["should keep :q's meaning outside the review tab"] = function()
  start()
  open_review()
  child.cmd("tabnew")
  child.type_keys(":q<CR>")
  eq(child.lua_get(ON_FINISH), false)
  eq(#child.api.nvim_list_tabpages(), 2)
end

T["exit"]["should leave :wq to the comment popup"] = function()
  start()
  open_review()
  child.type_keys("1G", "\\va")
  E.wait_for(E.IN_POPUP, "the comment popup")
  child.type_keys("popup note", "<Esc>", ":wq<CR>")
  E.wait_for(E.BACK_IN_DIFF, "the diff")
  eq(child.lua_get(ON_FINISH), false)
  eq(child.lua_get([[require("fathom.drafts").review_current().drafts[1].body]]), "popup note")
end

T["exit"]["should not expand :qa! in the review tab"] = function()
  start()
  open_review()
  child.type_keys(":qa!")
  eq(child.fn.getcmdline(), "qa!")
  child.type_keys("<Esc>")
end

T["exit"]["should refuse :qa when a file has unsaved changes"] = function()
  start()
  open_review()
  vim.fn.writefile({ "b" }, agent .. "/b.txt")
  child.lua([[
    local buf = vim.fn.bufadd(...)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved" })
  ]], { agent .. "/b.txt" })
  child.type_keys(":qa<CR>")
  eq(child.lua_get(ON_FINISH), false)
  expect_match(notes(), "Unsaved changes in")
end

T["exit"]["should save files on :wqa"] = function()
  start()
  open_review()
  child.lua([[
    local buf = vim.fn.bufadd(...)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "saved" })
  ]], { agent .. "/b.txt" })
  finish_screen("wqa")
  eq(vim.fn.readfile(agent .. "/b.txt"), { "saved" })
end

T["finish"] = MiniTest.new_set()

local FINISH = [[require("fathom.ui.finish")._current()]]

-- In the child: quitting Neovim after a send to the agent is recorded instead.
local function quit_stub()
  child.lua([[_G.quit_called = false; require("fathom.agent").quit = function() _G.quit_called = true end]])
end

T["finish"]["should resume a paused review with its edits without asking"] = function()
  start()
  open_review()
  edit_agent()
  finish_screen()
  child.type_keys("\\q")
  E.wait_for(NO_SESSION, "the review to pause")
  eq(vim.fn.readfile(state_dir() .. "/worktree"), { agent })
  open_review()
  eq(child.lua_get("#_G.prompts"), 0)
  eq(child.api.nvim_win_get_config(0).relative, "")
  expect_match(notes(), "Resuming #7: 0 comments, 0 reviewed, 1 edited")
  eq(dirty(agent), true)
end

T["finish"]["should archive the drafts on x and start fresh on the next open"] = function()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "gone" })]])
  finish_screen()
  child.type_keys("\\x")
  E.wait_for(NO_SESSION, "the review to end")
  expect_match(notes(), "Archived 1 draft of #7")
  local archived = child.lua_get([[require("fathom.core.review").review_archive_list(...)]], { slug() })
  eq(#archived, 1)
  local saved = vim.json.decode(table.concat(vim.fn.readfile(archived[1]), "\n"))
  eq(saved.drafts[1].body, "gone")
  eq(saved.drafts[1].anchor.path, "a.txt")
  child.lua("_G.notes = {}")
  open_review()
  expect_no_match(notes(), "Resuming")
  eq(child.lua_get([[require("fathom.drafts").count()]]), 0)
end

T["finish"]["should take drafts only from the review file and leave an earlier fathom's comment store alone"] = function()
  start()
  -- What the comment store kept for #7 before the review files: never read, never removed.
  local old = state_dir() .. "/comments.json"
  vim.fn.mkdir(state_dir(), "p")
  vim.fn.writefile({ vim.json.encode({ ["a.txt"] = { { id = "comment_1_1", file = "a.txt", line = 1, type = "issue", text = "from the old store" } } }) }, old)
  open_review()
  eq(child.lua_get([[require("fathom.drafts").count()]]), 0)
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 3, type = "note", body = "from the review file" })]])
  finish_screen()
  local text = finish_text()
  expect_match(text, "from the review file", true)
  expect_no_match(text, "from the old store", true)
  child.type_keys("\\x")
  E.wait_for(NO_SESSION, "the review to end")
  eq(vim.fn.filereadable(old), 1)
  expect_match(table.concat(vim.fn.readfile(old), "\n"), "from the old store", true)
end

T["finish"]["should keep comments and the review body across a pause"] = function()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "keep me" })]])
  finish_screen()
  child.type_keys("iA body worth keeping.<Esc>", ":w<CR>")
  expect_match(finish_text(), "A body worth keeping.")
  child.type_keys("\\q")
  E.wait_for(NO_SESSION, "the review to pause")
  open_review()
  expect_match(notes(), "Resuming #7: 1 comments")
  eq(child.lua_get([[require("fathom.drafts").review_current().drafts[1].body]]), "keep me")
  finish_screen()
  expect_match(finish_text(), "A body worth keeping.")
end

T["finish"]["should keep edits uncommitted and treat them as yours after x"] = function()
  start()
  open_review()
  edit_agent()
  finish_screen()
  child.type_keys("\\x")
  E.wait_for(NO_SESSION, "the review to end")
  eq(dirty(agent), true)
  expect_match(notes(), "kept your edits to 1 file%(s%) uncommitted")
  eq(vim.fn.filereadable(state_dir() .. "/comments.json"), 0)
  open_review()
  eq(dirty(agent), true)
end

T["finish"]["should remove the review's state after x when there are no edits"] = function()
  start()
  open_review()
  finish_screen()
  child.type_keys("\\x")
  E.wait_for(NO_SESSION, "the review to end")
  eq(vim.fn.isdirectory(state_dir()), 0)
end

T["finish"]["should go back to the review on :q and :wq without ending or sending it"] = function()
  start()
  open_review()
  finish_screen()
  for _, quit in ipairs({ ":q<CR>", ":wq<CR>" }) do
    child.type_keys("iWords", "<Esc>", quit)
    E.wait_for(FINISH .. " == nil", "the screen to close")
    eq(child.lua_get(IN_REVIEW), true)
    eq(log_read("check.log"), "")
    finish_screen()
  end
  expect_match(finish_text(), "WordsWords", true)
end

T["finish"]["should submit to GitHub on enter with the comments and the chosen decision"] = function()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "hi there" })]])
  finish_screen()
  expect_match(finish_text(), "● GitHub %(<leader>g%)")
  expect_match(finish_text(), "Comment on GitHub")
  child.type_keys("\\r")
  expect_match(finish_text(), "Request changes on GitHub")
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the review to end")
  -- The check, the review with its line thread, the submit: three requests.
  eq({ log_count("check.log"), log_count("create.log"), log_count("adds.log"), log_count("submit.log") }, { 1, 1, 0, 1 })
  local create = log_read("create.log")
  expect_match(create, "commit=" .. vim.trim(E.git(agent, "rev-parse", "HEAD")), true)
  expect_match(create, "p1=a.txt", true)
  expect_match(create, "b1=hi there", true)
  expect_match(create, "l1=1", true)
  expect_match(log_read("submit.log"), "event:REQUEST_CHANGES", true)
  expect_match(notes(), "Requested changes on GitHub %(#7%)")
  -- Recorded as done in the archived review.
  local archived = child.lua_get([[require("fathom.core.review").review_archive_list(...)]], { slug() })
  local saved = vim.json.decode(table.concat(vim.fn.readfile(archived[1]), "\n"))
  eq(saved.submission.state, "done")
  eq(saved.submission.review_id, "PRR_7")
end

-- What GitHub says of merging #7, whose head is the reviewed commit.
local function write_merge_status(fields)
  local pr = vim.tbl_extend("force", {
    id = "PR_7", state = "OPEN", isDraft = false, mergeable = "MERGEABLE", mergeStateStatus = "CLEAN",
    headRefOid = vim.trim(E.git(agent, "rev-parse", "HEAD")), baseRefName = "main",
  }, fields or {})
  vim.fn.writefile({ vim.json.encode({ data = { repository = {
    mergeCommitAllowed = true, squashMergeAllowed = true, rebaseMergeAllowed = true, viewerPermission = "ADMIN", pullRequest = pr,
  } } }) }, T_DIR .. "/merge.json")
end

local ON_MERGE = [[vim.bo.filetype == "fathom_merge"]]
local BUFFER_TEXT = [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")]]

-- Approve #7 and wait until the merge screen shows `text`.
local function approve_until(text)
  start()
  write_merge_status()
  open_review()
  finish_screen()
  child.type_keys("\\a", "\\<CR>")
  E.wait_for(ON_MERGE, "the merge screen")
  E.wait_for(BUFFER_TEXT .. ":find(" .. vim.inspect(text) .. ", 1, true) ~= nil", "the merge screen to show " .. text)
end

T["finish"]["should approve with an empty body, and merge on a key"] = function()
  approve_until("m  Create a merge commit")
  expect_match(log_read("submit.log"), "event:APPROVE", true)
  expect_match(log_read("submit.log"), "-f body= ", true)
  eq(log_read("merge.log"), "")
  child.type_keys("m")
  E.wait_for(NO_SESSION, "the review to end")
  eq(log_count("merge.log"), 1)
  expect_match(log_read("merge.log"), "mergeMethod:MERGE", true)
  expect_match(log_read("merge.log"), "commit=" .. vim.trim(E.git(agent, "rev-parse", "HEAD")), true)
  expect_match(notes(), "Approved on GitHub (#7). Merged into main", true)
end

T["finish"]["should end the review without merging on q"] = function()
  approve_until("q  Do not merge")
  child.type_keys("q")
  E.wait_for(NO_SESSION, "the review to end")
  eq(log_read("merge.log"), "")
  expect_no_match(notes(), "Merged into", true)
end

T["finish"]["should stay on the merge screen with the reason when GitHub refuses"] = function()
  vim.fn.writefile({}, T_DIR .. "/merge.fail")
  approve_until("m  Create a merge commit")
  child.type_keys("m")
  E.wait_for(BUFFER_TEXT .. [[:find("merge refused", 1, true) ~= nil]], "the reason")
  child.type_keys("q")
  E.wait_for(NO_SESSION, "the review to end")
end

T["finish"]["should request changes with a sentence of its own when nothing is written"] = function()
  start()
  open_review()
  finish_screen()
  child.type_keys("\\r")
  expect_match(finish_text(), 'Request changes on GitHub: "I am requesting changes."', true)
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the review to end")
  expect_match(log_read("submit.log"), "event:REQUEST_CHANGES", true)
  expect_match(log_read("submit.log"), "body=I am requesting changes.", true)
end

T["finish"]["should comment with a sentence of its own when nothing is written"] = function()
  start()
  open_review()
  finish_screen()
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the review to end")
  expect_match(log_read("submit.log"), "event:COMMENT", true)
  expect_match(log_read("submit.log"), "body=I have reviewed these changes and have no comments.", true)
end

T["finish"]["should show the PR's text on <leader>d and come back to the review on q"] = function()
  start()
  open_review()
  finish_screen()
  child.type_keys("\\d")
  eq(child.bo.filetype, "fathom_overview")
  child.type_keys("q")
  E.wait_for(ON_FINISH, "the finish screen")
  child.type_keys("i", "a summary", "<Esc>")
  expect_match(finish_text(), "a summary", true)
end

T["finish"]["should keep the screen and the comments when gh fails"] = function()
  vim.fn.writefile({}, T_DIR .. "/submit.fail")
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "hi" })]])
  finish_screen()
  child.type_keys("\\<CR>")
  finish_wait_text("Retry: comment on GitHub", "the retry line")
  expect_match(finish_text(), "review failed")
  eq(child.lua_get(ON_FINISH), true)
  eq(child.lua_get([[require("fathom.drafts").count()]]), 1)
  -- The interrupted submit is recorded with its review id.
  local saved = child.lua_get([[require("fathom.core.review").review_load_pr(...).submission]], { slug(), 7 })
  eq(saved.state, "submitting")
  eq(saved.review_id, "PRR_7")
end

T["finish"]["should resume an interrupted submit after reopening without creating a second review"] = function()
  vim.fn.writefile({}, T_DIR .. "/submit.fail")
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "resume me" })]])
  finish_screen()
  child.type_keys("\\<CR>")
  finish_wait_text("Retry: comment on GitHub", "the retry line")
  child.type_keys("\\q")
  E.wait_for(NO_SESSION, "the review to pause")
  vim.fn.delete(T_DIR .. "/submit.fail")
  open_review()
  finish_screen()
  expect_match(finish_text(), "Comment on GitHub (resumes the interrupted submit)", true)
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the review to end")
  eq(log_count("create.log"), 1)
  eq(log_count("submit.log"), 2)
  -- The second check asked for the recorded review.
  expect_match(log_read("check.log"), "review=PRR_7", true)
end

T["finish"]["should refuse to archive while a submit is interrupted"] = function()
  vim.fn.writefile({}, T_DIR .. "/submit.fail")
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "keep me" })]])
  finish_screen()
  child.type_keys("\\<CR>")
  finish_wait_text("Retry: comment on GitHub", "the retry line")
  child.type_keys("\\x")
  expect_match(notes(), "resume it %(<leader>Enter%) or finish it on GitHub before archiving")
  eq(child.lua_get(ON_FINISH), true)
  eq(child.lua_get([[require("fathom.drafts").count()]]), 1)
end

T["finish"]["should unlock the drafts when the submit failed before anything was sent"] = function()
  vim.fn.writefile({}, T_DIR .. "/check.fail")
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "never sent" })]])
  finish_screen()
  child.type_keys("\\<CR>")
  finish_wait_text("Retry: comment on GitHub", "the retry line")
  local saved = child.lua_get([[require("fathom.core.review").review_load_pr(...)]], { slug(), 7 })
  eq(saved.submission, nil)
  expect_no_match(finish_text(), "resumes the interrupted submit", true)
  -- Not interrupted, so x archives.
  child.type_keys("\\x")
  E.wait_for(NO_SESSION, "the review to end")
end

T["finish"]["should retry only the destinations that failed"] = function()
  vim.fn.writefile({}, T_DIR .. "/submit.fail")
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "issue", body = "retry me" })]])
  finish_screen()
  child.type_keys("\\y")
  expect_match(finish_text(), "Comment on GitHub and copy to the clipboard")
  child.type_keys("\\<CR>")
  finish_wait_text("Retry: comment on GitHub", "the retry line")
  -- The clipboard got the export and is switched off; GitHub stays on.
  expect_match(child.fn.getreg("+"), "retry me")
  expect_match(finish_text(), "○ Clipboard %(<leader>y%)")
  expect_match(finish_text(), "● GitHub %(<leader>g%)")
  child.fn.setreg("+", "untouched")
  vim.fn.delete(T_DIR .. "/submit.fail")
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the review to end")
  eq(child.fn.getreg("+"), "untouched")
  expect_match(log_read("create.log"), "retry me", true)
  eq(log_count("create.log"), 1)
end

T["finish"]["should send to the agent prompt on enter and quit when opened from pi's prompt"] = function()
  start()
  vim.fn.mkdir(T_DIR .. "/pi-editor-1", "p")
  local prompt = T_DIR .. "/pi-editor-1/prompt.md"
  vim.fn.writefile({ "draft", "" }, prompt)
  child.cmd("edit " .. prompt)
  quit_stub()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "hi there" })]])
  finish_screen()
  expect_match(finish_text(), "● Agent prompt %(<leader>p%)")
  expect_match(finish_text(), "○ GitHub %(<leader>g%)")
  expect_match(finish_text(), "Send to pi")
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the review to end")
  local text = table.concat(vim.fn.readfile(prompt), "\n")
  expect_match(text, "^draft\n\n")
  expect_match(text, "`a.txt:1` %- hi there")
  eq(child.lua_get("_G.quit_called"), true)
  eq(child.api.nvim_buf_get_name(0), prompt)
  eq(log_read("check.log"), "")
end

T["finish"]["should approve on GitHub from an agent's prompt, merge, and tell the agent both"] = function()
  start()
  write_merge_status()
  vim.fn.mkdir(T_DIR .. "/pi-editor-1", "p")
  local prompt = T_DIR .. "/pi-editor-1/prompt.md"
  vim.fn.writefile({ "draft" }, prompt)
  child.cmd("edit " .. prompt)
  quit_stub()
  open_review()
  finish_screen()
  child.type_keys("\\a")
  expect_match(finish_text(), "● GitHub (<leader>g)", true)
  child.type_keys("\\<CR>")
  E.wait_for(BUFFER_TEXT .. [[:find("s  Squash and merge", 1, true) ~= nil]], "the merge screen")
  eq(child.lua_get("_G.quit_called"), false)
  child.type_keys("s")
  E.wait_for(NO_SESSION, "the review to end")
  expect_match(log_read("merge.log"), "mergeMethod:SQUASH", true)
  eq(vim.fn.readfile(prompt), { "draft", "", "I approve these changes.", "", "I merged #7 into main." })
  eq(child.lua_get("_G.quit_called"), true)
end

T["finish"]["should offer the agent prompt when Claude Code's variables are set and the buffer is a temp markdown file"] = function()
  start()
  local prompt = T_DIR .. "/claude-prompt-1.md"
  vim.fn.writefile({ "draft" }, prompt)
  child.lua([[vim.env.CLAUDECODE = "1"]])
  child.cmd("edit " .. prompt)
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "hi" })]])
  finish_screen()
  expect_match(finish_text(), "● Agent prompt %(<leader>p%)")
  expect_match(finish_text(), "Send to Claude Code")
end

T["finish"]["should hide the agent prompt when :Fathom runs from a source file, even inside an agent"] = function()
  start()
  child.lua([[vim.env.CLAUDECODE = "1"; vim.env.AI_AGENT = "claude-code_2"]])
  local source = T_DIR .. "/main.lua"
  vim.fn.writefile({ "return 1" }, source)
  child.cmd("edit " .. source)
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "hi" })]])
  finish_screen()
  expect_no_match(finish_text(), "Agent prompt")
  expect_match(finish_text(), "● GitHub %(<leader>g%)")
end

T["finish"]["should hide the agent prompt for a markdown file when no agent is detected"] = function()
  start()
  local notes_file = T_DIR .. "/notes.md"
  vim.fn.writefile({ "notes" }, notes_file)
  child.cmd("edit " .. notes_file)
  open_review()
  finish_screen()
  expect_no_match(finish_text(), "Agent prompt")
end

T["finish"]["should say the review has unpushed commits and which drafts move to the body"] = function()
  edit_agent()
  E.git(agent, "commit", "-q", "-am", "unpushed")
  local pr_head = vim.trim(E.git(origin, "rev-parse", "feature")):sub(1, 7)
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "on a pushed line" })]])
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 4, type = "issue", body = "on the unpushed line" })]])
  finish_screen()
  finish_wait_text("1 unpushed", "the unpushed count")
  local text = finish_text()
  expect_match(text, "Comment on GitHub at " .. pr_head .. " (1 draft moves to the body)", true)
  expect_match(text, "a.txt:4  unpushed → body", true)
  expect_no_match(text, "a.txt:1  unpushed", true)
  -- Off GitHub, nothing moves; the header still says so.
  child.type_keys("\\g", "\\y")
  expect_no_match(finish_text(), "→ body", true)
  expect_match(finish_text(), "1 unpushed", true)
  child.type_keys("\\g")
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the review to end")
  -- Against the PR head: the pushed line as a thread, the unpushed one in the body.
  local create = log_read("create.log")
  expect_match(create, "commit=" .. vim.trim(E.git(origin, "rev-parse", "feature")), true)
  expect_match(create, "b1=on a pushed line", true)
  expect_no_match(create, "unpushed line", true)
  expect_match(log_read("submit.log"), "`a.txt:4` - on the unpushed line", true)
  expect_match(child.fn.getreg("+"), "`a.txt:4` - on the unpushed line", true)
end

T["finish"]["should not mention unpushed commits when the review's commit is on GitHub"] = function()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "hi" })]])
  finish_screen()
  vim.uv.sleep(300)
  expect_no_match(finish_text(), "unpushed", true)
  expect_match(finish_text(), "⏎  Comment on GitHub\n", true)
end

T["finish"]["should toggle destinations and show drafts with their code and full text"] = function()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "issue", body = "first line\nmore text" })]])
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 3, type = "note", body = "second" })]])
  finish_screen()
  expect_match(finish_text(), "1  two")
  expect_match(finish_text(), "more text")
  expect_match(finish_text(), "3  y")
  child.type_keys("\\g")
  expect_match(finish_text(), "Destination(s): <leader>g or <leader>y", true)
  child.type_keys("\\y")
  expect_match(finish_text(), "Copy to the clipboard")
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the review to end")
  expect_match(child.fn.getreg("+"), "`a.txt:1` %- first line")
  eq(log_read("check.log"), "")
end

-- Two drafts on a.txt, the finish screen open.
local function finish_with_drafts()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "one" })]])
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 2, type = "note", body = "two" })]])
  finish_screen()
end

-- The drafts in the review file, as "id body".
local function drafts_saved()
  return child.lua_get(
    [[vim.tbl_map(function(d) return d.id .. " " .. d.body end, require("fathom.core.review").review_load_pr(...).drafts)]],
    { slug(), 7 }
  )
end

T["finish"]["should edit a comment in place with Vim's keys and save it"] = function()
  finish_with_drafts()
  child.type_keys("/one<CR>", "cip", "better", "<Esc>")
  eq(drafts_saved(), { "d1 better", "d2 two" })
  child.type_keys("u")
  eq(drafts_saved(), { "d1 one", "d2 two" })
  child.type_keys("<C-r>")
  eq(drafts_saved(), { "d1 better", "d2 two" })
end

T["finish"]["should delete a comment with dd on its heading, bring it back with u, and archive it"] = function()
  finish_with_drafts()
  local ARCHIVED = [[#require("fathom.core.review").review_archive_list(...)]]
  child.type_keys("/a.txt:1<CR>", "dd")
  eq(drafts_saved(), { "d2 two" })
  expect_no_match(finish_text(), "one", true)
  eq(child.lua_get(ARCHIVED, { slug() }), 1)
  child.type_keys("u")
  eq(drafts_saved(), { "d1 one", "d2 two" })
  expect_match(finish_text(), "a.txt:1\n1  two\n\none", true)
  eq(child.lua_get(ARCHIVED, { slug() }), 0)
  child.type_keys("<C-r>")
  eq(drafts_saved(), { "d2 two" })
  eq(child.lua_get(ARCHIVED, { slug() }), 1)
end

T["finish"]["should write under the heading when inserting on it and keep it whole otherwise"] = function()
  finish_with_drafts()
  child.type_keys("/a.txt:1<CR>", "iNot ", "<Esc>")
  eq(drafts_saved(), { "d1 Not one", "d2 two" })
  for _, keys in ipairs({ { "ccgone<Esc>" }, { "D" }, { "0x" }, { "kJ" }, { "yyp" }, { "A<C-u><BS><BS><Esc>" } }) do
    child.type_keys("gg", "/a.txt:1<CR>", unpack(keys))
    child.type_keys("<Esc>")
    expect_match(finish_text(), "note  a.txt:1\n", true)
    eq(#drafts_saved(), 2)
  end
end

T["finish"]["should leave Vim's keys alone in the list"] = function()
  finish_with_drafts()
  local mapped = child.lua_get([[vim.tbl_map(function(map) return map.lhs end, vim.api.nvim_buf_get_keymap(0, "n"))]])
  eq(#mapped > 0, true)
  for _, lhs in ipairs(mapped) do
    expect_match(lhs, "^\\")
  end
end

T["finish"]["should fold a comment to one line and list the keys on <leader>?"] = function()
  finish_with_drafts()
  child.type_keys("/a.txt:1<CR>", "zc")
  eq(child.lua_get([[vim.fn.foldclosedend(".") - vim.fn.foldclosed(".")]]), 3)
  eq(child.lua_get([[vim.fn.foldclosed(vim.fn.line("$"))]]), -1)
  child.type_keys("\\?")
  local keys = table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  expect_match(keys, "<leader><CR>%s+Send")
  expect_match(keys, "<leader>r%s+Request Changes")
  child.type_keys("q")
  eq(child.lua_get(ON_FINISH), true)
end

T["finish"]["should move the comment under the cursor into the body and back with u"] = function()
  finish_with_drafts()
  child.type_keys("G", "\\b")
  eq(drafts_saved(), { "d1 one" })
  expect_match(finish_text(), "- **[NOTE]** `a.txt:2` - two", true)
  child.type_keys("u")
  eq(drafts_saved(), { "d1 one", "d2 two" })
  expect_no_match(finish_text(), "[NOTE]", true)
end

T["finish"]["should open the comment under the cursor in the diff with <leader>o"] = function()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 3, type = "note", body = "look here" })]])
  finish_screen()
  child.type_keys("\\o")
  expect_match(notes(), "Put the cursor on a comment first", true)
  child.type_keys("G", "\\o")
  E.wait_for([[require("fathom.ui.finish")._current() == nil and vim.api.nvim_win_get_cursor(0)[1] == 3]], "the draft in the diff")
  eq(child.lua_get(IN_REVIEW), true)
  eq(child.lua_get([[vim.api.nvim_get_current_win() == select(2, require("codediff.ui.lifecycle").get_windows(vim.api.nvim_get_current_tabpage()))]]), true)
end

T["finish"]["should keep a draft deleted with dd in the archive and bring it back with :Fathom restore"] = function()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "issue", body = "Two is wrong" })]])
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 3, type = "note", body = "keep" })]])
  finish_screen()
  child.type_keys("/a.txt:1<CR>", "dd")
  expect_no_match(finish_text(), "Two is wrong", true)
  expect_match(notes(), "Deleted the comment; u or :Fathom restore brings it back", true)
  eq(child.lua_get([[require("fathom.drafts").count()]]), 1)
  -- Its copy of the review would overwrite the draft brought back.
  child.cmd("Fathom restore")
  expect_match(notes(), "Close the finish screen (:q) first, then :Fathom restore", true)
  child.type_keys(":q<CR>")
  E.wait_for([[require("fathom.ui.finish")._current() == nil]], "the finish screen to close")
  answers("issue a.txt:1 - Two is wrong (deleted ")
  child.cmd("Fathom restore")
  E.wait_for([[table.concat(_G.notes, "\n"):find("Restored issue a.txt:1", 1, true) ~= nil]], "the restore")
  eq(child.lua_get([[require("fathom.pr").restore_items(require("fathom.pr").session.repo.slug, 7)]]), {})
  finish_screen()
  expect_match(finish_text(), "Two is wrong", true)
  expect_match(finish_text(), "keep", true)
  child.type_keys(":q<CR>")
  E.wait_for([[require("fathom.ui.finish")._current() == nil]], "the finish screen to close")
  child.cmd("Fathom restore")
  expect_match(notes(), "Nothing archived for #7", true)
end

T["finish"]["should treat closing the review tab another way as a pause"] = function()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "kept" })]])
  child.cmd("tabclose")
  E.wait_for(NO_SESSION, "the session to end")
  -- The draft stays in the PR's review file for the next open.
  local saved = child.lua_get([[require("fathom.core.review").review_load_pr(...)]], { slug(), 7 })
  eq(saved.drafts[1].body, "kept")
end

T["merged"] = MiniTest.new_set()

-- Merge PR 7 on origin, after a second commit that puts a line on top of
-- a.txt: base one/x/y, first commit two/x/y, second zero/two/x/y. Returns
-- the commits. With `fetched`, the clone has main as it is after the merge.
local function pr_merge(fetched)
  local seed = T_DIR .. "/seed"
  local oid = function(rev)
    return vim.trim(E.git(seed, "rev-parse", rev))
  end
  local oids = { base = oid("main"), first = oid("feature") }
  vim.fn.writefile({ "zero", "two", "x", "y" }, seed .. "/a.txt")
  E.git(seed, "commit", "-q", "-am", "second")
  oids.head = oid("HEAD")
  E.git(seed, "push", "-q", origin, "feature")
  E.git(origin, "update-ref", "refs/pull/7/head", "refs/heads/feature")
  E.git(repo, "fetch", "-q", "origin")
  E.git(agent, "merge", "-q", "--ff-only", "origin/feature")
  E.git(seed, "checkout", "-q", "main")
  E.git(seed, "merge", "-q", "--no-ff", "-m", "Merge pull request #7", "feature")
  E.git(seed, "push", "-q", origin, "main")
  if fetched then
    E.git(repo, "fetch", "-q", "origin")
  end
  return oids
end

local PICKING = [[vim.api.nvim_win_get_config(0).relative ~= "" and vim.api.nvim_get_current_line():find("whole PR", 1, true) ~= nil]]

local function old_side()
  return child.lua_get([[(function()
    local buf = require("codediff.ui.lifecycle").get_buffers(require("fathom.pr").session.tab)
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end)()]])
end

T["merged"]["should say the pr is merged and show all of it when the whole pr is picked"] = function()
  local oids = pr_merge(true)
  start()
  child.cmd("Fathom 7")
  E.wait_for(PICKING, "the base picker", 15000)
  local title = child.lua_get([[vim.api.nvim_win_get_config(0).title[1][1] ]])
  expect_match(title, "#7 is already merged into main", true)
  local lines = child.api.nvim_buf_get_lines(0, 0, -1, false)
  eq(#lines, 2)
  expect_match(lines[1], oids.base:sub(1, 7), true)
  expect_match(lines[2], "feature", true)
  child.type_keys("\\<CR>")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
  eq(old_side(), { "one", "x", "y" })
end

T["merged"]["should show only what came after the commit picked, and place drafts on GitHub's diff"] = function()
  local oids = pr_merge(true)
  start()
  child.cmd("Fathom 7")
  E.wait_for(PICKING, "the base picker", 15000)
  child.type_keys("j", "<CR>")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
  eq(old_side(), { "two", "x", "y" })
  eq(child.lua_get([[require("fathom.pr").session.base_shown]]), oids.first)
  child.lua([[
    local drafts = require("fathom.drafts")
    drafts.draft_add({ path = "a.txt", line = 1, side = "LEFT", type = "note", body = "only in the first commit" })
    drafts.draft_add({ path = "a.txt", line = 2, side = "LEFT", type = "note", body = "since the base" })
  ]])
  finish_screen()
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the submit", 10000)
  -- "two" is not on the PR's old side; "x" is, on the same line.
  expect_match(log_read("create.log"), "since the base", true)
  expect_no_match(log_read("create.log"), "only in the first commit", true)
  expect_match(log_read("submit.log"), "only in the first commit", true)
end

T["merged"]["should open nothing when the picker is closed"] = function()
  pr_merge(true)
  start()
  child.cmd("Fathom 7")
  E.wait_for(PICKING, "the base picker", 15000)
  child.type_keys("\\q")
  E.wait_for([[vim.api.nvim_win_get_config(0).relative == ""]], "the picker to close")
  vim.uv.sleep(200)
  eq(child.lua_get(NO_SESSION), true)
  eq(#child.api.nvim_list_tabpages(), 1)
  eq(vim.fn.isdirectory(state_dir()), 0)
end

T["merged"]["should carry old-side drafts when the review is opened again against another commit"] = function()
  local oids = pr_merge(true)
  start()
  child.cmd("Fathom 7")
  E.wait_for(PICKING, "the base picker", 15000)
  child.type_keys("\\<CR>")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
  child.lua([[
    local drafts = require("fathom.drafts")
    drafts.draft_add({ path = "a.txt", line = 1, side = "LEFT", type = "note", body = "on one" })
    drafts.draft_add({ path = "a.txt", line = 3, side = "LEFT", type = "note", body = "on y" })
  ]])
  finish_screen()
  child.type_keys("\\q")
  E.wait_for(NO_SESSION, "the pause")
  child.cmd("Fathom 7")
  E.wait_for(PICKING, "the base picker again", 15000)
  child.type_keys("j", "<CR>")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  local saved = child.lua_get([[require("fathom.core.review").review_load_pr(...)]], { slug(), 7 })
  eq(saved.base, oids.first)
  eq({ saved.drafts[1].outdated, saved.drafts[2].outdated }, { true, nil })
  expect_match(notes(), "#7 is compared against " .. oids.first:sub(1, 7) .. " now: 1 outdated", true)

  -- The next open starts on the commit picked last.
  finish_screen()
  child.type_keys("\\q")
  E.wait_for(NO_SESSION, "the pause")
  child.cmd("Fathom 7")
  E.wait_for([[vim.api.nvim_win_get_config(0).relative ~= "" and vim.api.nvim_get_current_line():find("since", 1, true) == 1]], "the picker on the last choice", 15000)
end

T["merged"]["should keep the diff and say so when the pr is merged during the review"] = function()
  start()
  open_review()
  local shown = child.lua_get([[require("fathom.pr").session.base_shown]])
  pr_merge(true)
  child.lua([[
    local pr = require("fathom.pr")
    local snapshot = vim.deepcopy(pr.session.snapshot or {})
    snapshot.state, snapshot.base, snapshot.title, snapshot.body = "MERGED", "main", "Feature", ""
    pr._refresh_apply(pr.session, { done = true, snapshot = snapshot })
  ]])
  expect_match(notes(), "#7 is already merged into main", true)
  child.cmd("Fathom view reset")
  E.wait_for(REOPENED, "the reopened diff", 15000)
  eq(child.lua_get([[require("fathom.pr").session.base_shown]]), shown)
  eq(old_side(), { "one", "x", "y" })
end

T["forward"] = MiniTest.new_set()

-- Push a commit to the PR on origin: a.txt goes from two/x/y to TWO/inserted/x/y,
-- so line 1 is edited and line 3 (y) moves to line 4.
local function pr_push_moved()
  local seed = T_DIR .. "/seed"
  vim.fn.writefile({ "TWO", "inserted", "x", "y" }, seed .. "/a.txt")
  E.git(seed, "commit", "-q", "-am", "moved")
  E.git(seed, "push", "-q", origin, "feature")
  E.git(origin, "update-ref", "refs/pull/7/head", "refs/heads/feature")
  return vim.trim(E.git(origin, "rev-parse", "feature"))
end

-- A pull that names the new head: fetch it in the background and announce it.
local function pull_names(oid)
  child.lua([[
    local pr = require("fathom.pr")
    pr._head_oid_apply(pr.session, { head_oid = ... })
  ]], { oid })
end

T["forward"]["should carry a draft, mark another outdated and reopen the diff on the new head"] = function()
  start()
  open_review()
  local pinned = child.lua_get([[require("fathom.pr").session.pr_oid]])
  child.lua([[
    local drafts = require("fathom.drafts")
    _G.carried_id = drafts.draft_add({ path = "a.txt", line = 3, type = "note", body = "on y" }).id
    _G.outdated_id = drafts.draft_add({ path = "a.txt", line = 1, type = "issue", body = "on two" }).id
    -- Another draft on the same line as the carried one.
    drafts.draft_add({ path = "a.txt", line = 3, type = "question", body = "core draft" })
  ]])
  local new = pr_push_moved()
  pull_names(new)
  E.wait_for([[table.concat(_G.notes, "\n"):find("#7 moved 1 commit ahead", 1, true) ~= nil]], "the moved notice", 10000)
  eq(child.lua_get([[require("fathom.pr").session.pr_oid_remote]]), new)
  -- Not moving keeps the review on the commit read.
  eq(child.lua_get([[require("fathom.pr").session.pr_oid]]), pinned)

  child.cmd("Fathom forward")
  E.wait_for([[table.concat(_G.notes, "\n"):find("Moved #7 to", 1, true) ~= nil]], "the move", 10000)
  expect_match(notes(), "Moved #7 to " .. new:sub(1, 7) .. ": 2 drafts carried, 1 outdated", true)
  eq(child.lua_get([[require("fathom.pr").session.pr_oid]]), new)
  eq(vim.trim(E.git(agent, "rev-parse", "HEAD")), new)
  E.wait_for(REOPENED, "the reopened diff", 15000)

  local carried = child.lua_get(E.draft_expr("_G.carried_id"))
  eq({ carried.anchor.line, carried.outdated }, { 4, nil })
  local outdated = child.lua_get(E.draft_expr("_G.outdated_id"))
  eq({ outdated.anchor.line, outdated.outdated }, { 1, true })
  local saved = child.lua_get([[require("fathom.core.review").review_load_pr(...)]], { slug(), 7 })
  eq(saved.commit, new)
  eq(saved.drafts[3].anchor, { commit = new, path = "a.txt", side = "RIGHT", line = 4 })

  -- The finish screen marks it and keeps it from GitHub until it is fixed.
  finish_screen()
  local text = finish_text()
  expect_match(text, "outdated", true)
  expect_match(text, "1 outdated draft blocks GitHub", true)
  expect_match(text, "core draft", true)
  child.type_keys("\\<CR>")
  eq(log_read("check.log"), "")
end

T["forward"]["should send outdated drafts to the agent prompt, marked, and fix one with <leader>m and :Fathom move"] = function()
  start()
  vim.fn.mkdir(T_DIR .. "/pi-editor-1", "p")
  local prompt = T_DIR .. "/pi-editor-1/prompt.md"
  vim.fn.writefile({ "draft" }, prompt)
  child.cmd("edit " .. prompt)
  quit_stub()
  open_review()
  child.lua([[_G.outdated_id = require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "issue", body = "on two" }).id]])
  local new = pr_push_moved()
  pull_names(new)
  E.wait_for([[require("fathom.pr").session.pr_oid_remote ~= nil]], "the moved head", 10000)
  child.cmd("Fathom forward")
  E.wait_for([[table.concat(_G.notes, "\n"):find("Moved #7 to", 1, true) ~= nil]], "the move", 10000)
  E.wait_for(REOPENED, "the reopened diff", 15000)
  E.wait_ready("a.txt")

  -- <leader>m picks it; :Fathom move puts it on the cursor line.
  finish_screen()
  child.type_keys("G", "\\m")
  E.wait_for([[require("fathom.ui.finish")._current() == nil]], "the finish screen to close")
  E.wait_for([[require("fathom.pr").session.move_pending ~= nil]], "the picked draft")
  child.lua([[vim.wait(200)]])
  child.lua([[vim.api.nvim_win_set_cursor(0, { 1, 0 })]])
  child.cmd("Fathom move")
  local moved = child.lua_get(E.draft_expr("_G.outdated_id"))
  eq({ moved.anchor.line, moved.outdated }, { 1, nil })
  expect_match(notes(), "Moved the draft to a.txt:1", true)

  -- Outdated again for the prompt test: the export carries the marker.
  child.lua([[
    local core = require("fathom.core.review")
    local review = require("fathom.drafts").review_current()
    core.review_draft_find(review, _G.outdated_id).outdated = true
    assert(core.review_save(review))
  ]])
  finish_screen()
  expect_match(finish_text(), "Send to pi", true)
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the review to end")
  expect_match(table.concat(vim.fn.readfile(prompt), "\n"), "`a.txt:1` (outdated) - on two", true)
end

T["forward"]["should refuse to move while the worktree has uncommitted changes"] = function()
  start()
  open_review()
  local pinned = child.lua_get([[require("fathom.pr").session.pr_oid]])
  local new = pr_push_moved()
  pull_names(new)
  E.wait_for([[require("fathom.pr").session.pr_oid_remote ~= nil]], "the moved head", 10000)
  edit_agent()
  child.cmd("Fathom forward")
  E.wait_for([[table.concat(_G.notes, "\n"):find("uncommitted changes", 1, true) ~= nil]], "the refusal")
  expect_match(notes(), "has uncommitted changes; moving the review would carry them onto " .. new:sub(1, 7) .. ", a commit they were not made on. Commit or stash them first", true)
  eq(vim.trim(E.git(agent, "rev-parse", "HEAD")), pinned)
  eq(child.lua_get([[require("fathom.pr").session.pr_oid]]), pinned)
end

-- Force-push the PR on origin: a.txt becomes rewritten/x/y on top of main.
local function pr_push_rewritten()
  local seed = T_DIR .. "/seed"
  E.git(seed, "reset", "-q", "--hard", "main")
  vim.fn.writefile({ "rewritten", "x", "y" }, seed .. "/a.txt")
  E.git(seed, "commit", "-q", "-am", "rewritten")
  E.git(seed, "push", "-q", "-f", origin, "feature")
  E.git(origin, "update-ref", "refs/pull/7/head", "refs/heads/feature")
  return vim.trim(E.git(origin, "rev-parse", "feature"))
end

T["forward"]["should follow a rewritten pr head without force when the worktree has no commits of its own"] = function()
  start()
  open_review()
  child.lua([[_G.kept_id = require("fathom.drafts").draft_add({ path = "a.txt", line = 3, type = "note", body = "on y" }).id]])
  local new = pr_push_rewritten()
  pull_names(new)
  E.wait_for([[table.concat(_G.notes, "\n"):find("#7 was rewritten", 1, true) ~= nil]], "the rewritten notice", 10000)
  expect_match(notes(), "#7 was rewritten (now " .. new:sub(1, 7) .. "); <leader>vf or :Fathom forward moves the review to it", true)
  expect_no_match(notes(), "force", true)
  child.cmd("Fathom forward")
  E.wait_for([[table.concat(_G.notes, "\n"):find("Moved #7 to", 1, true) ~= nil]], "the move", 10000)
  eq(vim.trim(E.git(agent, "rev-parse", "HEAD")), new)
  eq(child.lua_get(E.draft_expr("_G.kept_id") .. ".anchor.line"), 3)
  E.wait_for(REOPENED, "the reopened diff", 15000)
end

T["forward"]["should ask for force when the pr head was rewritten and the worktree has commits of its own, and reset with force"] = function()
  edit_agent()
  E.git(agent, "commit", "-q", "-am", "unpushed")
  start()
  open_review()
  local pinned = child.lua_get([[require("fathom.pr").session.pr_oid]])
  child.lua([[_G.kept_id = require("fathom.drafts").draft_add({ path = "a.txt", line = 3, type = "note", body = "on y" }).id]])
  local new = pr_push_rewritten()
  pull_names(new)
  E.wait_for([[table.concat(_G.notes, "\n"):find("#7 was rewritten", 1, true) ~= nil]], "the rewritten notice", 10000)
  expect_match(notes(), "and the worktree has commits of its own; :Fathom forward force moves the review to it and takes them off the branch", true)
  child.cmd("Fathom forward")
  E.wait_for([[table.concat(_G.notes, "\n"):find("forward force resets", 1, true) ~= nil]], "the refusal")
  expect_match(notes(), "has commits of its own; :Fathom forward force resets feature to " .. new:sub(1, 7) .. ", taking them off the branch", true)
  eq(vim.trim(E.git(agent, "rev-parse", "HEAD")), pinned)
  child.cmd("Fathom forward force")
  E.wait_for([[table.concat(_G.notes, "\n"):find("Moved #7 to", 1, true) ~= nil]], "the move", 10000)
  eq(vim.trim(E.git(agent, "rev-parse", "HEAD")), new)
  eq(child.lua_get(E.draft_expr("_G.kept_id") .. ".anchor.line"), 3)
  E.wait_for(REOPENED, "the reopened diff", 15000)
end

T["forward"]["should follow a head rewritten before the open without force when the cache names the worktree's commit"] = function()
  local head = vim.trim(E.git(origin, "rev-parse", "feature"))
  write_pr("", nil, head)
  start()
  open_review()
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the pull to record the head")
  finish_screen()
  child.type_keys("\\q")
  E.wait_for(NO_SESSION, "the review to pause")
  -- The rewrite is fetched before the review opens again (the picker's fetch).
  local new = pr_push_rewritten()
  E.git(repo, "fetch", "-q", "origin", "+refs/pull/7/head:refs/fathom/origin/pr/7")
  -- GitHub names the new head now; only the cache still names the old one.
  write_pr("", nil, new)
  open_review()
  E.wait_for([[table.concat(_G.notes, "\n"):find("#7 was rewritten", 1, true) ~= nil]], "the rewritten notice", 10000)
  expect_no_match(notes(), "force", true)
  child.cmd("Fathom forward")
  E.wait_for([[table.concat(_G.notes, "\n"):find("Moved #7 to", 1, true) ~= nil]], "the move", 10000)
  eq(vim.trim(E.git(agent, "rev-parse", "HEAD")), new)
  E.wait_for(REOPENED, "the reopened diff", 15000)
end

T["forward"]["should say so when the pr head has not moved"] = function()
  start()
  open_review()
  child.cmd("Fathom forward")
  E.wait_for([[table.concat(_G.notes, "\n"):find("is still at", 1, true) ~= nil]], "the notice")
end

T["interrupted submit"] = MiniTest.new_set({ parametrize = { { "its plan" }, { "no plan, as earlier versions left it" } } })

-- Send `line` of a.txt with the create lost, and pause the review.
local function submit_interrupt(line, recorded)
  vim.fn.writefile({}, T_DIR .. "/create.fail")
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = ..., type = "note", body = "about two" })]], { line })
  finish_screen()
  child.type_keys("\\<CR>")
  finish_wait_text("Retry: comment on GitHub", "the retry line")
  child.type_keys("\\q")
  E.wait_for(NO_SESSION, "the review to pause")
  vim.fn.delete(T_DIR .. "/create.fail")
  if recorded ~= "its plan" then
    child.lua(
      [[local core = require("fathom.core.review")
      local review = core.review_load_pr(...)
      assert(review.submission.plan and review.submission.create_sent)
      review.submission.plan = nil
      assert(core.review_save(review))]],
      { slug(), 7 }
    )
  end
end

local function submit_resume()
  open_review()
  finish_screen()
  vim.uv.sleep(300) -- the screen looks for unpushed commits in the background
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the review to end")
  eq(log_count("create.log"), 2)
end

T["interrupted submit"]["should send the lines it began with when the worktree got a commit since, with"] = function(recorded)
  local commit = vim.trim(E.git(agent, "rev-parse", "HEAD"))
  submit_interrupt(1, recorded)
  vim.fn.writefile({ "new", "newer", "two", "x", "y" }, agent .. "/a.txt")
  E.git(agent, "commit", "-q", "-am", "since")
  submit_resume()
  local _, same = log_read("create.log"):gsub("commit=" .. commit, "")
  eq(same, 2)
  local _, lines = log_read("create.log"):gsub("l1=1%f[%D]", "")
  eq(lines, 2)
  expect_no_match(log_read("submit.log"), "about two", true)
end

T["interrupted submit"]["should send the lines it began with when the unpushed commits were pushed since, with"] = function(recorded)
  local commit = vim.trim(E.git(agent, "rev-parse", "HEAD"))
  vim.fn.writefile({ "new", "two", "x", "y" }, agent .. "/a.txt")
  E.git(agent, "commit", "-q", "-am", "unpushed")
  submit_interrupt(2, recorded)
  E.git(agent, "push", "-q", "origin", "feature")
  E.git(origin, "update-ref", "refs/pull/7/head", "refs/heads/feature")
  submit_resume()
  local _, same = log_read("create.log"):gsub("commit=" .. commit, "")
  eq(same, 2)
  local _, lines = log_read("create.log"):gsub("l1=1%f[%D]", "")
  eq(lines, 2)
end

T["finish"]["should say what a review submitted in the browser lacks, keep the drafts, and never send them again"] = function()
  vim.fn.writefile({}, T_DIR .. "/submit.fail")
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "left out" })]])
  finish_screen()
  child.type_keys("\\a", "\\<CR>")
  finish_wait_text("Retry: approve on GitHub", "the retry line")
  -- Submitted in the browser as a comment, without the draft.
  vim.fn.delete(T_DIR .. "/submit.fail")
  vim.fn.writefile({}, T_DIR .. "/review.submitted")
  child.type_keys("\\<CR>")
  finish_wait_text("already submitted on GitHub", "the report")
  local saved = child.lua_get([[require("fathom.core.review").review_load_pr(...)]], { slug(), 7 })
  eq(saved.submission.state, "done")
  expect_match(saved.submission.lacks, "1 comment is not in it (a.txt:1); it is commented, not approved", true)
  eq(#saved.drafts, 1)
  child.type_keys("\\<CR>")
  finish_wait_text("this review was already submitted", "the refusal")
  eq({ log_count("create.log"), log_count("submit.log") }, { 1, 1 })
  child.type_keys("\\x")
  E.wait_for(NO_SESSION, "the review to end")
end

T["enterprise"] = MiniTest.new_set()

-- The clone's remote is `url`; git still talks to the local origin.
local function remote_set(url)
  E.git(repo, "config", "url." .. origin .. ".insteadOf", url)
  E.git(repo, "remote", "set-url", "origin", url)
  vim.fn.writefile({ "#!/bin/sh", 'case "$2" in work) echo "hostname github.com" ;; *) echo "hostname $2" ;; esac' }, T_DIR .. "/bin/ssh")
  vim.fn.setfperm(T_DIR .. "/bin/ssh", "rwxr-xr-x")
end

local function submit_one()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "hi" })]])
  finish_screen()
  child.type_keys("\\<CR>")
  E.wait_for(NO_SESSION, "the review to end")
end

T["enterprise"]["should read from and submit to the remote's own server, and keep its reviews apart"] = function()
  remote_set("https://ghe.corp.example/o/r.git")
  submit_one()
  local log = log_read("graphql.log")
  local _, requests = log:gsub("api graphql", "")
  local _, hosted = log:gsub("api graphql %-%-hostname ghe%.corp%.example ", "")
  eq(hosted, requests)
  eq(#child.lua_get([[require("fathom.core.review").review_archive_list("ghe.corp.example:o/r")]]), 1)
  eq(child.lua_get([[require("fathom.core.review").review_archive_list("o/r")]]), {})
end

T["enterprise"]["should leave the server to gh, and the stored paths as they were, when an ssh alias is github.com"] = function()
  remote_set("git@work:o/r.git")
  submit_one()
  expect_no_match(log_read("graphql.log"), "--hostname", true)
  eq(#child.lua_get([[require("fathom.core.review").review_archive_list("o/r")]]), 1)
end

return T
