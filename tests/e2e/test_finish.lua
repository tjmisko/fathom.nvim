-- The finish screen on review files, driven by keys: editing the list, and
-- leaving the screen while GitHub is still answering. The session and
-- GitHub's answers are stubs; the review files and Neovim are real.
local E = dofile("tests/e2e/helpers.lua")()
local child, eq, expect_match = E.child, E.eq, E.expect_match

local OPEN = [[require("fathom.ui.finish").open(_G.session)]]
local CLOSED = [[require("fathom.ui.finish")._current() == nil]]

local T = E.suite({
  start = function()
    return E.repo_with_changes({ ["a.lua"] = { "one", "two", "three" } })
  end,
  before = function()
    child.lua([[
      _G.notes, _G.answers, _G.submits, _G.issues = {}, {}, 0, {}
      vim.notify = function(msg) table.insert(_G.notes, msg) end
      local cr = require("fathom.core.review")
      local r = assert(cr.review_new({ repo = "o/r", pr = 7, commit = "abc1234", head = "feature" }))
      r.body = "the body"
      for i, body in ipairs({ "alpha text", "beta text" }) do
        assert(cr.review_draft_add(r, { type = "note", anchor = { path = "f" .. i .. ".lua", side = "RIGHT", line = 1 }, body = body }))
      end
      assert(cr.review_save(r))
      local pr = require("fathom.pr")
      _G.session = { number = 7, title = "T", repo = { slug = "o/r", owner = "o", name = "r" }, worktree = vim.fn.getcwd(),
        head = "feature", pr_oid = "abc1234", state = vim.fn.tempname(), tab = vim.api.nvim_get_current_tabpage() }
      pr.session = _G.session
      pr.close_session = function() pr.session = nil _G.closed = (_G.closed or 0) + 1 end
      require("fathom.agent").quit = function() _G.quit = true end
      local github, git = require("fathom.github"), require("fathom.git")
      git.diff_text = function(_, _, _, _, callback) callback(nil, "") end
      github.submit = function(_, _, callback) _G.submits = _G.submits + 1 table.insert(_G.answers, callback) end
      github.issue_create = function(issue, _, callback) table.insert(_G.issues, issue.title) table.insert(_G.answers, callback) end
    ]])
    child.lua(OPEN)
  end,
})

-- What the review file holds: "body | f1.lua=text | ...", or "none".
local function saved()
  return child.lua_get([[(function()
    local r = require("fathom.core.review").review_load_pr("o/r", 7)
    if not r then return "none" end
    local out = { r.body }
    for _, d in ipairs(r.drafts) do table.insert(out, d.anchor.path .. "=" .. d.body) end
    return table.concat(out, " | ")
  end)()]])
end

local function archived()
  return child.lua_get([[#require("fathom.core.review").review_archive_list("o/r")]])
end

local function notes()
  return child.lua_get([[table.concat(_G.notes, "\n")]])
end

-- Keys one by one, so each edit is read before the next.
local function keys(...)
  for _, key in ipairs({ ... }) do
    child.type_keys(5, key)
  end
end

local BOTH = "the body | f1.lua=alpha text | f2.lua=beta text"

T["should move a comment with its own text on ddp, and undo it step by step"] = function()
  keys("3G", "d", "d", "p")
  eq(saved(), "the body | f2.lua=beta text | f1.lua=alpha text")
  eq(archived(), 0)
  keys("u")
  eq(saved(), "the body | f2.lua=beta text")
  keys("u")
  eq(saved(), BOTH)
end

T["should keep the body when a heading pasted above it is undone"] = function()
  keys("3G", "d", "d", "g", "g", "P", "u")
  eq(saved(), "the body | f2.lua=beta text")
end

T["should show the review again on :e, and lose nothing on :w"] = function()
  keys(":e<CR>", ":w<CR>")
  eq(saved(), BOTH)
  eq(archived(), 0)
  expect_match(child.lua_get(E.FINISH_TEXT), "alpha text", true)
  keys("5G", "A", "!", "<Esc>")
  eq(saved(), "the body | f1.lua=alpha text! | f2.lua=beta text")
end

T["should keep typing out of headings and never run it as commands"] = function()
  keys("5G", "i", "<Up>", "<Up>", "a", "d", "d", "<Esc>")
  eq(#child.lua_get([[require("fathom.core.review").review_load_pr("o/r", 7).drafts]]), 2)
  eq(archived(), 0)
  keys("u")
  eq(saved(), BOTH)
  keys("5G", "c", "c", "<BS>", "<BS>", "<BS>", "a", "d", "d", "<Esc>")
  eq(saved(), "the body | f1.lua=add | f2.lua=beta text")
end

T["should cross a heading with the arrows in insert mode, both ways"] = function()
  keys("5G", "i", "<Up>", "<Up>", "X", "<Esc>")
  expect_match(saved(), "the body\nX", true)
  keys("u", "gg", "i", "<Down>", "<Down>", "Y", "<Esc>")
  expect_match(saved(), "f1.lua=Yalpha text", true)
end

T["should keep the whole text when a comment is backspaced away"] = function()
  keys("5G", "A", unpack(vim.split(string.rep("<BS> ", 10), " ", { trimempty = true })))
  keys("<Esc>", ":q<CR>")
  eq(saved(), BOTH)
end

T["should not archive a comment again when <leader>b is redone"] = function()
  keys("5G", "\\b", "u", "<C-r>")
  eq(archived(), 0)
  expect_match(saved(), "alpha text", true)
  keys("u")
  eq(saved(), BOTH)
end

T["should refuse :q when the review could not be saved, keeping the text on screen"] = function()
  child.lua([[local cr = require("fathom.core.review") _G.save = cr.review_save cr.review_save = function() return nil, "disk full" end]])
  keys("5G", "A", " more", "<Esc>", ":silent! wq<CR>")
  eq(child.lua_get(CLOSED), false)
  child.lua([[require("fathom.core.review").review_save = _G.save]])
  keys(":wq<CR>")
  E.wait_for(CLOSED, "the screen to close")
  eq(saved(), "the body | f1.lua=alpha text more | f2.lua=beta text")
end

T["should save what was typed when insert mode ends with <C-c>, and stay archived after <leader>x"] = function()
  keys("g", "g", "i", "Hi ", "<C-c>")
  expect_match(saved(), "Hi the body", true)
  keys("\\x")
  E.wait_for(CLOSED, "the review to end")
  eq(saved(), "none")
  eq(archived(), 1)
end

T["should keep the review open when <leader>x cannot archive it"] = function()
  child.lua([[require("fathom.core.review").review_archive = function() return nil, "disk full" end]])
  keys("\\x")
  eq(child.lua_get(CLOSED), false)
  eq(child.lua_get("_G.closed == nil"), true)
  eq(saved(), BOTH)
end

T["should run the screen's keys from visual mode without touching the text"] = function()
  keys("g", "g", "V", "G", "\\r")
  eq(child.lua_get([[require("fathom.core.review").review_load_pr("o/r", 7).decision]]), "changes")
  eq({ child.fn.mode(), saved() }, { "n", BOTH })
end

T["should explain a key that is not offered instead of letting it edit"] = function()
  child.fn.setreg('"', "PASTED")
  keys("5G", "\\p")
  expect_match(notes(), "Not opened from an agent's prompt", true)
  eq(saved(), BOTH)
end

T["should not open another buffer in the box"] = function()
  child.lua([[pcall(vim.cmd, "edit a.lua")]])
  eq(child.bo.filetype, "fathom_finish")
end

-- Another writer of the same review file (the diff, another Neovim).
local function add_elsewhere(body)
  child.lua([[
    local cr = require("fathom.core.review")
    local r = cr.review_load_pr("o/r", 7)
    assert(cr.review_draft_add(r, { type = "note", anchor = { path = "f3.lua", side = "RIGHT", line = 1 }, body = ... }))
    assert(cr.review_save(r))
  ]], { body })
end

T["should keep a comment written elsewhere while the screen is open, and show it"] = function()
  add_elsewhere("gamma")
  keys("5G", "A", "!", "<Esc>")
  eq(saved(), "the body | f1.lua=alpha text! | f2.lua=beta text | f3.lua=gamma")
  expect_match(child.lua_get(E.FINISH_TEXT), "gamma", true)
  keys("G", "k", "A", "?", "<Esc>")
  expect_match(saved(), "f3.lua=gamma?", true)
end

T["should show a comment added in the diff on coming back to the screen"] = function()
  keys("<C-w>w")
  add_elsewhere("gamma")
  child.lua(OPEN)
  expect_match(child.lua_get(E.FINISH_TEXT), "gamma", true)
end

T["should keep a comment written while an issue is made with the screen closed"] = function()
  keys("5G", "\\i")
  E.wait_for("#_G.answers == 1", "the issue request")
  keys(":q<CR>")
  add_elsewhere("gamma")
  child.lua([[_G.answers[1](nil, { number = 55, url = "u" })]])
  eq(saved(), "the body | f2.lua=beta text | f3.lua=gamma")
end

T["leaving"] = MiniTest.new_set()

T["leaving"]["should come back to the running send, and send once"] = function()
  keys("\\<CR>", ":q<CR>")
  child.lua(OPEN)
  keys("\\<CR>")
  eq(child.lua_get("_G.submits"), 1)
  expect_match(child.lua_get(E.FINISH_TEXT), "comment on GitHub…", true)
  eq(child.bo.modifiable, false)
  child.lua([[_G.answers[1](nil, { review_id = "R" })]])
  E.wait_for("_G.closed == 1", "the review to end")
  eq({ saved(), archived() }, { "none", 1 })
end

T["leaving"]["should say so when a send fails after the screen was closed"] = function()
  keys("\\<CR>", ":q<CR>")
  child.lua([[_G.answers[1]("GitHub is down")]])
  expect_match(notes(), "Could not comment on GitHub (#7): GitHub is down", true)
  eq(saved(), BOTH)
end

T["leaving"]["should not end another review when a send lands late"] = function()
  keys("\\<CR>", ":q<CR>")
  child.lua([[require("fathom.pr").session = { number = 8 }]])
  child.lua([[_G.answers[1](nil, { review_id = "R" })]])
  E.wait_for([[table.concat(_G.notes):find("Commented on GitHub", 1, true) ~= nil]], "the message")
  eq(child.lua_get([[require("fathom.pr").session.number]]), 8)
  eq(child.lua_get("_G.closed == nil"), true)
end

T["leaving"]["should neither quit Neovim nor end the review under someone typing"] = function()
  child.lua([[require("fathom.ui.finish")._current().state.prompt_written = true]])
  keys("\\<CR>", ":q<CR>", ":edit a.lua<CR>", "i", "half ")
  child.lua([[_G.answers[1](nil, { review_id = "R" })]])
  vim.uv.sleep(900)
  eq(child.lua_get("_G.closed == nil"), true)
  keys("typed", "<Esc>")
  E.wait_for("_G.closed == 1", "the review to end once idle")
  eq(child.lua_get("_G.quit == nil"), true)
  expect_match(notes(), "Quit Neovim (:qa)", true)
  eq(vim.fn.readfile(child.fn.getcwd() .. "/a.lua")[1], "one")
end

T["leaving"]["should take the issue's comment out once the screen is closed or open again"] = function()
  keys("5G", "\\i")
  E.wait_for("#_G.answers == 1", "the issue request")
  keys(":q<CR>")
  child.lua(OPEN)
  expect_match(child.lua_get(E.FINISH_TEXT), "creating issue", true)
  keys("G", "k", "A", " edited", "<Esc>")
  child.lua([[_G.answers[1](nil, { number = 55, url = "u" })]])
  eq(saved(), "the body | f2.lua=beta text edited")
  expect_match(notes(), "Created issue #55", true)
end

T["leaving"]["should not put typing into the next comment when an issue lands"] = function()
  keys("5G", "\\i")
  E.wait_for("#_G.answers == 1", "the issue request")
  keys("5G", "A", "x")
  child.lua([[_G.answers[1](nil, { number = 55, url = "u" })]])
  keys("d", "d", "y", "<Esc>")
  eq(saved(), "the body | f2.lua=beta text")
  -- Gone for good: neither u nor a yanked heading brings it back.
  keys("u")
  eq(saved(), "the body | f2.lua=beta text")
end

T["leaving"]["should not submit while another Neovim is submitting the same review"] = function()
  child.lua([[
    local path = require("fathom.core.review").review_path(_G.session and require("fathom.ui.finish")._current().state.review)
    _G.release = assert(require("fathom.core.storage").claim_take(path))
  ]])
  keys("\\<CR>")
  E.wait_for([[require("fathom.ui.finish")._current().state.failed ~= nil]], "the refusal")
  eq(child.lua_get("_G.submits"), 0)
  expect_match(child.lua_get(E.FINISH_TEXT), "another Neovim has it", true)
  child.lua("_G.release()")
  keys("\\<CR>")
  E.wait_for("_G.submits == 1", "the submit")
end

return T
