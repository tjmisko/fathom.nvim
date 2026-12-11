-- A local review end to end on the core: drafts on the working tree in the
-- review file, edit, delete into the archive, :Fathom restore, and finishing
-- on the finish screen (GitHub hidden) to the clipboard and to a detected
-- agent prompt. Also ui.virtual_text, :wqa, x, and a commit range.
local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = H.eq, H.expect_match, H.expect_no_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local sandbox = E.sandbox()

local BASE = { "local M = {}", "", "function M.a()", "  return 1", "end", "", "return M" }
local NEW = { "local M = {}", "", "function M.a()", "  if true then", "    return 2", "  end", "end", "", "return M" }

local repo

local function make_repo()
  local dir = E.tempdir()
  vim.fn.writefile(BASE, dir .. "/api.lua")
  E.git(dir, "init", "-q", "--initial-branch=main")
  E.git(dir, "add", ".")
  E.git(dir, "commit", "-q", "-m", "init")
  vim.fn.writefile(NEW, dir .. "/api.lua")
  return dir
end

local STUBS = [[
  _G.answers, _G.notes = {}, {}
  vim.ui.select = function(items, opts, cb)
    local want = table.remove(_G.answers, 1)
    for _, item in ipairs(items) do
      local label = type(item) == "table" and item.label or item
      if type(want) == "string" and type(label) == "string" and label:find(want, 1, true) == 1 then
        return cb(item)
      end
    end
    cb(nil)
  end
  local notify = vim.notify
  vim.notify = function(msg, ...) table.insert(_G.notes, msg) end
  _G.quit_called = false
  require("fathom.agent").quit = function() _G.quit_called = true end
]]

local function notes()
  return table.concat(child.lua_get("_G.notes"), "\n")
end

local function answers(...)
  child.lua("_G.answers = { ... }", { ... })
end

local ON_FINISH = [[vim.bo.filetype == "fathom_finish"]]
local IN_LOCAL = [[require("fathom.review_local").session ~= nil]]
local NO_LOCAL = [[require("fathom.review_local").session == nil]]

local function finish_text()
  return child.lua_get([[(function()
    local screen = require("fathom.ui.finish")._current()
    if not screen then return "" end
    local lines = vim.api.nvim_buf_get_lines(screen.frame.header_buf, 0, -1, false)
    vim.list_extend(lines, vim.api.nvim_buf_get_lines(screen.frame.list_buf, 0, -1, false))
    return table.concat(lines, "\n")
  end)()]])
end

local function open_review(cmd)
  child.cmd(cmd or "Fathom open")
  E.wait_for(IN_LOCAL, "the local review session", 15000)
  E.wait_ready("api.lua")
end

local function add_comment(line, text)
  local before = child.lua_get([[require("fathom.drafts").count()]])
  child.type_keys(line .. "G", "\\va")
  E.wait_for(E.IN_POPUP, "comment popup")
  child.type_keys(text, "<C-s>")
  E.wait_for(string.format([[require("fathom.drafts").count() == %d]], before + 1), "the draft saved")
  E.wait_for(E.BACK_IN_DIFF, "focus back in diff")
end

local SIGN_ROWS = [[(function()
  local _, mod = require("fathom.hooks").get_buffers()
  local out = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(mod, require("fathom.ui.signs").namespace, 0, -1, { details = true })) do
    if mark[4].sign_text then table.insert(out, mark[2]) end
  end
  table.sort(out)
  return out
end)()]]

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      vim.fn.delete(sandbox .. "/data", "rf")
      repo = make_repo()
      E.restart(repo)
      child.lua(STUBS)
    end,
    post_case = function()
      if repo then
        vim.fn.delete(repo, "rf")
      end
    end,
    post_once = function()
      child.stop()
      vim.fn.delete(sandbox, "rf")
    end,
  },
})

T["should keep drafts in the local review file, edit, delete to the archive, restore, and finish to the clipboard"] = function()
  open_review()
  add_comment(4, "first words")
  -- In the core review file of the working tree of main, signs on the pane.
  local target = child.lua_get([[require("fathom.drafts").target_current()]])
  eq({ target.kind, target.key, target.commit }, { "local", "main", "WORKTREE" })
  local file = child.lua_get([[require("fathom.core.storage").review_local_path(...)]], { target.repo, "main" })
  eq(vim.fn.filereadable(file), 1)
  expect_match(table.concat(vim.fn.readfile(file), "\n"), "first words", true)
  E.wait_for("vim.deep_equal(" .. SIGN_ROWS .. ", { 3 })", "the draft's sign")

  -- <leader>ve edits it in the popup.
  child.type_keys("4G", "\\ve")
  E.wait_for(E.IN_POPUP, "edit popup")
  child.type_keys("<Esc>", "ggdG", "i", "better words", "<C-s>")
  E.wait_for("(" .. E.DRAFTS .. "[1] or {}).body == 'better words'", "the draft edited")
  E.wait_for(E.BACK_IN_DIFF, "focus back in diff")

  -- <leader>vd deletes it into the archive; :Fathom restore brings it back.
  answers("Yes")
  child.type_keys("4G", "\\vd")
  E.wait_for([[require("fathom.drafts").count() == 0]], "the draft deleted")
  E.wait_for("vim.deep_equal(" .. SIGN_ROWS .. ", {})", "the sign gone")
  expect_match(notes(), "Comment deleted; :Fathom restore brings it back", true)
  answers("issue api.lua:4 - better words (deleted ")
  child.cmd("Fathom restore")
  E.wait_for([[require("fathom.drafts").count() == 1]], "the draft restored")
  expect_match(notes(), "Restored issue api.lua:4 - better words", true)
  E.wait_for("vim.deep_equal(" .. SIGN_ROWS .. ", { 3 })", "the sign back")

  -- <leader>vq: the finish screen, GitHub hidden, the clipboard on; Enter copies and ends.
  child.type_keys("\\vq")
  E.wait_for(ON_FINISH, "the finish screen")
  local text = finish_text()
  expect_match(text, "Local review working tree of main", true)
  expect_match(text, "working tree ← main", true)
  expect_match(text, "y ● Clipboard", true)
  expect_no_match(text, "GitHub", true)
  expect_no_match(text, "Agent prompt", true)
  expect_match(text, "Copy to the clipboard", true)
  child.type_keys("<CR>")
  E.wait_for(NO_LOCAL, "the review to end")
  E.wait_for([[vim.fn.tabpagenr("$") == 1]], "the review tab closed")
  expect_match(child.fn.getreg("+"), "1%. %*%*%[ISSUE%]%*%* `api%.lua:4` %- better words")
  eq(vim.fn.filereadable(file), 0)
  eq(child.lua_get("_G.quit_called"), false)
end

T["should send to a detected agent prompt and quit when opened from it"] = function()
  local prompt_dir = E.tempdir() .. "/pi-editor-1"
  vim.fn.mkdir(prompt_dir, "p")
  local prompt = prompt_dir .. "/prompt.md"
  vim.fn.writefile({ "fix the thing", "" }, prompt)
  child.cmd("edit " .. prompt)
  open_review()
  add_comment(5, "return 2 is wrong")
  child.type_keys("\\vq")
  E.wait_for(ON_FINISH, "the finish screen")
  local text = finish_text()
  expect_match(text, "p ● Agent prompt", true)
  expect_match(text, "y ○ Clipboard", true)
  expect_match(text, "Send to pi", true)
  child.type_keys("<CR>")
  E.wait_for("_G.quit_called", "the quit after sending")
  local written = table.concat(vim.fn.readfile(prompt), "\n")
  expect_match(written, "^fix the thing\n\n")
  expect_match(written, "`api%.lua:5` %- return 2 is wrong")
  vim.fn.delete(vim.fs.dirname(prompt_dir), "rf")
end

T["should pause on q in the finish screen and resume the drafts on the next open"] = function()
  open_review()
  add_comment(4, "keep me")
  child.type_keys("\\vq")
  E.wait_for(ON_FINISH, "the finish screen")
  child.type_keys("q")
  E.wait_for(NO_LOCAL, "the pause")
  expect_match(notes(), "Paused the local review; drafts kept", true)
  open_review()
  eq(child.lua_get(E.DRAFTS .. "[1].body"), "keep me")
  E.wait_for("vim.deep_equal(" .. SIGN_ROWS .. ", { 3 })", "the draft's sign again")
end

T["should open the finish screen on :wqa in a local review"] = function()
  open_review()
  child.type_keys(":wqa<CR>")
  E.wait_for(ON_FINISH, "the finish screen")
  eq(child.lua_get(IN_LOCAL), true)
end

T["should archive the drafts and the reviewed marks with x"] = function()
  open_review()
  add_comment(4, "gone soon")
  child.type_keys("\\vr") -- mark api.lua reviewed
  E.wait_for([[require("fathom.reviewed").count() == 1]], "the reviewed mark")
  child.type_keys("\\vq")
  E.wait_for(ON_FINISH, "the finish screen")
  child.type_keys("x")
  E.wait_for(NO_LOCAL, "the review to end")
  expect_match(notes(), "Archived 1 draft of the local review", true)
  eq(child.lua_get([[require("fathom.reviewed").count()]]), 0)
  eq(child.lua_get([[require("fathom.drafts").count()]]), 0)
end

T["should show drafts as virtual lines with ui.virtual_text in a local review"] = function()
  child.lua([[require("fathom.config").config.ui.virtual_text = true]])
  open_review()
  add_comment(4, "seen under the line")
  local VIRT = [[(function()
    local _, mod = require("fathom.hooks").get_buffers()
    local out = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(mod, require("fathom.ui.signs").namespace, 0, -1, { details = true })) do
      for _, line in ipairs(mark[4].virt_lines or {}) do
        table.insert(out, table.concat(vim.tbl_map(function(chunk) return chunk[1] end, line)))
      end
    end
    return table.concat(out, "\n")
  end)()]]
  E.wait_for(VIRT .. ":find('seen under the line', 1, true) ~= nil", "the draft's virtual lines")
  expect_match(child.lua_get(VIRT), "@you", true)
  expect_no_match(child.lua_get(VIRT), "sent with the review", true)
  -- The old pane is padded to stay aligned.
  local padded = child.lua_get([[(function()
    local orig = require("fathom.hooks").get_buffers()
    return #vim.api.nvim_buf_get_extmarks(orig, require("fathom.ui.signs").namespace_padding, 0, -1, {})
  end)()]])
  eq(padded, 1)
end

T["should keep a commit range's drafts on its new commit, apart from the working tree's"] = function()
  E.git(repo, "commit", "-q", "-am", "second")
  open_review("Fathom commits HEAD^ HEAD")
  add_comment(4, "on the commit")
  local target = child.lua_get([[require("fathom.drafts").target_current()]])
  local head = vim.trim(E.git(repo, "rev-parse", "HEAD"))
  eq(target.commit, head)
  expect_match(target.key, "%.%." .. head .. "$")
  eq(child.lua_get(E.DRAFTS .. "[1].anchor.commit"), head)
  child.type_keys("\\vq")
  E.wait_for(ON_FINISH, "the finish screen")
  expect_match(finish_text(), head:sub(1, 7) .. " ← ", true)
  child.type_keys("q")
  E.wait_for(NO_LOCAL, "the pause")
  -- The working tree's review of main has none of them.
  child.lua([[require("fathom.review_local").target_cache_clear()]])
  eq(child.lua_get([[require("fathom.drafts").count()]]), 0)
end

T["should close the review tab and keep the drafts when codediff's q is pressed in the diff"] = function()
  open_review()
  add_comment(4, "keep me")
  -- q in the diff is codediff's quit, not Vim's macro recording (README).
  eq(child.lua_get([[vim.fn.maparg("q", "n", false, true).desc]]), "Close codediff tab")
  eq(child.lua_get([[vim.fn.maparg("t", "n", false, true).desc]]), "Toggle diff layout")
  child.type_keys("q")
  E.wait_for(NO_LOCAL, "the review to end")
  E.wait_for([[vim.fn.tabpagenr("$") == 1]], "the review tab closed")
  eq(child.fn.reg_recording(), "")
  open_review()
  eq(child.lua_get(E.DRAFTS .. "[1].body"), "keep me")
end

return T
