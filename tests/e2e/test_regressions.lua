-- Regression cases for reported bugs. Each drives a real :Fathom session in a
-- child Neovim (see tests/e2e/child_init.lua) and asserts the fixed behavior.
local H = dofile("tests/helpers.lua")
local eq, neq, expect_match, expect_no_match = H.eq, H.neq, H.expect_match, H.expect_no_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)
local wait_for, READY, IN_POPUP = E.wait_for, E.READY, E.IN_POPUP

local sandbox = E.sandbox()


-- Two changed files, one of them markdown (issue #30).
local function make_repo()
  local dir = E.tempdir()
  vim.fn.writefile({ "# Title", "", "Some text." }, dir .. "/README.md")
  vim.fn.writefile({ "local M = {}", "", "function M.a()", "  return 1", "end", "", "return M" }, dir .. "/api.lua")
  E.git(dir, "init", "-q", "--initial-branch=main")
  E.git(dir, "add", ".")
  E.git(dir, "commit", "-q", "-m", "init")
  vim.fn.writefile({ "# Title", "", "Some text.", "", "More text." }, dir .. "/README.md")
  vim.fn.writefile({ "local M = {}", "", "function M.a()", "  if true then", "    return 2", "  end", "end", "", "return M" }, dir .. "/api.lua")
  return dir
end



local function open_review()
  child.cmd("Fathom open")
  wait_for(READY, "review ready", 15000)
end


-- Fathom's buffer-local normal-mode mappings present in the current buffer.
local REVIEW_MAPS = [[(function()
  local out = {}
  for _, key in ipairs({ "\\va", "\\vq", "\\vl", "\\vd", "\\ve", "\\vy", "]n" }) do
    local m = vim.fn.maparg(key, "n", false, true)
    if m.buffer == 1 and m.desc and (m.desc:find("omment") or m.desc == "Close" or m.desc:find("clipboard")) then
      out[#out + 1] = key
    end
  end
  return table.concat(out, ",")
end)()]]

-- The explorer window: the non-floating window that shows neither diff buffer.
local EXPLORER_WIN = [[(function()
  local lifecycle = require("codediff.ui.lifecycle")
  local tab = vim.api.nvim_get_current_tabpage()
  local orig_buf, mod_buf = lifecycle.get_buffers(tab)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if buf ~= orig_buf and buf ~= mod_buf and vim.api.nvim_win_get_config(win).relative == "" then
      return win
    end
  end
end)()]]

local repo

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      repo = make_repo()
      E.restart(repo)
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

T["#31 explorer buffer keeps codediff's own keymaps"] = function()
  open_review()
  local explorer_win = child.lua_get(EXPLORER_WIN)
  neq(explorer_win, vim.NIL)
  child.api.nvim_set_current_win(explorer_win)
  vim.uv.sleep(300) -- let BufEnter handlers run
  eq(child.lua_get(REVIEW_MAPS), "")
  -- and the diff pane still has them
  child.lua([[vim.api.nvim_set_current_win((select(2, require("codediff.ui.lifecycle").get_windows(vim.api.nvim_get_current_tabpage()))))]])
  neq(child.lua_get(REVIEW_MAPS), "")
end

T["#31 switching files does not refocus the modified pane"] = function()
  open_review()
  child.lua([[
    local hooks = require("fathom.hooks")
    _G.FOCUS_CALLS = 0
    local orig = hooks._focus_modified_pane
    hooks._focus_modified_pane = function(...)
      _G.FOCUS_CALLS = _G.FOCUS_CALLS + 1
      return orig(...)
    end
  ]])
  child.type_keys("]F")
  wait_for([[(require("fathom.hooks").get_cursor_position()) == "api.lua"]], "file switched", 10000)
  vim.uv.sleep(600) -- longer than review's deferred refocus (100ms + 150ms)
  eq(child.lua_get([[_G.FOCUS_CALLS]]), 0)
  -- keymaps survived the switch on the new modified buffer
  wait_for(READY, "keymaps on new file")
end

T["#30 comment popup keeps its own keymaps"] = function()
  open_review()
  child.type_keys("3G", "\\va")
  wait_for(IN_POPUP, "popup")
  eq(child.lua_get(REVIEW_MAPS), "")
  child.type_keys("<Tab>", "still works", "<C-s>")
  wait_for([[require("fathom.drafts").count() == 1]], "comment stored")
  eq(child.lua_get([[require("fathom.drafts").review_current().drafts[1].type]]), "suggestion")
end

T["#30 review does not fire FileType on the diff buffers it highlights"] = function()
  child.lua([[
    _G.FT_FIRES = {}
    vim.api.nvim_create_autocmd("FileType", {
      callback = function(ev) _G.FT_FIRES[ev.buf] = (_G.FT_FIRES[ev.buf] or 0) + 1 end,
    })
  ]])
  open_review()
  vim.uv.sleep(300)
  -- The original side is codediff's virtual buffer: only review touches it.
  local orig_fires = child.lua_get([[_G.FT_FIRES[(require("codediff.ui.lifecycle").get_buffers(vim.api.nvim_get_current_tabpage()))] or 0]])
  eq(orig_fires, 0)
  -- highlighting still comes from treesitter
  eq(child.lua_get([[vim.treesitter.highlighter.active[(require("codediff.ui.lifecycle").get_buffers(vim.api.nvim_get_current_tabpage()))] ~= nil]]), true)
end

T["#38 should keep the working-tree buffer editable when reviewing and after the review closes"] = function()
  open_review()
  local mod_buf = child.lua_get([[select(2, require("codediff.ui.lifecycle").get_buffers(vim.api.nvim_get_current_tabpage()))]])
  -- Review buffers are always editable: fixing a line while reading is part of reviewing.
  eq(child.api.nvim_get_option_value("modifiable", { buf = mod_buf }), true)
  eq(child.api.nvim_get_option_value("readonly", { buf = mod_buf }), false)
  child.type_keys("\\vq") -- the finish screen; x ends the review
  wait_for([[vim.bo.filetype == "fathom_finish"]], "the finish screen")
  child.type_keys("x")
  wait_for([[vim.fn.tabpagenr("$") == 1]], "review closed")
  if child.api.nvim_buf_is_valid(mod_buf) then
    eq(child.api.nvim_get_option_value("modifiable", { buf = mod_buf }), true)
    eq(child.api.nvim_get_option_value("readonly", { buf = mod_buf }), false)
  end
  -- what a user does next: open the file normally and expect to edit it
  child.cmd("edit " .. vim.fn.fnameescape(repo .. "/api.lua"))
  eq(child.lua_get([[vim.bo.modifiable]]), true)
  eq(child.lua_get([[vim.bo.readonly]]), false)
end

T["should focus the modified pane and map its keys when git shows the first file late"] = function()
  -- Under load, git answers after fathom's first focus. codediff then puts the
  -- cursor back in the file panel, where it was when the file began loading,
  -- and registers the file's buffers after fathom set up the placeholders.
  local bin = E.tempdir()
  vim.fn.writefile({
    "#!/bin/sh",
    'if [ "$1" = show ]; then sleep 0.8; fi',
    'exec "' .. vim.fn.exepath("git") .. '" "$@"',
  }, bin .. "/git")
  vim.fn.setfperm(bin .. "/git", "rwxr-xr-x")
  local path = vim.env.PATH
  vim.env.PATH = bin .. ":" .. path
  local ok, err = pcall(E.restart, repo)
  vim.env.PATH = path
  if not ok then
    error(err)
  end
  open_review()
  eq(child.lua_get([[vim.api.nvim_get_current_win() == select(2, require("codediff.ui.lifecycle").get_windows(vim.api.nvim_get_current_tabpage()))]]), true)
  eq(child.lua_get([[vim.bo[select(2, require("codediff.ui.lifecycle").get_buffers(vim.api.nvim_get_current_tabpage()))].modifiable]]), true)
  eq(child.lua_get([[vim.fn.maparg("]n", "n", false, true).buffer]]), 1)
  vim.fn.delete(bin, "rf")
end

T["should show no key hints in the popup titles when a submit key is configured"] = function()
  child.lua([[require("fathom.config").setup({ keymaps = { popup_submit = "<C-CR>" } })]])
  open_review()
  child.type_keys("3G", "\\va")
  wait_for(IN_POPUP, "popup")
  local screen = table.concat(vim.tbl_map(function(line) return table.concat(line) end, child.get_screenshot().text), "\n")
  expect_match(screen, " Comment ", true)
  expect_no_match(screen, "submit", true)
  expect_no_match(screen, "TAB", true)
end

-- Review mappings on a buffer, by lhs, whether or not it is current.
local function has_review_map(buf_expr, lhs)
  return child.lua_get(string.format([[(function()
    local buf = %s
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
      if m.lhs == %q then return true end
    end
    return false
  end)()]], buf_expr, lhs))
end

local MOD_BUF = [[select(2, require("codediff.ui.lifecycle").get_buffers(vim.api.nvim_get_current_tabpage()))]]
local ORIG_BUF = [[(require("codediff.ui.lifecycle").get_buffers(vim.api.nvim_get_current_tabpage()))]]

T["should keep keymaps on a new file when codediff takes longer than review's file-select hook"] = function()
  open_review()
  -- codediff shows the new file only after git answers; make that slow.
  child.lua([[
    local view = require("codediff.ui.view")
    local show = view.show
    view.show = function(...)
      local args = { ... }
      vim.defer_fn(function() show(unpack(args)) end, 400)
    end
  ]])
  child.type_keys("]F")
  E.wait_ready("api.lua")
  eq(has_review_map(MOD_BUF, "\\va"), true)
  eq(has_review_map(ORIG_BUF, "\\va"), true)
  -- and again from the new file
  child.type_keys("[F")
  E.wait_ready("README.md")
  eq(has_review_map(MOD_BUF, "\\va"), true)
end

T["should keep keymaps when switching files from the file panel"] = function()
  open_review()
  child.api.nvim_set_current_win(child.lua_get(EXPLORER_WIN))
  vim.uv.sleep(300)
  child.type_keys("]F")
  wait_for([[(function()
    local lifecycle = require("codediff.ui.lifecycle")
    local tab = vim.api.nvim_get_current_tabpage()
    local _, mod = lifecycle.get_paths(tab)
    mod = type(mod) == "table" and mod.absolute or mod
    return mod ~= nil and mod:match("api%.lua$") ~= nil
  end)()]], "file switched from the panel", 10000)
  wait_for(string.format([[(function()
    local buf = %s
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
      if m.lhs == "\\va" then return true end
    end
    return false
  end)()]], MOD_BUF), "keymaps on the new file", 5000)
  -- focus stayed in the panel, and its cursor was not moved by the hunk jump
  eq(child.api.nvim_get_current_win(), child.lua_get(EXPLORER_WIN))
end

T["should keep keymaps when another tab closes"] = function()
  open_review()
  local review_tab = child.api.nvim_get_current_tabpage()
  child.cmd("tabnew")
  child.api.nvim_set_current_tabpage(review_tab)
  vim.uv.sleep(300) -- TabEnter's deferred setup has run
  child.cmd("tabclose " .. child.fn.tabpagenr("$")) -- close the other tab from the review tab
  vim.uv.sleep(300)
  eq(has_review_map(MOD_BUF, "\\va"), true)
  -- the BufEnter autocmd survived too: a file switch still gets keymaps
  child.type_keys("]F")
  E.wait_ready("api.lua")
end

return T
