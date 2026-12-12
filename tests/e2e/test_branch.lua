-- :Fathom branch: a branch reviewed from where it left its base, so what
-- the base did since stays out; the branch picker and the base picker; and
-- the branch's own review file.
local helpers = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = helpers.eq, helpers.expect_match, helpers.expect_no_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local PARSER_ON_MAIN = { "local parser = {}", "", "function parser.words(text)", "  return vim.split(text, ' ')", "end", "", "return parser" }
local PARSER_ON_TOPIC = {
  "local parser = {}",
  "",
  "function parser.words(text)",
  "  return vim.split(vim.trim(text), '%s+', { trimempty = true })",
  "end",
  "",
  "return parser",
}

---@type string the case's repository, with topic checked out
local repo

---Commit `lines` as `name` in `dir` with `message`.
---@param dir string
---@param name string
---@param lines string[]
---@param message string
local function file_commit(dir, name, lines, message)
  E.files_write(dir, { [name] = lines })
  E.git(dir, "add", name)
  E.git(dir, "commit", "-q", "-m", message)
end

---main: parser.lua and todo.txt, then (after topic branched off) a commit
---adding later_on_main.lua. topic: one commit changing parser.lua.
---@return string dir
local function repo_with_topic()
  local dir = E.repo_with_changes({ ["parser.lua"] = PARSER_ON_MAIN, ["todo.txt"] = { "write the docs" } })
  E.git(dir, "switch", "-q", "-c", "topic")
  file_commit(dir, "parser.lua", PARSER_ON_TOPIC, "split on any whitespace")
  E.git(dir, "switch", "-q", "main")
  file_commit(dir, "later_on_main.lua", { "return 'main went on'" }, "main went on")
  E.git(dir, "switch", "-q", "topic")
  return dir
end

---@return string
local function panel_text()
  return child.lua_get(E.EXPLORER_TEXT)
end

---Give the repository an origin remote (a bare clone) and fetch it.
---@return string remote
local function origin_add()
  local remote = E.tempdir()
  E.git(repo, "clone", "-q", "--bare", repo, remote)
  E.git(repo, "remote", "add", "origin", remote)
  E.git(repo, "fetch", "-q", "origin")
  return remote
end

-- Keep the arguments of every :CodeDiff fathom runs in _G.codediff_args.
local CODEDIFF_ARGS_RECORD = [[
  local nvim_cmd = vim.api.nvim_cmd
  vim.api.nvim_cmd = function(command, options)
    if command.cmd == "CodeDiff" then
      _G.codediff_args = command.args
    end
    return nvim_cmd(command, options or {})
  end
]]

local IN_FLOAT = [[vim.api.nvim_win_get_config(0).relative ~= ""]]

---Turn on the base picker and record :CodeDiff's arguments.
local function pick_base_on()
  child.lua([[require("fathom.config").setup({ branch = { pick_base = true } })]])
  child.lua(CODEDIFF_ARGS_RECORD)
end

---Run :Fathom branch, take the target picker's first entry, and wait for
---the base picker with its cursor on a line matching `pattern`.
---@param pattern string
local function base_picker_reach(pattern)
  child.cmd("Fathom branch")
  E.wait_for(IN_FLOAT, "the branch picker")
  child.type_keys("<CR>")
  E.wait_for(IN_FLOAT .. string.format([[ and vim.api.nvim_get_current_line():find(%q) ~= nil]], pattern), "the base picker on " .. pattern)
end

local T = E.suite({
  start = function()
    repo = repo_with_topic()
    return repo
  end,
})

T["should show the branch's changes and not the base's later commits when the checked-out branch is reviewed"] = function()
  child.cmd("Fathom branch topic")
  E.wait_ready("parser.lua")
  local panel = panel_text()
  expect_match(panel, "parser.lua", true)
  expect_no_match(panel, "later_on_main.lua", true)
  expect_no_match(panel, "todo.txt", true)
end

T["should list the checked-out branch first and open it when the picker's first entry is taken"] = function()
  child.cmd("Fathom branch")
  E.wait_for(IN_FLOAT, "the branch picker")
  expect_match(child.api.nvim_get_current_line(), "^topic %(current%)")
  child.type_keys("<CR>")
  E.wait_ready("parser.lua")
  expect_no_match(panel_text(), "later_on_main.lua", true)
end

T["should include uncommitted edits when the checked-out branch is reviewed"] = function()
  E.files_write(repo, { ["todo.txt"] = { "write the docs", "edited, not committed" } })
  child.cmd("Fathom branch topic")
  E.wait_ready("parser.lua")
  expect_match(panel_text(), "todo.txt", true)
end

T["should include uncommitted edits when the target is the upstream of the checked-out branch"] = function()
  local remote = origin_add()
  -- The bare clone's HEAD is topic; the default base must be main.
  E.git(repo, "remote", "set-head", "origin", "main")
  E.git(repo, "branch", "-q", "--set-upstream-to=origin/topic")
  E.files_write(repo, { ["todo.txt"] = { "write the docs", "edited, not committed" } })
  child.cmd("Fathom branch origin/topic")
  E.wait_ready("parser.lua")
  expect_match(panel_text(), "todo.txt", true)
  vim.fn.delete(remote, "rf")
end

T["should review a branch that is not checked out and leave the checkout alone"] = function()
  E.git(repo, "switch", "-q", "main")
  child.cmd("Fathom branch topic")
  E.wait_ready("parser.lua")
  expect_no_match(panel_text(), "later_on_main.lua", true)
  eq(vim.trim(E.git(repo, "branch", "--show-current")), "main")
  eq(vim.fn.readfile(repo .. "/parser.lua"), PARSER_ON_MAIN)
end

T["should ask codediff for the merge base of main and the working tree when no base is configured"] = function()
  child.lua(CODEDIFF_ARGS_RECORD)
  child.cmd("Fathom branch topic")
  E.wait_ready("parser.lua")
  eq(child.lua_get([[_G.codediff_args]]), { "main..." })
end

T["should take the base from a second picker that leaves out the target when branch.pick_base is on"] = function()
  pick_base_on()
  base_picker_reach("^main")
  local picker_lines = child.lua_get([[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")]])
  expect_no_match(picker_lines, "topic", true)
  child.type_keys("<CR>")
  E.wait_ready("parser.lua")
  eq(child.lua_get([[_G.codediff_args]]), { "main..." })
end

T["should use another base when it is picked in the base picker"] = function()
  E.git(repo, "branch", "-q", "release", "main~1")
  pick_base_on()
  base_picker_reach("^main")
  child.lua([[
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    for row, text in ipairs(lines) do
      if vim.startswith(text, "release") then
        vim.api.nvim_win_set_cursor(0, { row, 0 })
      end
    end
  ]])
  expect_match(child.api.nvim_get_current_line(), "^release")
  child.type_keys("<CR>")
  E.wait_ready("parser.lua")
  eq(child.lua_get([[_G.codediff_args]]), { "release..." })
end

T["should offer origin's HEAD first when it names a branch that exists only on the remote"] = function()
  local remote = origin_add()
  E.git(remote, "branch", "stable", "main")
  E.git(repo, "fetch", "-q", "origin")
  E.git(repo, "remote", "set-head", "origin", "stable")
  pick_base_on()
  base_picker_reach("^origin/stable")
  child.type_keys("<CR>")
  E.wait_ready("parser.lua")
  eq(child.lua_get([[_G.codediff_args]]), { "origin/stable..." })
  vim.fn.delete(remote, "rf")
end

T["should open no review when the base picker is closed without a choice"] = function()
  pick_base_on()
  base_picker_reach("^main")
  child.type_keys("q")
  E.wait_for([[vim.api.nvim_win_get_config(0).relative == ""]], "the base picker closed")
  eq(child.lua_get([[_G.codediff_args]]), vim.NIL)
  eq(child.fn.tabpagenr("$"), 1)
end

T["should offer the other local branch as the base when there is no main or master"] = function()
  E.git(repo, "branch", "-m", "main", "mainline")
  pick_base_on()
  base_picker_reach("^mainline")
  child.type_keys("<CR>")
  E.wait_ready("parser.lua")
  eq(child.lua_get([[_G.codediff_args]]), { "mainline..." })
end

T["should use branch.base and ask nothing when a target is given"] = function()
  E.git(repo, "branch", "-q", "release", "main~1")
  child.lua([[require("fathom.config").setup({ branch = { base = "release", pick_base = true } })]])
  child.lua(CODEDIFF_ARGS_RECORD)
  child.cmd("Fathom branch topic")
  E.wait_ready("parser.lua")
  eq(child.lua_get([[_G.codediff_args]]), { "release..." })
end

T["should keep a branch review's drafts out of the working tree review of another branch"] = function()
  child.cmd("Fathom branch topic")
  E.wait_ready("parser.lua")
  child.type_keys("4G", "\\va")
  E.wait_for(E.IN_POPUP, "the compose float")
  child.type_keys("trimempty hides a leading separator", "<C-s>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "the draft saved")
  E.wait_for(E.BACK_IN_DIFF, "the cursor back in the diff")
  eq(child.lua_get([[require("fathom.drafts").target_current().key]]), "topic...main")
  child.cmd("tabclose") -- pauses: the draft stays in topic's review
  E.wait_for([[require("fathom.review_local").session == nil]], "the review paused")

  E.git(repo, "switch", "-q", "main")
  E.files_write(repo, { ["later_on_main.lua"] = { "-- edited in main's working tree", "return 'main went on'" } })
  child.cmd("Fathom open")
  E.wait_ready("later_on_main.lua")
  eq(child.lua_get([[require("fathom.drafts").target_current().key]]), "main")
  eq(child.lua_get([[require("fathom.drafts").count()]]), 0)

  local repo_slug = child.lua_get([[require("fathom.drafts").target_current().repo]])
  local topic_drafts = child.lua_get([[require("fathom.core.review").review_load_local(...).drafts]], { repo_slug, "topic...main" })
  eq(#topic_drafts, 1)
  eq(topic_drafts[1].body, "trimempty hides a leading separator")
end

return T
