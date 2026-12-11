-- Threads in the diff: signs for a cached GitHub thread and a draft, ]n / [n
-- between them across files, the thread float (<leader>vt), and a reply
-- draft made with r that shows on the finish screen. gh is a stub; git is
-- real.
local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local sandbox = E.sandbox()
local saved_path = vim.env.PATH

local T_DIR, repo, origin

-- gh api graphql answers the pull from graphql.json.
local GH = [[#!/usr/bin/env bash
dir=$(dirname "$0")/..
case "$1 $2" in
  "api graphql") cat "$dir/graphql.json" ;;
  "pr view") echo "title: Feature" ;;
  "pr list") echo "[]" ;;
esac
]]

local function write_pr()
  local pr = {
    id = "PR_7",
    url = "https://github.com/o/r/pull/7",
    createdAt = "2026-12-10T09:00:00Z",
    title = "Feature",
    body = "Changes a and b.",
    headRefOid = "0000000000000000000000000000000000000007",
    baseRefOid = "0000000000000000000000000000000000000000",
    headRefName = "feature",
    baseRefName = "main",
    state = "OPEN",
    author = { login = "agent" },
    reviewThreads = {
      nodes = {
        {
          id = "PRRT_b",
          isResolved = false,
          isOutdated = false,
          path = "b.txt",
          line = 2,
          diffSide = "RIGHT",
          viewerCanReply = true,
          comments = {
            nodes = {
              { id = "C1", body = "Why is b changed?", createdAt = "2026-12-10T10:00:00Z", author = { login = "octocat" }, state = "SUBMITTED" },
              { id = "C2", body = "To match a.", createdAt = "2026-12-10T10:30:00Z", author = { login = "agent" }, state = "SUBMITTED" },
            },
          },
        },
        {
          id = "PRRT_done",
          isResolved = true,
          isOutdated = false,
          path = "b.txt",
          line = 3,
          diffSide = "RIGHT",
          viewerCanReply = true,
          comments = { nodes = { { id = "C3", body = "Settled.", createdAt = "2026-12-10T10:00:00Z", author = { login = "octocat" }, state = "SUBMITTED" } } },
        },
      },
    },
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
  vim.fn.writefile({ "b1", "b2", "b3", "b4" }, seed .. "/b.txt")
  E.git(seed, "add", ".")
  E.git(seed, "commit", "-q", "-m", "base")
  E.git(seed, "checkout", "-q", "-b", "feature")
  vim.fn.writefile({ "two", "x", "y" }, seed .. "/a.txt")
  vim.fn.writefile({ "b1", "B2", "B3", "b4" }, seed .. "/b.txt")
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
    _G.notes = {}
    vim.notify = function(msg) table.insert(_G.notes, msg) end
    package.loaded.telescope = nil
    package.preload.telescope = function() error("no telescope in tests") end
  ]])
  child.lua([[require("fathom.pr")._proc = ...]], { T_DIR .. "/proc" })
  vim.fn.mkdir(T_DIR .. "/proc", "p")
end

local IN_REVIEW = [[require("fathom.pr").session ~= nil]]
local ON_FINISH = [[vim.bo.filetype == "fathom_finish"]]
local IN_THREAD = [[vim.bo.filetype == "fathom_thread"]]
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

-- The thread signs on the modified pane: { row (0-based), glyph }, by row.
local SIGNS = [[(function()
  local _, mod = require("fathom.hooks").get_buffers()
  local ns = require("fathom.ui.signs").namespace
  local out = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(mod, ns, 0, -1, { details = true })) do
    if mark[4].sign_text then
      table.insert(out, { mark[2], vim.trim(mark[4].sign_text) })
    end
  end
  table.sort(out, function(a, b) return a[1] < b[1] end)
  return out
end)()]]

local function signs_wait(expected, what)
  E.wait_for(string.format("vim.deep_equal(%s, %s)", SIGNS, vim.inspect(expected, { newline = " ", indent = "" })), what)
end

local function at(file, line)
  E.wait_for(string.format(
    [[(function()
      local f, l = require("fathom.hooks").get_cursor_position()
      -- The file's buffer has fathom's keys once codediff has registered it.
      return f == %q and l == %d and vim.api.nvim_win_get_config(0).relative == ""
        and vim.fn.maparg("]n", "n", false, true).buffer == 1
    end)()]],
    file,
    line
  ), file .. ":" .. line)
end

local THREAD_TEXT = [[(function()
  local view = require("fathom.ui.thread")._view()
  if not view then return "" end
  return table.concat(vim.api.nvim_buf_get_lines(view.buf, 0, -1, false), "\n")
end)()]]

local function thread_wait(text, what)
  E.wait_for(string.format("(%s):find(%q, 1, true) ~= nil", THREAD_TEXT, text), what)
end

local function thread_title()
  return child.lua_get([[(function()
    local title = vim.api.nvim_win_get_config(require("fathom.ui.thread")._view().win).title
    return table.concat(vim.tbl_map(function(chunk) return chunk[1] end, title))
  end)()]])
end

local function finish_text()
  return child.lua_get([[(function()
    local screen = require("fathom.ui.finish")._current()
    if not screen then return "" end
    return table.concat(vim.api.nvim_buf_get_lines(screen.frame.list_buf, 0, -1, false), "\n")
  end)()]])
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

T["should draw signs for a draft and for cached threads, and walk them with ]n and [n across files"] = function()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "issue", body = "Draft on a" }) require("fathom.ui.signs").refresh()]])
  signs_wait({ { 0, "●" } }, "the draft's sign")
  child.api.nvim_win_set_cursor(0, { 1, 0 })
  child.type_keys("]n")
  at("b.txt", 2)
  signs_wait({ { 1, "◆" }, { 2, "◇" } }, "the open and resolved threads' signs")
  child.type_keys("]n")
  at("b.txt", 3)
  child.type_keys("[n")
  at("b.txt", 2)
  child.type_keys("[n")
  at("a.txt", 1)
  child.type_keys("[n")
  eq(child.lua_get([[_G.notes[#_G.notes] ]]), "No previous comments or threads")
end

T["should open the thread on the line with <leader>vt and reply with r, the reply reaching the finish screen"] = function()
  start()
  open_review()
  child.lua([[require("fathom.drafts").draft_add({ path = "a.txt", line = 1, type = "note", body = "Draft on a" }) require("fathom.ui.signs").refresh()]])
  child.api.nvim_win_set_cursor(0, { 1, 0 })
  child.type_keys("]n")
  at("b.txt", 2)
  eq(child.lua_get([[require("fathom.config").get().keymaps.thread_open]]), "<leader>vt")
  child.type_keys("\\vt")
  E.wait_for(IN_THREAD, "the thread float")
  local text = child.lua_get(THREAD_TEXT)
  expect_match(text, "@octocat", true)
  expect_match(text, "Why is b changed?", true)
  expect_match(text, "╌", true)
  expect_match(text, "@agent", true)
  expect_match(thread_title(), "◆ line 2  open", true)
  -- Window options despite the user's global number settings.
  eq(child.lua_get([[{ vim.wo.number, vim.wo.relativenumber, vim.wo.signcolumn }]]), { false, false, "no" })
  -- Anchored to the code window, under the line.
  eq(child.lua_get([[vim.api.nvim_win_get_config(0).relative]]), "win")

  child.type_keys("r")
  E.wait_for([[vim.bo.filetype == "markdown" and vim.api.nvim_win_get_config(0).relative ~= ""]], "the reply float")
  child.type_keys("Agreed, keep it.", "<Esc>", ":wq<CR>")
  E.wait_for(IN_THREAD, "the thread float again")
  thread_wait("draft, sent with the review", "the reply shown as a draft")
  expect_match(child.lua_get(THREAD_TEXT), "@me", true)
  expect_match(child.lua_get(THREAD_TEXT), "Agreed, keep it.", true)

  -- [n inside the float moves it to the draft on a.txt.
  child.type_keys("[n")
  thread_wait("Draft on a", "the float on the draft")
  expect_match(thread_title(), "● line 1  your draft", true)
  child.type_keys("q")
  E.wait_for([[require("fathom.ui.thread")._view() == nil]], "the float to close")

  child.type_keys(":wqa<CR>")
  E.wait_for(ON_FINISH, "the finish screen")
  local list = finish_text()
  expect_match(list, "reply%s+to @octocat%s+b%.txt:2")
  expect_match(list, "Agreed, keep it.", true)
  local plan = child.lua_get([[(function()
    local screen = require("fathom.ui.finish")._current()
    local plan = require("fathom.core.review").review_submit_plan(screen.state.review, "")
    return plan.replies
  end)()]])
  eq(#plan, 1)
  eq({ plan[1].thread_id, plan[1].body }, { "PRRT_b", "Agreed, keep it." })
end

T["should edit a reply draft with e in the float and show threads as virtual lines with ui.virtual_text"] = function()
  start()
  child.lua([[require("fathom.config").config.ui.virtual_text = true]])
  open_review()
  child.lua([[
    local session = require("fathom.pr").session
    assert(require("fathom.ui.thread").reply_add(session, "PRRT_b", "first words"))
    require("fathom.ui.signs").refresh()
  ]])
  child.type_keys("]n")
  at("b.txt", 2)
  local VIRT = [[(function()
    local _, mod = require("fathom.hooks").get_buffers()
    local ns = require("fathom.ui.signs").namespace
    local out = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(mod, ns, 0, -1, { details = true })) do
      for _, line in ipairs(mark[4].virt_lines or {}) do
        table.insert(out, table.concat(vim.tbl_map(function(chunk) return chunk[1] end, line)))
      end
    end
    return table.concat(out, "\n")
  end)()]]
  E.wait_for(VIRT .. ":find('first words', 1, true) ~= nil", "the thread's virtual lines")
  local virt = child.lua_get(VIRT)
  expect_match(virt, "@octocat", true)
  expect_match(virt, "Why is b changed?", true)
  expect_match(virt, "first words", true)
  child.type_keys("\\vt")
  E.wait_for(IN_THREAD, "the thread float")
  child.type_keys("G", "e")
  E.wait_for([[vim.bo.filetype == "markdown" and vim.api.nvim_win_get_config(0).relative ~= ""]], "the edit float")
  eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { "first words" })
  child.type_keys("ccchanged words", "<Esc>", ":wq<CR>")
  E.wait_for(IN_THREAD, "the thread float again")
  thread_wait("changed words", "the edited reply")
  local bodies = child.lua_get([[(function()
    local s = require("fathom.pr").session
    local review = require("fathom.core.review").review_load_pr(s.repo.slug, s.number)
    return vim.tbl_map(function(d) return d.body end, review.drafts)
  end)()]])
  eq(bodies, { "changed words" })
end

T["should edit your reply draft with r instead of adding a second one"] = function()
  start()
  open_review()
  child.lua([[
    local session = require("fathom.pr").session
    assert(require("fathom.ui.thread").reply_add(session, "PRRT_b", "first words"))
    require("fathom.ui.signs").refresh()
  ]])
  child.type_keys("]n")
  at("b.txt", 2)
  child.type_keys("\\vt")
  E.wait_for(IN_THREAD, "the thread float")
  child.type_keys("r")
  E.wait_for([[vim.bo.filetype == "markdown" and vim.api.nvim_win_get_config(0).relative ~= ""]], "the edit float")
  eq(child.lua_get([[vim.api.nvim_win_get_config(0).title[1][1] ]]), " Edit reply ")
  eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { "first words" })
  child.type_keys("A, and more", "<Esc>", ":wq<CR>")
  E.wait_for(IN_THREAD, "the thread float again")
  thread_wait("first words, and more", "the edited reply")
  local bodies = child.lua_get([[(function()
    local s = require("fathom.pr").session
    local review = require("fathom.core.review").review_load_pr(s.repo.slug, s.number)
    return vim.tbl_map(function(d) return d.body end, review.drafts)
  end)()]])
  eq(bodies, { "first words, and more" })
end

return T
