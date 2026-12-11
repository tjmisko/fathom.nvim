-- The PR overview (:Fathom overview, <leader>vo) in a review: the PR and its
-- conversation from the cache, a PR comment posted at once, and a draft made
-- into an issue from the finish screen. gh is a stub; git is real.
local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = H.eq, H.expect_match, H.expect_no_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local sandbox = E.sandbox()
local saved_path = vim.env.PATH

local T_DIR, repo, origin

-- gh api graphql: addComment answers after comment.hang is gone, fails while
-- comment.fail exists, and logs to comment.log; createIssue likewise with
-- issue.hang, issue.fail and issue.log; everything else is the pull, from
-- graphql.json.
local GH = [[#!/usr/bin/env bash
dir=$(dirname "$0")/..
case "$1 $2" in
  "api graphql")
    case "$*" in
      *addComment*)
        while [ -f "$dir/comment.hang" ]; do sleep 0.05; done
        echo "$*" >> "$dir/comment.log"
        if [ -f "$dir/comment.fail" ]; then echo "gh: HTTP 502: Bad Gateway" >&2; exit 1; fi
        echo '{"data":{"addComment":{"commentEdge":{"node":{"id":"IC_NEW","body":"posted","createdAt":"2026-12-10T12:00:00Z","author":{"login":"me"},"url":"u"}}}}}' ;;
      *createIssue*)
        while [ -f "$dir/issue.hang" ]; do sleep 0.05; done
        echo "$*" >> "$dir/issue.log"
        if [ -f "$dir/issue.fail" ]; then echo "gh: HTTP 410: Issues are disabled" >&2; exit 1; fi
        echo '{"data":{"createIssue":{"issue":{"id":"I_1","number":42,"url":"https://github.com/o/r/issues/42"}}}}' ;;
      *) cat "$dir/graphql.json" ;;
    esac ;;
  "pr view") echo "title: Feature" ;;
  "pr list") echo "[]" ;;
esac
]]

local function log_read(name)
  local path = T_DIR .. "/" .. name
  return vim.fn.filereadable(path) == 1 and table.concat(vim.fn.readfile(path), "\n") or ""
end

local function touch(name)
  vim.fn.writefile({}, T_DIR .. "/" .. name)
end

local function remove(name)
  vim.fn.delete(T_DIR .. "/" .. name)
end

local function write_pr()
  local pr = {
    id = "PR_7",
    url = "https://github.com/o/r/pull/7",
    createdAt = "2026-12-10T09:00:00Z",
    title = "Feature",
    body = "## Summary\n\nMakes `two` the first line.\n\n- one bullet",
    headRefOid = "0000000000000000000000000000000000000007",
    baseRefOid = "0000000000000000000000000000000000000000",
    headRefName = "feature",
    baseRefName = "main",
    state = "OPEN",
    author = { login = "agent" },
    additions = 1,
    deletions = 1,
    changedFiles = 1,
    reviews = { nodes = { { id = "R1", state = "CHANGES_REQUESTED", body = "Needs work.", submittedAt = "2026-12-10T10:30:00Z", author = { login = "octocat" } } } },
    comments = { nodes = { { id = "IC1", body = "Why `two`?", createdAt = "2026-12-10T10:00:00Z", author = { login = "octocat" } } } },
  }
  vim.fn.writefile({
    vim.json.encode({ data = { rateLimit = { cost = 1, remaining = 4999 }, viewer = { login = "me" }, repository = { id = "R_repo", pullRequest = pr } } }),
  }, T_DIR .. "/graphql.json")
end

local function setup_repos()
  T_DIR = E.tempdir()
  vim.fn.mkdir(T_DIR .. "/bin", "p")
  vim.fn.writefile(vim.split(GH, "\n"), T_DIR .. "/bin/gh")
  vim.fn.setfperm(T_DIR .. "/bin/gh", "rwxr-xr-x")
  write_pr()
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
  E.git(repo, "worktree", "add", "-q", T_DIR .. "/agent", "-b", "feature", "origin/feature")
end

local function start()
  vim.env.PATH = T_DIR .. "/bin:" .. saved_path
  E.restart(repo)
  child.lua([[
    _G.notes, _G.opened = {}, {}
    vim.notify = function(msg) table.insert(_G.notes, msg) end
    vim.ui.open = function(url) table.insert(_G.opened, url) return {}, nil end
    package.loaded.telescope = nil
    package.preload.telescope = function() error("no telescope in tests") end
  ]])
  child.lua([[require("fathom.pr")._proc = ...]], { T_DIR .. "/proc" })
  vim.fn.mkdir(T_DIR .. "/proc", "p")
end

local IN_REVIEW = [[require("fathom.pr").session ~= nil]]
local IN_OVERVIEW = [[vim.bo.filetype == "fathom_overview"]]
local ON_FINISH = [[vim.bo.filetype == "fathom_finish"]]
-- The session has read the PR from GitHub (the open's background pull).
local REFRESHED = [[(function()
  local s = require("fathom.pr").session
  return s ~= nil and s.snapshot ~= nil and not s.refresh_running
end)()]]

local function open_review()
  child.cmd("Fathom 7")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
  E.wait_for(REFRESHED, "the pull to land")
end

local OVERVIEW_TEXT = [[(function()
  local screen = require("fathom.ui.overview")._current()
  if not screen then return "" end
  local lines = vim.api.nvim_buf_get_lines(screen.frame.header_buf, 0, -1, false)
  vim.list_extend(lines, vim.api.nvim_buf_get_lines(screen.frame.list_buf, 0, -1, false))
  return table.concat(lines, "\n")
end)()]]

local function overview_text()
  return child.lua_get(OVERVIEW_TEXT)
end

local function overview_wait(text, what)
  E.wait_for(string.format("(%s):find(%q, 1, true) ~= nil", OVERVIEW_TEXT, text), what)
end

local function overview_open()
  child.cmd("Fathom overview")
  E.wait_for(IN_OVERVIEW, "the overview")
end

local function finish_text()
  return child.lua_get([[(function()
    local screen = require("fathom.ui.finish")._current()
    if not screen then return "" end
    return table.concat(vim.api.nvim_buf_get_lines(screen.frame.list_buf, 0, -1, false), "\n")
  end)()]])
end

local function finish_wait(text, what)
  E.wait_for(string.format([[(function()
    local screen = require("fathom.ui.finish")._current()
    if not screen then return false end
    return table.concat(vim.api.nvim_buf_get_lines(screen.frame.list_buf, 0, -1, false), "\n"):find(%q, 1, true) ~= nil
  end)()]], text), what)
end

-- Write a comment in the compose float and :wq it.
local function compose(text)
  child.type_keys("c")
  E.wait_for([[vim.bo.filetype == "markdown" and vim.api.nvim_win_get_config(0).relative ~= ""]], "the compose float")
  child.type_keys(text, "<Esc>", ":wq<CR>")
  E.wait_for(IN_OVERVIEW, "back in the overview")
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      vim.fn.delete(sandbox .. "/state", "rf")
      vim.fn.delete(sandbox .. "/data", "rf")
      vim.fn.delete(sandbox .. "/cache", "rf")
      setup_repos()
    end,
    post_case = function()
      vim.env.PATH = saved_path
      vim.fn.delete(T_DIR, "rf")
    end,
    post_once = function()
      child.stop()
      vim.fn.delete(sandbox, "rf")
    end,
  },
})

T["overview"] = MiniTest.new_set()

T["overview"]["should show the pr, its description and conversation from the snapshot"] = function()
  start()
  open_review()
  overview_open()
  local text = overview_text()
  expect_match(text, "#7 Feature", true)
  expect_match(text, " open ", true)
  expect_match(text, "@agent  main ← feature", true)
  expect_match(text, "+1 −1  1 file", true)
  expect_match(text, "@octocat requested changes", true)
  expect_match(text, "updated just now", true)
  expect_match(text, "@agent  opened", true)
  expect_match(text, "  Summary\n\n  Makes `two` the first line.\n\n  • one bullet", true)
  expect_match(text, "@octocat  commented", true)
  expect_match(text, "@octocat  requested changes", true)
  -- Over the diff: wide and as tall as the editor allows.
  local width = child.lua_get([[vim.api.nvim_win_get_width(require("fathom.ui.overview")._current().frame.list_win)]])
  eq(width, 130)
  eq(child.lua_get([[vim.api.nvim_win_get_height(0)]]) > 25, true)
end

T["overview"]["should open with <leader>vo from the diff, jump between entries and close with q"] = function()
  start()
  open_review()
  eq(child.lua_get([[require("fathom.config").get().keymaps.overview]]), "<leader>vo")
  -- No mapleader set: <leader> is the backslash.
  child.type_keys("\\vo")
  E.wait_for(IN_OVERVIEW, "the overview from the keymap")
  child.type_keys("]]")
  expect_match(child.api.nvim_get_current_line(), "@octocat  commented", true)
  child.type_keys("]]")
  expect_match(child.api.nvim_get_current_line(), "@octocat  requested changes", true)
  child.type_keys("[[")
  expect_match(child.api.nvim_get_current_line(), "@octocat  commented", true)
  child.type_keys("gx")
  eq(child.lua_get("_G.opened"), { "https://github.com/o/r/pull/7" })
  child.type_keys("q")
  E.wait_for([[require("fathom.ui.overview")._current() == nil]], "the overview to close")
  eq(child.lua_get([[vim.api.nvim_win_get_config(0).relative]]), "")
end

T["overview"]["should refresh with R, turning a spinner until the pull lands"] = function()
  start()
  open_review()
  overview_open()
  child.lua([[require("fathom.pr").session.snapshot.fetched_at = os.time() - 300]])
  -- Hold the pull until the spinner has been seen.
  child.lua([[require("fathom.github").runner_set(function(cmd, opts, on_exit)
    _G.held = function() vim.system(cmd, opts, on_exit) end
    return {}
  end)]])
  child.type_keys("R")
  overview_wait("cached 5 min ago", "the spinner and the cache's age")
  child.lua([[_G.held()]])
  overview_wait("updated just now", "the refresh to land")
end

T["overview"]["should draw a refresh that lands before any tick sees it running"] = function()
  start()
  open_review()
  -- Slow ticks: the every-50-ticks redraw is far off, so only the tick after
  -- the pull can draw it.
  child.lua([[require("fathom.ui.overview").TICK_MS = 1000]])
  overview_open()
  child.lua([[require("fathom.pr").session.snapshot.fetched_at = os.time() - 300]])
  -- The pull answers at once, from graphql.json, when released.
  child.lua([[local path = ...
  require("fathom.github").runner_set(function(cmd, opts, on_exit)
    _G.held = function()
      on_exit({ code = 0, stdout = table.concat(vim.fn.readfile(path), "\n"), stderr = "" })
    end
    return {}
  end)]], { T_DIR .. "/graphql.json" })
  -- R draws the spinner itself; the pull lands before the timer next fires.
  local shown = child.lua_get(string.format([[(function()
    vim.api.nvim_feedkeys("R", "x", false)
    local text = %s
    _G.held()
    return text
  end)()]], OVERVIEW_TEXT))
  expect_match(shown, "cached 5 min ago", true)
  E.wait_for(string.format("(%s):find(%q, 1, true) ~= nil", OVERVIEW_TEXT, "updated just now"), "the refresh to land", 3000)
end

T["overview"]["should pull with <leader>vp from the diff and say so when the pull lands or fails"] = function()
  start()
  open_review()
  -- The open's own pull has landed; then each pull answers from graphql.json, or fails.
  E.wait_for([[not require("fathom.pr").session.refresh_running]], "the open's pull")
  child.lua([[require("fathom.pr").session.snapshot.fetched_at = os.time() - 300]])
  child.lua([[local path = ...
  require("fathom.github").runner_set(function(cmd, opts, on_exit)
    if _G.pull_fails then
      on_exit({ code = 1, stdout = "", stderr = "HTTP 502" })
    else
      on_exit({ code = 0, stdout = table.concat(vim.fn.readfile(path), "\n"), stderr = "" })
    end
    return {}
  end)]], { T_DIR .. "/graphql.json" })
  child.type_keys("\\vp")
  E.wait_for([[_G.notes[#_G.notes] == "Pulled #7 from GitHub"]], "the pull to land")
  overview_open()
  overview_wait("updated just now", "the fresh overview")
  child.type_keys("q")
  child.lua([[_G.pull_fails = true]])
  child.cmd("Fathom pull")
  E.wait_for([[(_G.notes[#_G.notes] or ""):find("^Could not pull #7: .*HTTP 502") ~= nil]], "the failure")
end

T["overview"]["should post a pr comment at once, showing posting until GitHub answers"] = function()
  touch("comment.hang")
  start()
  open_review()
  overview_open()
  compose("Thanks, looks right.")
  overview_wait("posting", "the comment marked posting")
  expect_match(overview_text(), "@me  commented", true)
  expect_match(overview_text(), "Thanks, looks right.", true)
  remove("comment.hang")
  E.wait_for(string.format("not (%s):find('posting', 1, true)", OVERVIEW_TEXT), "the comment to settle")
  expect_match(overview_text(), "Thanks, looks right.", true)
  local log = log_read("comment.log")
  expect_match(log, "subject=PR_7", true)
  expect_match(log, "body=Thanks, looks right.", true)
  -- In the cache too, so it shows after the review closes, until the next pull.
  local timeline = child.lua_get([[(function()
    local s = require("fathom.pr").session
    return vim.tbl_map(function(entry) return entry.id end, require("fathom.core.cache").cache_read(s.repo.slug, 7).timeline)
  end)()]])
  eq(timeline[#timeline], "IC_NEW")
end

T["overview"]["should keep a comment GitHub refused, and post it again with c"] = function()
  touch("comment.fail")
  start()
  open_review()
  overview_open()
  compose("Try this.")
  overview_wait("✗ not posted: ", "the failure")
  expect_match(overview_text(), "HTTP 502: Bad Gateway, c to retry", true)
  expect_match(overview_text(), "Try this.", true)
  remove("comment.fail")
  child.type_keys("c")
  E.wait_for([[vim.bo.filetype == "markdown"]], "the compose float again")
  eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { "Try this." })
  expect_match(child.lua_get([[vim.api.nvim_win_get_config(0).title[1][1] ]]), "Retry comment on #7", true)
  child.type_keys("<Esc>", "A again<Esc>", ":wq<CR>")
  E.wait_for(string.format("not (%s):find('not posted', 1, true) and not (%s):find('posting', 1, true)", OVERVIEW_TEXT, OVERVIEW_TEXT), "the retry to post")
  expect_match(overview_text(), "Try this. again", true)
  expect_match(log_read("comment.log"), "body=Try this. again", true)
end

T["overview"]["should cancel the comment with :q!"] = function()
  start()
  open_review()
  overview_open()
  child.type_keys("c")
  E.wait_for([[vim.bo.filetype == "markdown"]], "the compose float")
  child.type_keys("never mind", "<Esc>", ":q!<CR>")
  E.wait_for(IN_OVERVIEW, "back in the overview")
  expect_no_match(overview_text(), "never mind", true)
  eq(log_read("comment.log"), "")
end

T["overview"]["should refuse outside a review"] = function()
  start()
  child.cmd("Fathom overview")
  eq(child.lua_get([[_G.notes[#_G.notes] ]]), "Not in a pull request review")
end

T["issue"] = MiniTest.new_set()

T["issue"]["should make the selected draft an issue with I and take it out of the review"] = function()
  touch("issue.hang")
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "issue", body = "Two is wrong here\nIt should stay one." })]])
  child.type_keys(":wqa<CR>")
  E.wait_for(ON_FINISH, "the finish screen")
  child.type_keys("I")
  finish_wait("creating issue", "the draft marked while creating")
  remove("issue.hang")
  finish_wait("issue #42", "the issue to be created")
  local log = log_read("issue.log")
  expect_match(log, "repo=R_repo", true)
  expect_match(log, "title=Two is wrong here", true)
  local commit = vim.trim(E.git(T_DIR .. "/agent", "rev-parse", "HEAD"))
  expect_match(log, "\n\nhttps://github.com/", true)
  expect_match(log, "/blob/" .. commit .. "/a.txt#L1\n\nFrom the review of [#7](https://github.com/o/r/pull/7)", true)
  eq(child.lua_get([[#require("fathom.ui.finish")._current().state.review.drafts]]), 0)
  eq(child.lua_get([[require("fathom.drafts").count()]]), 0)
  expect_match(finish_text(), "issue #42", true)
end

T["issue"]["should link the PR head when the review's commit is not on GitHub"] = function()
  local agent = T_DIR .. "/agent"
  vim.fn.writefile({ "two", "x", "y", "tidied" }, agent .. "/a.txt")
  E.git(agent, "commit", "-q", "-am", "unpushed")
  local pr_head = vim.trim(E.git(origin, "rev-parse", "feature"))
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "issue", body = "On a pushed line" })]])
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 4, type = "issue", body = "On the unpushed line" })]])
  child.type_keys(":wqa<CR>")
  E.wait_for(ON_FINISH, "the finish screen")
  child.type_keys("I")
  finish_wait("issue #42", "the first issue")
  child.type_keys("I")
  E.wait_for([[#require("fathom.ui.finish")._current().state.issued == 2]], "the second issue")
  local log = log_read("issue.log")
  -- The pushed line carried to the PR head; the unpushed one links its file there.
  expect_match(log, "/blob/" .. pr_head .. "/a.txt#L1\n\nFrom the review of [#7]", true)
  expect_match(log, "On the unpushed line\n\nhttps://github.com/", true)
  expect_match(log, "/blob/" .. pr_head .. "/a.txt\n\nFrom the review of [#7]", true)
  expect_no_match(log, vim.trim(E.git(agent, "rev-parse", "HEAD")), true)
end

T["issue"]["should keep the draft when GitHub refuses the issue, with the reason and I to retry"] = function()
  touch("issue.fail")
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "issue", body = "Keep me" })]])
  child.type_keys(":wqa<CR>")
  E.wait_for(ON_FINISH, "the finish screen")
  child.type_keys("I")
  finish_wait("I to retry", "the failure")
  expect_match(finish_text(), "✗ not created: ", true)
  expect_match(finish_text(), "HTTP 410", true)
  eq(child.lua_get([[require("fathom.drafts").count()]]), 1)
  remove("issue.fail")
  child.type_keys("I")
  finish_wait("issue #42", "the retry")
  eq(child.lua_get([[require("fathom.drafts").count()]]), 0)
end

return T
