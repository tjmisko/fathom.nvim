-- :Review N reviews a pull request in the checkout that has its branch, and
-- :q / :wq in its last window, or :qa anywhere in it, end it on the finish screen. gh is a stub; git is real.
local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = H.eq, H.expect_match, H.expect_no_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local sandbox = E.sandbox()
local saved_path = vim.env.PATH

-- origin has main and feature; PR 7 points at feature. repo is a clone with
-- main checked out; agent is a worktree with feature.
local T_DIR, repo, agent, origin

local GH = [[#!/usr/bin/env bash
dir=$(dirname "$0")/..
case "$1 $2" in
  "pr view")
    case "$*" in
      *--json*) cat "$dir/pr.json" ;;
      *) echo "title: Feature" ;;
    esac ;;
  "pr list")
    [ -f "$dir/list.fail" ] && { echo "gh: offline" >&2; exit 1; }
    cat "$dir/list.json" ;;
  "pr review")
    [ -f "$dir/review.fail" ] && { echo "gh: review failed" >&2; exit 1; }
    echo "$*" >> "$dir/gh.log"
    while [ $# -gt 0 ]; do [ "$1" = --body-file ] && cp "$2" "$dir/review.body"; shift; done ;;
esac
]]

local function write_pr(body)
  vim.fn.writefile({
    vim.json.encode({ title = "Feature", body = body or "", baseRefName = "main", headRefName = "feature" }),
  }, T_DIR .. "/pr.json")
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
      if item == want or (type(item) == "table" and item.number == want) then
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
  child.lua([[require("review.pr")._proc = ...]], { T_DIR .. "/proc" })
  vim.fn.mkdir(T_DIR .. "/proc", "p")
end

local function answers(...)
  child.lua("_G.answers = { ... }", { ... })
end

local function notes()
  return table.concat(child.lua_get("_G.notes"), "\n")
end

local function state_dir()
  return child.lua_get([[require("review.pr").state_root(...) .. "/pr-7"]], { origin })
end

local IN_REVIEW = [[require("review.pr").session ~= nil]]
local ON_FINISH = [[vim.bo.filetype == "review_finish"]]
local NO_SESSION = [[require("review.pr").session == nil]]

local function open_review(arg)
  child.cmd("Review " .. (arg or "7"))
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
end

local ON_RESUME = [[vim.bo.filetype == "review_resume"]]

-- Open the paused review and answer the resume float with `key`.
local function reopen_paused(key)
  child.cmd("Review 7")
  E.wait_for(ON_RESUME, "the paused review float")
  child.type_keys(key)
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
end

local function finish_screen(cmd)
  child.type_keys(":" .. (cmd or "wqa") .. "<CR>")
  E.wait_for(ON_FINISH, "the finish screen")
end

local function finish_text()
  return table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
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

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      vim.fn.delete(sandbox .. "/state", "rf")
      vim.fn.delete(sandbox .. "/data", "rf")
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
  require("review.config").get().pr.worktree_cmd = function(branch, base)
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
  child.cmd("Review")
  E.wait_for([[_G.fake_picker ~= nil]], "the picker")
  child.lua([[_G.fake_picker.select()]])
  E.wait_for(IN_REVIEW, "a review session", 15000)
  eq(child.lua_get([[require("review.pr").session.number]]), 7)
end

T["open"]["should open nothing when the telescope picker closes without a choice"] = function()
  start()
  child.lua(FAKE_TELESCOPE)
  child.cmd("Review")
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
  eq(child.lua_get([[require("review.pr")._progress.win()]]), vim.NIL)
  eq(child.lua_get([[_G.echoes]]), 0)
end

T["open"]["should refuse when a claude process runs in the worktree"] = function()
  start()
  fake_claude_in(agent)
  child.cmd("Review 7")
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
  child.cmd("Review 7")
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

T["open"]["should order the file panel by the pr's review focus"] = function()
  write_pr("## Review focus\n### Core\n- `a.txt` — The change.\n")
  start()
  child.lua([[require("review.config").get().focus = { enabled = true }]])
  open_review()
  eq(child.lua_get([[require("review.focus").current().core[1].intent]]), "The change.")
end

T["open"]["should find owner/repo#n through pr.repo_dirs from outside the repo"] = function()
  local elsewhere = E.tempdir()
  start(elsewhere)
  child.lua([[require("review.config").get().pr.repo_dirs = { ... }]], { T_DIR })
  open_review(require("review.pr").slug_of(origin) .. "#7")
  eq(child.fn.getcwd(), agent)
end

T["open"]["should say so when no checkout has owner/repo"] = function()
  start()
  child.cmd("Review nobody/nothing#7")
  E.wait_for([[#_G.notes > 0]], "a notification")
  expect_match(notes(), "No local checkout of nobody/nothing")
end

T["open"]["should switch to the open review instead of starting a second one"] = function()
  start()
  open_review()
  child.cmd("tabfirst")
  child.cmd("Review 7")
  eq(child.lua_get(IN_REVIEW .. [[ and vim.api.nvim_get_current_tabpage() == require("review.pr").session.tab]]), true)
  expect_match(notes(), "Already reviewing #7")
end

T["picker"] = MiniTest.new_set()

T["picker"]["should open the chosen pr when :Review has no argument"] = function()
  start()
  answers(7)
  child.cmd("Review")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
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
  child.type_keys("p")
  E.wait_for(NO_SESSION, "the review to pause")
  child.lua([[
    local select = vim.ui.select
    vim.ui.select = function(items, opts, cb)
      _G.listed = vim.tbl_map(opts.format_item, items)
      cb(nil)
    end
  ]])
  child.cmd("Review")
  E.wait_for([[_G.listed ~= nil]], "the pr list")
  local listed = child.lua_get("_G.listed")
  expect_match(listed[1], "^#7 .*paused · 0 comments, 0 reviewed, 1 edited")
  expect_match(listed[2], "^#3 ")
end

T["picker"]["should use the saved list when gh fails"] = function()
  start()
  answers(7)
  child.cmd("Review")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  E.wait_ready("a.txt")
  finish_screen("qa")
  child.type_keys("x")
  E.wait_for(NO_SESSION, "the review to end")
  vim.fn.writefile({}, T_DIR .. "/list.fail")
  answers(7)
  child.cmd("Review")
  E.wait_for(IN_REVIEW, "a review session from the saved list", 15000)
end

T["picker"]["should report gh failing when nothing is saved"] = function()
  vim.fn.writefile({}, T_DIR .. "/list.fail")
  start()
  child.cmd("Review")
  E.wait_for([[#_G.notes > 0]], "a notification")
  expect_match(notes(), "gh pr list failed: gh: offline")
end

T["exit"] = MiniTest.new_set()

-- The review windows still open in the review tab.
local REVIEW_WINDOWS = [[#require("review.pr").review_windows(require("review.pr").session)]]

local function go_to_review_window(index)
  child.lua([[
    local pr = require("review.pr")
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
  expect_match(finish_text(), "#7  Feature")
  expect_no_match(finish_text(), "Send to Claude")
  child.type_keys("<Esc>")
  eq(child.lua_get(ON_FINISH), false)
  eq(child.lua_get(IN_REVIEW), true)
  finish_screen("wq")
end

T["exit"]["should close a read-only diff pane on :wq without writing it"] = function()
  start()
  open_review()
  child.lua([[
    local lifecycle = require("codediff.ui.lifecycle")
    local original = lifecycle.get_windows(require("review.pr").session.tab)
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
  child.lua([[require("review.store").add("a.txt", 1, "note", "kept note")]])
  child.type_keys(":q<CR>")
  E.wait_for(REVIEW_WINDOWS .. " == 1", "a review window to close")
  child.cmd("botright new")
  local tabs = #child.api.nvim_list_tabpages()
  child.cmd("Review view reset")
  E.wait_for(REVIEW_WINDOWS .. " == 3", "the review windows to come back", 15000)
  E.wait_ready("a.txt")
  eq(#child.api.nvim_list_tabpages(), tabs)
  eq(child.lua_get(IN_REVIEW .. [[ and vim.api.nvim_get_current_tabpage() == require("review.pr").session.tab]]), true)
  eq(child.lua_get([[require("codediff.ui.lifecycle").get_session(require("review.pr").session.tab) ~= nil]]), true)
  eq(child.lua_get([[require("review.store").get_all()[1].text]]), "kept note")
  eq(child.fn.getcwd(), agent)
  eq(child.fn.getcwd(-1, -1), repo)
  finish_screen("qa")
end

T["view"]["should warn outside a pull request review"] = function()
  start()
  child.cmd("Review view reset")
  expect_match(notes(), "Not in a pull request review")
end

T["view"]["should reject an unknown view action"] = function()
  start()
  child.cmd("Review view sideways")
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
  child.type_keys("1G", "i")
  E.wait_for(E.IN_POPUP, "the comment popup")
  child.type_keys("popup note", "<Esc>", ":wq<CR>")
  E.wait_for(E.BACK_IN_DIFF, "the diff")
  eq(child.lua_get(ON_FINISH), false)
  eq(child.lua_get([[require("review.store").get_all()[1].text]]), "popup note")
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
  expect_match(finish_text(), "1 edited")
end

T["finish"] = MiniTest.new_set()

T["finish"]["should pause with edits and resume them on the next open"] = function()
  start()
  open_review()
  edit_agent()
  finish_screen()
  child.type_keys("p")
  E.wait_for(NO_SESSION, "the review to pause")
  eq(vim.fn.readfile(state_dir() .. "/worktree"), { agent })
  child.cmd("Review 7")
  E.wait_for(ON_RESUME, "the paused review float")
  local float = table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  expect_match(float, "#7 has a paused review")
  expect_match(float, "0 comments, 0 reviewed, 1 edited")
  eq(child.api.nvim_win_get_config(0).relative, "editor")
  child.type_keys("r")
  E.wait_for(IN_REVIEW, "a review session", 15000)
  eq(dirty(agent), true)
end

T["finish"]["should stash the edits when a paused review is discarded"] = function()
  start()
  open_review()
  edit_agent()
  finish_screen()
  child.type_keys("p")
  E.wait_for(NO_SESSION, "the review to pause")
  reopen_paused("d")
  eq(dirty(agent), false)
  expect_match(E.git(agent, "stash", "list"), "review #7: discarded edits")
end

T["finish"]["should leave a paused review alone when the resume float is cancelled"] = function()
  start()
  open_review()
  edit_agent()
  finish_screen()
  child.type_keys("p")
  E.wait_for(NO_SESSION, "the review to pause")
  child.cmd("Review 7")
  E.wait_for(ON_RESUME, "the paused review float")
  child.type_keys("q")
  E.wait_for([[vim.bo.filetype ~= "review_resume"]], "the float to close")
  eq(child.lua_get(NO_SESSION), true)
  eq(dirty(agent), true)
  eq(vim.fn.readfile(state_dir() .. "/worktree"), { agent })
end

T["finish"]["should keep comments across a pause"] = function()
  start()
  open_review()
  child.lua([[require("review.store").add("a.txt", 1, "note", "keep me")]])
  finish_screen()
  child.type_keys("p")
  E.wait_for(NO_SESSION, "the review to pause")
  reopen_paused("r")
  eq(child.lua_get([[require("review.store").get_all()[1].text]]), "keep me")
end

T["finish"]["should commit edits locally when finishing with commit"] = function()
  start()
  open_review()
  edit_agent()
  finish_screen()
  expect_match(finish_text(), "%[keep%]")
  child.type_keys("e")
  expect_match(finish_text(), "%[commit%]")
  child.type_keys("x")
  E.wait_for(NO_SESSION, "the review to end")
  eq(vim.trim(E.git(agent, "log", "-1", "--format=%s")), "refactor: review edits for #7")
  eq(dirty(agent), false)
  eq(vim.trim(E.git(origin, "rev-parse", "feature")), vim.trim(E.git(agent, "rev-parse", "HEAD~1")))
  eq(vim.fn.isdirectory(state_dir()), 0)
end

T["finish"]["should stash edits when finishing with discard and confirmed"] = function()
  start()
  open_review()
  edit_agent()
  finish_screen()
  child.type_keys("e", "e")
  answers(1)
  child.type_keys("x")
  E.wait_for(NO_SESSION, "the review to end")
  eq(dirty(agent), false)
  expect_match(E.git(agent, "stash", "list"), "review #7: discarded edits")
  eq(vim.fn.isdirectory(state_dir()), 0)
end

T["finish"]["should do nothing when discarding edits is not confirmed"] = function()
  start()
  open_review()
  edit_agent()
  finish_screen()
  child.type_keys("e", "e")
  answers(2)
  child.type_keys("x")
  eq(child.lua_get(ON_FINISH), true)
  eq(child.lua_get(IN_REVIEW), true)
  eq(dirty(agent), true)
end

T["finish"]["should keep edits and treat them as yours when finishing with keep"] = function()
  start()
  open_review()
  edit_agent()
  finish_screen()
  child.type_keys("x")
  E.wait_for(NO_SESSION, "the review to end")
  eq(dirty(agent), true)
  eq(vim.fn.filereadable(state_dir() .. "/comments.json"), 0)
  reopen_paused("r")
end

T["finish"]["should not show the edits row when there are none"] = function()
  start()
  open_review()
  finish_screen()
  expect_no_match(finish_text(), "Edits")
  child.type_keys("x")
  E.wait_for(NO_SESSION, "the review to end")
  eq(vim.fn.isdirectory(state_dir()), 0)
end

T["finish"]["should submit the comments and then settle the edits"] = function()
  start()
  open_review()
  edit_agent()
  child.lua([[require("review.store").add("a.txt", 1, "note", "hi there")]])
  finish_screen()
  child.type_keys("e", "c")
  E.wait_for(NO_SESSION, "the review to end")
  expect_match(table.concat(vim.fn.readfile(T_DIR .. "/gh.log"), "\n"), "pr review 7 %-R .- %-%-comment %-%-body%-file")
  expect_match(table.concat(vim.fn.readfile(T_DIR .. "/review.body"), "\n"), "hi there")
  eq(vim.trim(E.git(agent, "log", "-1", "--format=%s")), "refactor: review edits for #7")
end

T["finish"]["should approve with an empty body when there are no comments"] = function()
  start()
  open_review()
  finish_screen()
  child.type_keys("a")
  E.wait_for(NO_SESSION, "the review to end")
  expect_match(table.concat(vim.fn.readfile(T_DIR .. "/gh.log"), "\n"), "%-%-approve")
end

T["finish"]["should not request changes or comment without comments"] = function()
  start()
  open_review()
  finish_screen()
  child.type_keys("r")
  child.type_keys("c")
  eq(child.lua_get(ON_FINISH), true)
  eq(vim.fn.filereadable(T_DIR .. "/gh.log"), 0)
  expect_match(notes(), "Request changes needs a comment")
  expect_match(notes(), "No comments to submit")
end

T["finish"]["should keep the screen and the comments when gh fails"] = function()
  vim.fn.writefile({}, T_DIR .. "/review.fail")
  start()
  open_review()
  child.lua([[require("review.store").add("a.txt", 1, "note", "hi")]])
  finish_screen()
  child.type_keys("c")
  E.wait_for([[table.concat(_G.notes, "\n"):find("gh pr review failed") ~= nil]], "the failure")
  eq(child.lua_get(ON_FINISH), true)
  eq(child.lua_get([[require("review.store").count()]]), 1)
end

T["finish"]["should send the comments to the buffer :Review was called from"] = function()
  start()
  local prompt = T_DIR .. "/prompt.md"
  vim.fn.writefile({ "draft", "" }, prompt)
  child.cmd("edit " .. prompt)
  open_review()
  child.lua([[require("review.store").add("a.txt", 1, "note", "hi there")]])
  finish_screen()
  expect_match(finish_text(), "Send to Claude")
  child.type_keys("s")
  E.wait_for(NO_SESSION, "the review to end")
  local text = table.concat(vim.fn.readfile(prompt), "\n")
  expect_match(text, "^draft\n\n")
  expect_match(text, "hi there")
  eq(child.api.nvim_buf_get_name(0), prompt)
  eq(#child.api.nvim_list_tabpages(), 1)
  eq(vim.fn.filereadable(T_DIR .. "/gh.log"), 0)
end

T["finish"]["should treat closing the review tab another way as a pause"] = function()
  start()
  open_review()
  child.lua([[require("review.store").add("a.txt", 1, "note", "kept")]])
  child.cmd("tabclose")
  E.wait_for(NO_SESSION, "the session to end")
  eq(child.lua_get([[require("review.storage").get_storage_path()]]) ~= state_dir() .. "/comments.json", true)
  eq(vim.fn.filereadable(state_dir() .. "/comments.json"), 1)
end

return T
