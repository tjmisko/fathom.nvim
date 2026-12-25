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

return T
