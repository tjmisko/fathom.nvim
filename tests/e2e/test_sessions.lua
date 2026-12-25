-- Which code a pull request review shows, and what opening, moving and
-- closing one does to your branches, files, buffers and tabs. gh is a stub;
-- git is real.
local E = dofile("tests/e2e/helpers.lua")()
local child, eq, expect_match, expect_no_match = E.child, E.eq, E.expect_match, E.expect_no_match

local saved_path = vim.env.PATH

-- origin has main and feature; PR 7 is feature. seed pushes to origin; repo
-- is a clone with main checked out; agent is a worktree of it with feature.
local T_DIR, origin, seed, repo, agent

-- gh answers a pull of PR N from pr-N.json, a second late while slow exists,
-- and never while hang exists; a PR without a file is an error.
local GH = [[#!/usr/bin/env bash
dir=$(dirname "$0")/..
number=$(echo "$*" | grep -oE 'number=[0-9]+' | cut -d= -f2)
while [ -f "$dir/hang" ]; do sleep 0.1; done
[ -f "$dir/slow" ] && sleep 1
[ -f "$dir/pr-$number.json" ] || { echo "gh: offline" >&2; exit 1; }
cat "$dir/pr-$number.json"
]]

local function flag(name)
  vim.fn.writefile({}, T_DIR .. "/" .. name)
end

local function oid(dir, rev)
  return vim.trim(E.git(dir, "rev-parse", rev))
end

---What GitHub says of a PR. `cross` is whether it comes from a fork.
local function pr_write(number, fields)
  local pr = vim.tbl_extend("force", {
    id = "PR_" .. number,
    title = "Title " .. number,
    body = "",
    headRefOid = oid(origin, "refs/pull/" .. number .. "/head"),
    baseRefOid = oid(origin, "main"),
    headRefName = "feature",
    baseRefName = "main",
    isCrossRepository = false,
    headRepository = { nameWithOwner = "someone/repo" },
    state = "OPEN",
    author = { login = "a" },
  }, fields or {})
  vim.fn.writefile({
    vim.json.encode({ data = { rateLimit = { cost = 1, remaining = 4999 }, repository = { pullRequest = pr } } }),
  }, T_DIR .. "/pr-" .. number .. ".json")
end

---Commit `lines` as a.txt in seed on a branch that starts at `start`, and make it PR `number`'s head
---on origin. With `branch`, push it there too.
local function pr_push(number, start, lines, branch)
  E.git(seed, "checkout", "-q", "--detach", start)
  E.files_write(seed, { ["a.txt"] = lines })
  E.git(seed, "add", "-A")
  E.git(seed, "commit", "-q", "-m", "pr " .. number .. ": " .. lines[1])
  E.git(seed, "push", "-q", "-f", origin, "HEAD:refs/pull/" .. number .. "/head")
  if branch then
    E.git(seed, "push", "-q", "-f", origin, "HEAD:refs/heads/" .. branch)
  end
  return oid(seed, "HEAD")
end

local function setup_repos()
  T_DIR = E.tempdir()
  E.files_write(T_DIR, { ["bin/gh"] = vim.split(GH, "\n") })
  vim.fn.setfperm(T_DIR .. "/bin/gh", "rwxr-xr-x")
  vim.fn.mkdir(T_DIR .. "/proc", "p")
  origin = T_DIR .. "/origin.git"
  vim.fn.system({ "git", "init", "-q", "--bare", "--initial-branch=main", origin })
  E.git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
  seed = E.repo_with_changes({ ["a.txt"] = { "one", "x", "y" } })
  E.git(seed, "push", "-q", origin, "main")
  pr_push(7, "main", { "two", "x", "y" }, "feature")
  pr_write(7)
  repo = T_DIR .. "/repo"
  vim.fn.system({ "git", "clone", "-q", origin, repo })
  for _, setting in ipairs({ { "user.name", "fathom-test" }, { "user.email", "test@fathom.invalid" } }) do
    E.git(repo, "config", setting[1], setting[2])
  end
  agent = T_DIR .. "/agent"
  E.git(repo, "worktree", "add", "-q", agent, "-b", "feature", "origin/feature")
end

local STUBS = [[
  _G.notes = {}
  vim.notify = function(msg) table.insert(_G.notes, msg) end
  package.preload.telescope = function() error("no telescope in tests") end
]]

local function start()
  vim.env.PATH = T_DIR .. "/bin:" .. saved_path
  E.restart(repo)
  child.lua(STUBS)
  child.lua([[require("fathom.pr")._proc = ...]], { T_DIR .. "/proc" })
end

local function notes()
  return table.concat(child.lua_get("_G.notes"), "\n")
end

local function wait_note(text)
  E.wait_for(string.format([[table.concat(_G.notes, "\n"):find(%q, 1, true) ~= nil]], text), "the notice: " .. text, 15000)
end

local IN_REVIEW = [[require("fathom.pr").session ~= nil]]
local NO_SESSION = [[require("fathom.pr").session == nil]]
local ON_FINISH = [[vim.bo.filetype == "fathom_finish"]]
local ENTER_MAP = [[vim.fn.maparg("<CR>", "c", false, true).desc or ""]]
local REOPENED = [[(function()
  local pr = require("fathom.pr")
  local s = pr.session
  return s ~= nil and not s.view_reopening and vim.api.nvim_get_current_tabpage() == s.tab and #pr.review_windows(s) == 3
end)()]]

local function open_review(number)
  child.cmd("Fathom " .. (number or 7))
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
end

---Close the review as a pause does, keeping its files.
local function close_review()
  child.lua([[require("fathom.pr").close_session()]])
  E.wait_for(NO_SESSION, "the review to close")
end

---The new side as shown.
local function shown()
  return child.api.nvim_buf_get_lines(0, 0, -1, false)
end

local function branch_of(dir)
  return vim.trim(E.git(dir, "branch", "--show-current"))
end

local function commit_in(dir, lines, message)
  E.files_write(dir, { ["a.txt"] = lines })
  E.git(dir, "commit", "-q", "-am", message or lines[1])
  return oid(dir, "HEAD")
end

local T = E.suite({
  before = setup_repos,
  after = function()
    vim.env.PATH = saved_path
    vim.fn.delete(T_DIR, "rf")
    vim.fn.delete(seed, "rf")
  end,
})

T["pr head"] = MiniTest.new_set()

T["pr head"]["should keep the pr head when git fetch prunes"] = function()
  start()
  open_review()
  E.git(repo, "-c", "fetch.prune=true", "fetch", "-q")
  child.cmd("Fathom forward")
  wait_note("#7 is still at")
end

T["pr head"]["should open without GitHub when only an earlier fathom's ref has the pr head"] = function()
  start()
  open_review()
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the pull")
  close_review()
  E.git(repo, "update-ref", "refs/remotes/origin/pr/7", "refs/fathom/origin/pr/7")
  E.git(repo, "update-ref", "-d", "refs/fathom/origin/pr/7")
  vim.fn.delete(T_DIR .. "/pr-7.json")
  vim.fn.rename(origin, origin .. ".unreachable")
  open_review()
  eq(child.fn.getcwd(), agent)
end

T["whose branch"] = MiniTest.new_set()

---A PR from a fork: its head branch is called `head` there, and is not on
---origin.
local function fork_pr(number, head, lines)
  local head_oid = pr_push(number, "main", lines)
  pr_write(number, { headRefName = head, isCrossRepository = true, headRepository = { nameWithOwner = "fork" .. number .. "/repo" } })
  return head_oid
end

T["whose branch"]["should review a fork's pr from main on its own branch and leave your main alone"] = function()
  local head = fork_pr(8, "main", { "fork", "x", "y" })
  local mine = commit_in(repo, { "one", "x", "y", "MY PRIVATE WORK" })
  start()
  open_review(8)
  eq(shown(), { "fork", "x", "y" })
  eq(child.fn.getcwd(), T_DIR .. "/repo-pr-8")
  eq(branch_of(T_DIR .. "/repo-pr-8"), "pr-8")
  eq(child.lua_get([[require("fathom.pr").session.pr_oid]]), head)
  child.cmd("Fathom forward force")
  wait_note("#8 is still at")
  eq(oid(repo, "main"), mine)
  -- A new pull must not make pr-8 track origin/main either.
  eq(vim.fn.system({ "git", "-C", repo, "config", "branch.pr-8.merge" }), "")
end

T["whose branch"]["should open a fork's pr from main when your main is unchanged"] = function()
  fork_pr(8, "main", { "fork", "x", "y" })
  start()
  open_review(8)
  eq(shown(), { "fork", "x", "y" })
end

T["whose branch"]["should show each pr's own code when two forks call their branch patch-1"] = function()
  fork_pr(8, "patch-1", { "eight", "x", "y" })
  fork_pr(9, "patch-1", { "nine", "x", "y" })
  start()
  open_review(8)
  eq(shown(), { "eight", "x", "y" })
  close_review()
  open_review(9)
  eq(shown(), { "nine", "x", "y" })
  close_review()
  open_review(8)
  eq(shown(), { "eight", "x", "y" })
  eq(#vim.split(vim.trim(E.git(repo, "worktree", "list")), "\n"), 4)
end

T["whose branch"]["should not review a fork's feature in the worktree of the repository's own feature"] = function()
  fork_pr(9, "feature", { "BOB", "x", "y" })
  start()
  open_review(9)
  eq(shown(), { "BOB", "x", "y" })
  eq(oid(agent, "HEAD"), oid(origin, "feature"))
  eq(vim.trim(E.git(agent, "rev-parse", "--abbrev-ref", "feature@{upstream}")), "origin/feature")
end

T["whose branch"]["should review a fork's pr where gh pr checkout put it"] = function()
  fork_pr(8, "patch-1", { "eight", "x", "y" })
  local checkout = T_DIR .. "/checkout"
  E.git(repo, "fetch", "-q", "origin", "refs/pull/8/head")
  E.git(repo, "worktree", "add", "-q", checkout, "-b", "patch-1", "FETCH_HEAD")
  E.git(repo, "config", "branch.patch-1.remote", "origin")
  E.git(repo, "config", "branch.patch-1.merge", "refs/pull/8/head")
  start()
  open_review(8)
  eq(child.fn.getcwd(), checkout)
end

T["whose branch"]["should review your own fork's pr in the worktree that pulls from your fork"] = function()
  -- origin is your fork, upstream the repository the PR is on.
  E.git(repo, "remote", "add", "upstream", origin)
  E.git(repo, "remote", "set-url", "origin", "https://github.com/Me/repo.git")
  pr_write(7, { isCrossRepository = true, headRepository = { nameWithOwner = "me/repo" } })
  start()
  open_review(7)
  eq(child.fn.getcwd(), agent)
end

T["whose branch"]["should leave a branch of the pr's name alone when nothing on it is the pr's"] = function()
  E.git(repo, "worktree", "remove", agent)
  E.git(repo, "branch", "-q", "-D", "feature")
  E.git(repo, "branch", "-q", "--no-track", "feature", "main")
  E.git(repo, "worktree", "add", "-q", agent, "feature")
  local mine = commit_in(agent, { "one", "x", "y", "something else" })
  start()
  open_review(7)
  eq(shown(), { "two", "x", "y" })
  eq(branch_of(T_DIR .. "/repo-pr-7"), "pr-7")
  eq(oid(repo, "feature"), mine)
  expect_match(notes(), "Your branch feature is not known to be #7's, so #7 is reviewed on pr-7", true)
end

T["whose branch"]["should review a pushed branch that tracks nothing when its commits are the pr's"] = function()
  E.git(repo, "branch", "-q", "--unset-upstream", "feature")
  local ahead = commit_in(agent, { "two", "x", "y", "not pushed" })
  start()
  open_review(7)
  eq(child.fn.getcwd(), agent)
  eq(child.lua_get([[require("fathom.pr").session.pr_oid]]), ahead)
end

T["whose branch"]["should not take a branch name used again for the merged pr that had it first"] = function()
  start()
  open_review(7)
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the pull")
  close_review()
  -- #7 merges; the branch is made again from main for #8.
  E.git(seed, "checkout", "-q", "main")
  E.git(seed, "merge", "-q", "--no-ff", "-m", "merge 7", oid(origin, "refs/pull/7/head"))
  E.git(seed, "push", "-q", origin, "main")
  local eight = pr_push(8, "main", { "eight", "x", "y" }, "feature")
  pr_write(8)
  E.git(repo, "fetch", "-q", "origin")
  E.git(agent, "reset", "-q", "--hard", "origin/feature")
  child.cmd("Fathom 7")
  E.wait_for([[vim.api.nvim_win_get_config(0).relative ~= ""]], "the base picker", 15000)
  child.type_keys("<CR>")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
  eq(shown(), { "two", "x", "y" })
  eq(oid(repo, "feature"), eight)
end

T["whose branch"]["should refuse when a branch pr-n of yours is not the pr's"] = function()
  fork_pr(8, "patch-1", { "eight", "x", "y" })
  E.git(repo, "branch", "-q", "pr-8", "main")
  start()
  child.cmd("Fathom 8")
  wait_note("The branch pr-8 is not known to be #8's, so it is left alone; rename it, then open #8 again")
  eq(child.lua_get(NO_SESSION), true)
  eq(oid(repo, "pr-8"), oid(repo, "main"))
end

T["whose branch"]["should refuse a worktree_cmd that starts the branch somewhere else"] = function()
  fork_pr(8, "patch-1", { "eight", "x", "y" })
  start()
  child.lua([[local wt = ...
  require("fathom.config").get().pr.worktree_cmd = function(branch)
    return { "sh", "-c", 'git worktree add -q -b "$1" "$2" main && echo "$2"', "_", branch, wt }
  end]], { T_DIR .. "/custom" })
  child.cmd("Fathom 8")
  wait_note("it must start the branch at the revision it is given")
  eq(child.lua_get(NO_SESSION), true)
end

---Rewrite the cached snapshot of PR `number` as an earlier fathom wrote it:
---without saying whose the head branch is.
local function cache_age(number)
  child.lua([[
    local cache = require("fathom.core.cache")
    local slug = require("fathom.pr").slug_of(...)
    local number = select(2, ...)
    local snapshot = assert(cache.cache_read(slug, number))
    snapshot.is_cross_repository, snapshot.head_repo = nil, nil
    assert(cache.cache_replace(slug, number, snapshot))
  ]], { origin, number })
end

T["whose branch"]["should reuse the worktree of a same-repository pr offline when the cache is from before fathom asked"] = function()
  E.git(repo, "worktree", "remove", agent)
  E.git(repo, "branch", "-q", "-D", "feature")
  start()
  open_review(7)
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the pull")
  eq(child.fn.getcwd(), T_DIR .. "/repo-feature")
  close_review()
  cache_age(7)
  vim.fn.delete(T_DIR .. "/pr-7.json")
  vim.fn.rename(origin, origin .. ".unreachable")
  open_review(7)
  eq(child.fn.getcwd(), T_DIR .. "/repo-feature")
end

T["whose branch"]["should not take another pr's worktree offline when an old cache does not say whose the head is"] = function()
  fork_pr(9, "feature", { "BOB", "x", "y" })
  start()
  open_review(9)
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the pull")
  close_review()
  cache_age(9)
  vim.fn.delete(T_DIR .. "/pr-9.json")
  vim.fn.rename(origin, origin .. ".unreachable")
  E.git(repo, "worktree", "remove", T_DIR .. "/repo-pr-9")
  E.git(repo, "branch", "-q", "-D", "pr-9")
  open_review(9)
  eq(shown(), { "BOB", "x", "y" })
  eq(branch_of(T_DIR .. "/repo-pr-9"), "pr-9")
end

T["whose branch"]["should refuse forward force when nothing ties the branch to the pr any more"] = function()
  start()
  open_review(7)
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the pull")
  close_review()
  -- The PR is rewritten; the worktree keeps a commit of its own on the old one.
  local mine = commit_in(agent, { "two", "x", "y", "mine" })
  pr_push(7, "main", { "rewritten", "x", "y" }, "feature")
  pr_write(7)
  E.git(repo, "fetch", "-q", "origin")
  E.git(repo, "fetch", "-q", "origin", "+refs/pull/7/head:refs/fathom/origin/pr/7")
  open_review(7)
  eq(child.fn.getcwd(), agent)
  E.git(agent, "branch", "--unset-upstream")
  child.lua([[local s = require("fathom.pr").session; s.heads = { s.heads[1] }]])
  child.cmd("Fathom forward force")
  wait_note("The branch feature is not known to be #7's, so it is not moved")
  eq(oid(repo, "feature"), mine)
end

T["forward"] = MiniTest.new_set()

---Give PR 7 a second commit with `files` in it, and have the open review see it.
local function pr_advance(files)
  E.git(seed, "checkout", "-q", "--detach", oid(origin, "feature"))
  E.files_write(seed, files)
  E.git(seed, "add", "-A", "-f")
  E.git(seed, "commit", "-q", "-m", "second")
  E.git(seed, "push", "-q", origin, "HEAD:refs/heads/feature", "HEAD:refs/pull/7/head")
  pr_write(7)
  child.cmd("Fathom pull")
  wait_note("#7 moved 1 commit ahead")
  return oid(seed, "HEAD")
end

T["forward"]["should refuse to move when a file of the worktree has unsaved changes"] = function()
  start()
  open_review()
  local before = oid(agent, "HEAD")
  pr_advance({ ["a.txt"] = { "TWO", "inserted", "x", "y" } })
  child.type_keys("Gomy unsaved line<Esc>")
  child.cmd("Fathom forward")
  wait_note("Unsaved changes in a.txt")
  eq(oid(agent, "HEAD"), before)
  eq(shown(), { "two", "x", "y", "my unsaved line" })
end

T["forward"]["should move although a file outside the worktree has unsaved changes"] = function()
  start()
  child.cmd("edit " .. repo .. "/a.txt")
  child.api.nvim_buf_set_lines(0, 0, 1, false, { "half done" })
  open_review()
  local new = pr_advance({ ["a.txt"] = { "TWO", "inserted", "x", "y" } })
  child.cmd("Fathom forward")
  wait_note("Moved #7 to")
  eq(oid(agent, "HEAD"), new)
end

T["forward"]["should refuse to move another branch checked out at the review's commit"] = function()
  start()
  open_review()
  local before = oid(agent, "HEAD")
  pr_advance({ ["a.txt"] = { "TWO", "x", "y" } })
  E.git(agent, "switch", "-q", "-c", "my-experiment")
  child.cmd("Fathom forward")
  wait_note("has my-experiment checked out, not feature, the branch this review is on")
  eq({ oid(repo, "my-experiment"), oid(repo, "feature") }, { before, before })
end

T["forward"]["should refuse to replace an ignored file with one of the new head"] = function()
  vim.fn.writefile({ ".secret", "build" }, vim.trim(E.git(repo, "rev-parse", "--path-format=absolute", "--git-common-dir")) .. "/info/exclude")
  E.files_write(agent, { [".secret"] = { "mine" }, ["build/out.txt"] = { "made" } })
  start()
  open_review()
  local before = oid(agent, "HEAD")
  pr_advance({ [".secret"] = { "example" }, ["a.txt"] = { "TWO", "x", "y" } })
  child.cmd("Fathom forward")
  wait_note("would replace .secret in")
  eq(vim.fn.readfile(agent .. "/.secret"), { "mine" })
  eq(oid(agent, "HEAD"), before)
end

T["exit"] = MiniTest.new_set()

---Leave only the new side of the review open.
local function last_window()
  child.lua([[
    local pr = require("fathom.pr")
    local current = vim.api.nvim_get_current_win()
    for _, win in ipairs(pr.review_windows(pr.session)) do
      if win ~= current and vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
    end
  ]])
  E.wait_for([[#require("fathom.pr").review_windows(require("fathom.pr").session) == 1]], "the other windows to close")
end

---Close every tab but the review's.
local function only_tab()
  child.cmd("tabonly")
end

T["exit"]["should open the finish screen on every spelling of a quit"] = function()
  start()
  open_review()
  for _, command in ipairs({ "quitall", "quita", "qa", "wqal", "wqall", "xall", "conf qa" }) do
    child.type_keys(":" .. command .. "<CR>")
    E.wait_for(ON_FINISH, "the finish screen after :" .. command)
    child.type_keys(":q<CR>")
    E.wait_for("not (" .. ON_FINISH .. ")", "the diff")
  end
  last_window()
  for _, command in ipairs({ "quit", "exit", "xit", "x" }) do
    child.type_keys(":" .. command .. "<CR>")
    E.wait_for(ON_FINISH, "the finish screen after :" .. command)
    child.type_keys(":q<CR>")
    E.wait_for("not (" .. ON_FINISH .. ")", "the diff")
  end
end

T["exit"]["should open the finish screen on ZZ in the last review window, after writing the file"] = function()
  start()
  open_review()
  last_window()
  only_tab()
  child.type_keys("Gotidied<Esc>")
  child.type_keys("ZZ")
  E.wait_for(ON_FINISH, "the finish screen")
  eq(vim.fn.readfile(agent .. "/a.txt"), { "two", "x", "y", "tidied" })
  eq(child.lua_get(IN_REVIEW), true)
  child.type_keys(":q<CR>")
  E.wait_for("not (" .. ON_FINISH .. ")", "the diff")
  eq(shown(), { "two", "x", "y", "tidied" })
  -- And again from the window that took its place.
  child.type_keys("ZZ")
  E.wait_for(ON_FINISH, "the finish screen again")
end

T["exit"]["should close only its window on ZZ while other review windows are open"] = function()
  start()
  open_review()
  local win = child.api.nvim_get_current_win()
  child.type_keys("ZZ")
  E.wait_for("not vim.api.nvim_win_is_valid(" .. win .. ")", "the window to close")
  vim.uv.sleep(100)
  eq(child.lua_get(ON_FINISH), false)
  eq(child.lua_get(IN_REVIEW), true)
end

T["exit"]["should leave one window when ZZ cannot write"] = function()
  start()
  open_review()
  last_window()
  child.type_keys("Gotidied<Esc>")
  child.bo.readonly = true
  local windows = #child.api.nvim_tabpage_list_wins(0)
  pcall(child.type_keys, "ZZ")
  child.lua([[vim.wait(100)]])
  eq(#child.api.nvim_tabpage_list_wins(0), windows)
  eq(child.lua_get(ON_FINISH), false)
  eq(child.lua_get(IN_REVIEW), true)
end

T["exit"]["should map neither ZZ nor ZQ"] = function()
  start()
  open_review()
  eq({ child.fn.maparg("ZZ", "n"), child.fn.maparg("ZQ", "n") }, { "", "" })
end

T["exit"]["should expand the user's command-line abbreviations while a review is open"] = function()
  start()
  child.cmd("cnoreabbrev WW w")
  child.cmd("cnoreabbrev Q q")
  child.cmd([[cnoreabbrev <expr> WQ getcmdtype() == ":" && getcmdline() ==# "WQ" ? "wqa" : "WQ"]])
  open_review()
  child.type_keys("Gotidied<Esc>")
  child.type_keys(":WW<CR>")
  eq(vim.fn.readfile(agent .. "/a.txt"), { "two", "x", "y", "tidied" })
  child.type_keys(":WQ<CR>")
  E.wait_for(ON_FINISH, "the finish screen on :WQ")
  child.type_keys(":q<CR>")
  E.wait_for("not (" .. ON_FINISH .. ")", "the diff")
  last_window()
  child.type_keys(":Q<CR>")
  E.wait_for(ON_FINISH, "the finish screen on :Q")
end

T["exit"]["should write only its own file on :wq and say what else is unsaved"] = function()
  start()
  local other = T_DIR .. "/other.txt"
  child.cmd("edit " .. other)
  child.api.nvim_buf_set_lines(0, 0, -1, false, { "half done" })
  open_review()
  last_window()
  child.type_keys("Gotidied<Esc>")
  child.type_keys(":wq<CR>")
  wait_note("(:wqa saves them, :qa! drops them)")
  eq(vim.fn.filereadable(other), 0)
  eq(vim.fn.readfile(agent .. "/a.txt"), { "two", "x", "y", "tidied" })
  child.type_keys(":wqa<CR>")
  E.wait_for(ON_FINISH, "the finish screen")
  eq(vim.fn.readfile(other), { "half done" })
end

T["exit"]["should close only the session it is given, a pr's or a local one"] = function()
  start()
  open_review()
  child.lua([[require("fathom.pr").close_session({ number = 7 })]])
  eq(child.lua_get(IN_REVIEW), true)
  child.lua([[require("fathom.pr").close_session(require("fathom.pr").session)]])
  eq(child.lua_get(NO_SESSION), true)
  E.files_write(repo, { ["a.txt"] = { "one", "x", "edited" } })
  child.cmd("Fathom open")
  E.wait_for([[require("fathom.review_local").session ~= nil]], "the local review", 15000)
  child.lua([[require("fathom.review_local").session_close({ kind = "local" })]])
  eq(child.lua_get([[require("fathom.review_local").session ~= nil]]), true)
  child.lua([[require("fathom.review_local").session_close()]])
  eq(child.lua_get([[require("fathom.review_local").session == nil]]), true)
end

T["opening"] = MiniTest.new_set()

T["opening"]["should open one review when :Fathom is run again while it opens"] = function()
  start()
  child.lua([[vim.cmd("Fathom 7"); vim.cmd("Fathom 7"); vim.cmd("Fathom open")]])
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
  vim.uv.sleep(300)
  eq(#child.api.nvim_list_tabpages(), 2)
  expect_match(notes(), "A review is already opening", true)
  expect_match(child.lua_get(ENTER_MAP), "fathom", true)
  close_review()
  eq(child.lua_get(ENTER_MAP), "")
  open_review()
end

T["opening"]["should open the next review after one failed or a picker never answered"] = function()
  start()
  child.cmd("Fathom 99")
  wait_note("git fetch failed")
  -- A picker that never calls back, as when its window is wiped.
  E.files_write(T_DIR, { ["bin/gh"] = vim.split(GH:gsub("number=%$", 'case "$*" in "pr list"*) echo "[]"; exit;; esac\nnumber=$', 1), "\n") })
  child.lua([[vim.ui.select = function() _G.asked = true end]])
  child.cmd("Fathom")
  E.wait_for("_G.asked == true", "the picker")
  open_review()
  eq(#child.api.nvim_list_tabpages(), 2)
end

T["opening"]["should keep every working directory, and wait, when the command-line window is up"] = function()
  start()
  flag("slow")
  child.lua([[vim.schedule(function() vim.cmd("Fathom 7") end)]])
  child.type_keys("q:")
  vim.uv.sleep(2500)
  eq(child.lua_get(NO_SESSION), true)
  eq(child.fn.getcmdwintype(), ":")
  eq(child.fn.getcwd(-1, -1), repo)
  child.type_keys(":q<CR>")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
  eq(child.fn.getcwd(), agent)
  eq(child.fn.getcwd(-1, -1), repo)
end

T["opening"]["should keep the directory of the tab and the window it was called from"] = function()
  vim.fn.mkdir(repo .. "/sub/deeper", "p")
  start()
  child.cmd("tcd " .. repo .. "/sub")
  child.cmd("split")
  child.cmd("lcd " .. repo .. "/sub/deeper")
  open_review()
  eq(child.fn.getcwd(), agent)
  child.cmd("tabfirst")
  eq(child.fn.getcwd(0), repo .. "/sub/deeper")
  eq(child.fn.haslocaldir(0), 1)
  eq(child.fn.getcwd(-1, 0), repo .. "/sub")
  eq(child.fn.getcwd(-1, -1), repo)
end

T["opening"]["should not take a later :CodeDiff for a local review that had no changes"] = function()
  local first = oid(repo, "HEAD")
  local second = commit_in(repo, { "one", "x", "y", "z" })
  start()
  child.cmd("Fathom open")
  E.wait_for([[require("fathom.review_local").pending == nil]], "the empty review to be dropped")
  child.cmd("CodeDiff " .. first .. " " .. second)
  E.wait_for("vim.fn.tabpagenr('$') == 2", "codediff's tab")
  vim.uv.sleep(600)
  eq(child.lua_get([[require("fathom.review_local").session == nil]]), true)
  eq(child.lua_get(ENTER_MAP), "")
end

T["opening"]["should drop an empty branch review and an empty range too"] = function()
  start()
  child.cmd("Fathom commits " .. oid(repo, "HEAD") .. " " .. oid(repo, "HEAD"))
  E.wait_for([[require("fathom.review_local").pending == nil]], "the empty range to be dropped")
  child.cmd("Fathom branch main origin/main")
  E.wait_for([[require("fathom.review_local").pending == nil]], "the empty branch review to be dropped")
  E.files_write(repo, { ["new.txt"] = { "only untracked" } })
  child.cmd("Fathom open")
  E.wait_for([[require("fathom.review_local").session ~= nil]], "the review of an untracked file", 15000)
end

T["opening"]["should not start a local review on a codediff tab that was open before it"] = function()
  local first = oid(repo, "HEAD")
  local second = commit_in(repo, { "one", "x", "y", "z" })
  E.files_write(repo, { ["a.txt"] = { "one", "x", "y", "z", "edited" } })
  start()
  child.cmd("CodeDiff " .. first .. " " .. second)
  E.wait_for("vim.fn.tabpagenr('$') == 2", "codediff's tab")
  local tab = child.api.nvim_get_current_tabpage()
  -- From another tab: codediff closes its own on a second :CodeDiff there.
  child.cmd("tabfirst")
  child.lua([[
    vim.cmd("Fathom open")
    vim.cmd("tabnext")
    require("fathom.diff_tab").attach_current()
  ]])
  eq(child.lua_get([[require("fathom.review_local").session == nil]]), true)
  E.wait_for([[require("fathom.review_local").session ~= nil]], "the local review", 15000)
  eq(child.lua_get([[require("fathom.review_local").session.tab]]) ~= tab, true)
end

T["base"] = MiniTest.new_set()

---PR 8, stacked on stack-1, with stack-1 deleted on origin. The clone has
---neither.
local function stacked_pr()
  E.git(seed, "checkout", "-q", "-b", "stack-1", "main")
  local base = commit_in(seed, { "one", "x", "y", "stacked" })
  E.git(seed, "push", "-q", origin, "HEAD:refs/heads/stack-1")
  pr_push(8, "stack-1", { "eight", "x", "y", "stacked" }, "stack-2")
  E.git(origin, "branch", "-q", "-D", "stack-1")
  pr_write(8, { headRefName = "stack-2", baseRefName = "stack-1", baseRefOid = base })
end

local function old_side()
  return child.lua_get([[(function()
    local buf = require("codediff.ui.lifecycle").get_buffers(require("fathom.pr").session.tab)
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end)()]])
end

T["base"]["should open a pr whose base branch is deleted, against the commit it was last at"] = function()
  stacked_pr()
  start()
  child.lua([[require("fathom.config").get().pr.first_open_wait_ms = 5000]])
  open_review(8)
  eq(shown(), { "eight", "x", "y", "stacked" })
  eq(old_side(), { "one", "x", "y", "stacked" })
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the pull")
  expect_no_match(notes(), "merges into", true)
  close_review()
  -- And again from the cache, with nothing to fetch from.
  vim.fn.delete(T_DIR .. "/pr-8.json")
  vim.fn.rename(origin, origin .. ".unreachable")
  open_review(8)
  eq(old_side(), { "one", "x", "y", "stacked" })
end

T["base"]["should still announce a moved head when the base branch is deleted"] = function()
  stacked_pr()
  start()
  child.lua([[require("fathom.config").get().pr.first_open_wait_ms = 5000]])
  open_review(8)
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the pull")
  close_review()
  pr_push(8, oid(origin, "refs/pull/8/head"), { "EIGHT", "x", "y", "stacked" })
  flag("hang")
  child.cmd("Fathom 8")
  wait_note("#8 moved 1 commit ahead")
end

T["base"]["should say what is missing when neither the base branch nor its commit can be had"] = function()
  stacked_pr()
  E.git(origin, "config", "uploadpack.allowAnySHA1InWant", "false")
  pr_write(8, { headRefName = "stack-2", baseRefName = "stack-1", baseRefOid = string.rep("ab", 20) })
  start()
  child.lua([[require("fathom.config").get().pr.first_open_wait_ms = 5000]])
  child.cmd("Fathom 8")
  wait_note("Could not find the head of #8 and origin/stack-1 after fetching")
end

T["reopening"] = MiniTest.new_set()

---Have the open review learn that PR 7 merges into develop, a second late.
local function base_change()
  E.git(origin, "branch", "develop", "main")
  pr_write(7, { baseRefName = "develop" })
  flag("slow")
  child.cmd("Fathom pull")
end

local BASE_IS_DEVELOP = [[require("fathom.pr").session.base == "origin/develop"]]

T["reopening"]["should wait to reopen the diff until the comment being typed is saved"] = function()
  start()
  open_review()
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the pull")
  base_change()
  child.type_keys("1G", "\\va")
  E.wait_for(E.IN_POPUP, "the comment popup")
  child.type_keys("a thought")
  wait_note("#7 merges into develop")
  vim.uv.sleep(1600)
  eq(child.lua_get(E.IN_POPUP), true)
  eq(child.lua_get(BASE_IS_DEVELOP), false)
  child.type_keys(" and more")
  child.type_keys("<C-s>")
  E.wait_for(BASE_IS_DEVELOP .. " and " .. REOPENED, "the reopened diff", 15000)
  E.wait_ready("a.txt")
  eq(child.lua_get(E.DRAFTS .. "[1].body"), "a thought and more")
  eq(shown(), { "two", "x", "y" })
  eq(#child.api.nvim_list_tabpages(), 2)
end

T["reopening"]["should wait while you are in another tab or in Insert mode"] = function()
  start()
  open_review()
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the pull")
  base_change()
  child.type_keys("Go", "typing")
  wait_note("#7 merges into develop")
  vim.uv.sleep(1600)
  eq(child.lua_get(BASE_IS_DEVELOP), false)
  eq(child.fn.mode(), "i")
  child.type_keys("<Esc>", ":w<CR>")
  child.cmd("tabfirst")
  vim.uv.sleep(1600)
  eq(child.lua_get(BASE_IS_DEVELOP), false)
  eq(child.fn.tabpagenr(), 1)
  child.cmd("tablast")
  E.wait_for(BASE_IS_DEVELOP .. " and " .. REOPENED, "the reopened diff", 15000)
  E.wait_ready("a.txt")
  eq(shown(), { "two", "x", "y", "typing" })
end

T["reopening"]["should carry old-side drafts to the base GitHub names"] = function()
  -- develop has a line on top of what main has.
  E.git(seed, "checkout", "-q", "-b", "develop", "main")
  commit_in(seed, { "zero", "one", "x", "y" })
  E.git(seed, "push", "-q", origin, "develop")
  pr_push(7, "develop", { "zero", "two", "x", "y" }, "feature")
  E.git(repo, "fetch", "-q", "origin")
  E.git(agent, "reset", "-q", "--hard", "origin/feature")
  pr_write(7)
  start()
  open_review()
  E.wait_for([[require("fathom.pr").session.snapshot ~= nil]], "the pull")
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 3, side = "LEFT", type = "note", body = "on y" })]])
  pr_write(7, { baseRefName = "develop" })
  child.cmd("Fathom pull")
  E.wait_for(BASE_IS_DEVELOP .. " and " .. REOPENED, "the reopened diff", 15000)
  eq(child.lua_get(E.DRAFTS .. "[1].anchor.line"), 4)
end

T["reopening"]["should refuse :Fathom view reset and forward over an open comment"] = function()
  start()
  open_review()
  child.type_keys("1G", "\\va")
  E.wait_for(E.IN_POPUP, "the comment popup")
  child.type_keys("a thought")
  child.cmd("Fathom view reset")
  child.cmd("Fathom forward")
  expect_match(notes(), "Close the window over the diff first, then :Fathom view reset", true)
  expect_match(notes(), "Close the window over the diff first, then :Fathom forward", true)
  child.type_keys("<C-s>")
  E.wait_for(E.BACK_IN_DIFF, "the diff")
  eq(child.lua_get(E.DRAFTS .. "[1].body"), "a thought")
end

T["reopening"]["should leave no diff behind when the review is closed while it reopens"] = function()
  start()
  open_review()
  -- The review's tab closes as soon as the new one is there.
  child.lua([[
    local session = require("fathom.pr").session
    require("fathom.pr").reset_view()
    vim.schedule(function()
      vim.cmd(vim.api.nvim_tabpage_get_number(session.tab) .. "tabclose")
    end)
  ]])
  E.wait_for(NO_SESSION, "the review to end")
  E.wait_for([[#vim.tbl_filter(function(tab)
    return require("codediff.ui.lifecycle").get_session(tab) ~= nil
  end, vim.api.nvim_list_tabpages()) == 0 and #vim.api.nvim_list_tabpages() == 1]], "the reopened diff to close", 5000)
  vim.uv.sleep(500)
  eq(#child.api.nvim_list_tabpages(), 1)
  eq(child.lua_get(ENTER_MAP), "")
  expect_no_match(notes(), "Invalid tabpage", true)
  open_review()
end

T["reopening"]["should show the new head's text after forward"] = function()
  start()
  open_review()
  pr_advance({ ["a.txt"] = { "TWO", "inserted", "x", "y" } })
  child.cmd("Fathom forward")
  wait_note("Moved #7 to")
  E.wait_for(REOPENED, "the reopened diff", 15000)
  E.wait_ready("a.txt")
  eq(shown(), { "TWO", "inserted", "x", "y" })
end

return T
