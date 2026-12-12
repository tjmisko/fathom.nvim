-- Bugs that were fixed, each kept fixed by driving a real review in a child
-- Neovim: whose keys are where, focus, highlighting without FileType,
-- editable buffers, and keys surviving slow git, slow codediff and tab
-- changes.
local helpers = dofile("tests/helpers.lua")
local eq, neq, expect_match, expect_no_match = helpers.eq, helpers.neq, helpers.expect_match, helpers.expect_no_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

-- The panel lists CHANGELOG.md first (capitals sort first), so a review
-- opens on it: a markdown file, as the FileType case needs.
local FILE_FIRST, FILE_SECOND = "CHANGELOG.md", "main.lua"

---@type string the case's repository: both files edited
local repo

---Some of fathom's review keys, the ones a review buffer carries by
---default, mapped buffer-locally by fathom on the current buffer, as
---"key,key".
local REVIEW_KEYS_HERE = [[(function()
  local found = {}
  for _, lhs in ipairs({ "\\va", "\\ve", "\\vd", "\\vl", "\\vy", "\\vq", "]n" }) do
    local mapping = vim.fn.maparg(lhs, "n", false, true)
    local is_fathom = mapping.buffer == 1 and type(mapping.desc) == "string" and vim.startswith(mapping.desc, "fathom: ")
    if is_fathom then table.insert(found, lhs) end
  end
  return table.concat(found, ",")
end)()]]

---The file panel's window, as fathom finds it.
local PANEL_WIN = [[require("fathom.diff_tab").explorer(vim.api.nvim_get_current_tabpage()).winid]]

local BUF_OLD = [[(require("codediff.ui.lifecycle").get_buffers(vim.api.nvim_get_current_tabpage()))]]
local BUF_NEW = [[select(2, require("codediff.ui.lifecycle").get_buffers(vim.api.nvim_get_current_tabpage()))]]
local WIN_NEW = [[select(2, require("codediff.ui.lifecycle").get_windows(vim.api.nvim_get_current_tabpage()))]]

---Whether buffer `buf_expression` has a Normal mode mapping for `lhs` of
---its own, current or not.
---@param buf_expression string
---@param lhs string
---@return string expression
local function buffer_maps(buf_expression, lhs)
  return string.format([[(function()
    for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(%s, "n")) do
      if mapping.lhs == %q then return true end
    end
    return false
  end)()]], buf_expression, lhs)
end

local function review_open()
  child.cmd("Fathom open")
  E.wait_ready(FILE_FIRST)
end

local T = E.suite({
  start = function()
    repo = E.repo_with_changes({
      [FILE_FIRST] = { "# Changes", "", "- first release" },
      [FILE_SECOND] = { "local main = {}", "", "function main.run()", "  return 0", "end", "", "return main" },
    }, {
      [FILE_FIRST] = { "# Changes", "", "- first release", "- exit codes from main.run" },
      [FILE_SECOND] = { "local main = {}", "", "function main.run(args)", "  if #args == 0 then", "    return 1", "  end", "  return 0", "end", "", "return main" },
    })
    return repo
  end,
})

T["should leave the file panel to codediff's keys and keep fathom's on the diff pane when the review is open"] = function()
  review_open()
  local win_panel = child.lua_get(PANEL_WIN)
  neq(win_panel, vim.NIL)
  child.api.nvim_set_current_win(win_panel)
  vim.uv.sleep(300) -- BufEnter handlers
  eq(child.lua_get(REVIEW_KEYS_HERE), "")
  child.lua("vim.api.nvim_set_current_win(" .. WIN_NEW .. ")")
  neq(child.lua_get(REVIEW_KEYS_HERE), "")
end

T["should not take the cursor back to the modified pane when another file is opened"] = function()
  review_open()
  child.lua([[
    local diff_tab = require("fathom.diff_tab")
    local focus = diff_tab.pane_modified_focus
    _G.focus_calls = 0
    diff_tab.pane_modified_focus = function(...)
      _G.focus_calls = _G.focus_calls + 1
      return focus(...)
    end
  ]])
  child.type_keys("]F")
  E.wait_for(string.format([[require("fathom.diff_tab").cursor_position() == %q]], FILE_SECOND), "the second file", 10000)
  -- Longer than any deferred focus after a file switch.
  vim.uv.sleep(600)
  eq(child.lua_get([[_G.focus_calls]]), 0)
  E.wait_for(E.READY, "the keys on the second file")
end

T["should keep the review keys out of the compose float and let Tab change the type when the float is open"] = function()
  review_open()
  child.type_keys("4G", "\\va")
  E.wait_for(E.IN_POPUP, "the compose float")
  eq(child.lua_get(REVIEW_KEYS_HERE), "")
  child.type_keys("<Tab>", "say which flag", "<C-s>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "the draft saved")
  eq(child.lua_get(E.DRAFTS .. "[1].type"), "suggestion")
end

T["should highlight the old side with treesitter and fire no FileType on it when the review opens"] = function()
  child.lua([[
    _G.filetype_events = {}
    vim.api.nvim_create_autocmd("FileType", {
      callback = function(event)
        _G.filetype_events[event.buf] = (_G.filetype_events[event.buf] or 0) + 1
      end,
    })
  ]])
  review_open()
  vim.uv.sleep(300)
  -- The old side is codediff's own buffer; nothing but fathom would set it up.
  eq(child.lua_get("_G.filetype_events[" .. BUF_OLD .. "] or 0"), 0)
  eq(child.lua_get("vim.treesitter.highlighter.active[" .. BUF_OLD .. "] ~= nil"), true)
end

T["should keep the working tree's buffer editable during the review and after it ends"] = function()
  review_open()
  local buf_new = child.lua_get(BUF_NEW)
  eq(child.lua_get(string.format("{ vim.bo[%d].modifiable, vim.bo[%d].readonly }", buf_new, buf_new)), { true, false })
  child.type_keys("\\vq")
  E.wait_for([[vim.bo.filetype == "fathom_finish"]], "the finish screen")
  child.type_keys("x")
  E.wait_for([[vim.fn.tabpagenr("$") == 1]], "the review ended")
  if child.api.nvim_buf_is_valid(buf_new) then
    eq(child.lua_get(string.format("{ vim.bo[%d].modifiable, vim.bo[%d].readonly }", buf_new, buf_new)), { true, false })
  end
  -- Opening the file the usual way afterwards gives an editable buffer.
  child.cmd("edit " .. vim.fn.fnameescape(repo .. "/" .. FILE_SECOND))
  eq(child.lua_get([[{ vim.bo.modifiable, vim.bo.readonly }]]), { true, false })
end

T["should end on the modified pane with the keys mapped when git shows the first file late"] = function()
  -- A git that answers `git show` slowly, as under load: codediff then
  -- returns the cursor to the panel after fathom's first focus, and
  -- registers the file's buffers late.
  local dir_bin = E.tempdir()
  vim.fn.writefile({
    "#!/bin/sh",
    'case "$1" in show) sleep 0.8 ;; esac',
    'exec "' .. vim.fn.exepath("git") .. '" "$@"',
  }, dir_bin .. "/git")
  vim.fn.setfperm(dir_bin .. "/git", "rwxr-xr-x")
  local path_before = vim.env.PATH
  vim.env.PATH = dir_bin .. ":" .. path_before
  local restarted, restart_error = pcall(E.restart, repo)
  vim.env.PATH = path_before
  assert(restarted, restart_error)

  review_open()
  eq(child.lua_get("vim.api.nvim_get_current_win() == " .. WIN_NEW), true)
  eq(child.lua_get("vim.bo[" .. BUF_NEW .. "].modifiable"), true)
  eq(child.lua_get([[vim.fn.maparg("]n", "n", false, true).buffer]]), 1)
  vim.fn.delete(dir_bin, "rf")
end

T["should put no key hints in the compose float's titles when the submit key is changed"] = function()
  child.lua([[require("fathom.config").setup({ keymaps = { popup_submit = "<C-CR>" } })]])
  review_open()
  child.type_keys("4G", "\\va")
  E.wait_for(E.IN_POPUP, "the compose float")
  local rows = vim.tbl_map(function(cells)
    return table.concat(cells)
  end, child.get_screenshot().text)
  local screen = table.concat(rows, "\n")
  expect_match(screen, " Comment ", true)
  expect_no_match(screen, "submit", true)
  expect_no_match(screen, "TAB", true)
end

T["should map the review keys on both panes of a new file when codediff draws it after fathom's file hook"] = function()
  review_open()
  -- codediff draws a file once git answers; hold every draw back.
  child.lua([[
    local view = require("codediff.ui.view")
    local show = view.show
    view.show = function(...)
      local arguments = { ... }
      vim.defer_fn(function() show(unpack(arguments)) end, 400)
    end
  ]])
  child.type_keys("]F")
  E.wait_ready(FILE_SECOND)
  eq(child.lua_get(buffer_maps(BUF_NEW, "\\va")), true)
  eq(child.lua_get(buffer_maps(BUF_OLD, "\\va")), true)
  child.type_keys("[F")
  E.wait_ready(FILE_FIRST)
  eq(child.lua_get(buffer_maps(BUF_NEW, "\\va")), true)
end

T["should map the review keys on the new file and leave the cursor in the panel when the file is changed from the panel"] = function()
  review_open()
  local win_panel = child.lua_get(PANEL_WIN)
  child.api.nvim_set_current_win(win_panel)
  vim.uv.sleep(300)
  child.type_keys("]F")
  E.wait_for(string.format([[(function()
    local _, path_new = require("codediff.ui.lifecycle").get_paths(vim.api.nvim_get_current_tabpage())
    if type(path_new) == "table" then path_new = path_new.absolute end
    return type(path_new) == "string" and vim.endswith(path_new, %q)
  end)()]], "/" .. FILE_SECOND), "the second file opened from the panel", 10000)
  E.wait_for(buffer_maps(BUF_NEW, "\\va"), "the keys on the second file")
  eq(child.api.nvim_get_current_win(), win_panel)
end

T["should keep the review keys and file switching when another tab is closed from the review's tab"] = function()
  review_open()
  local tab_review = child.api.nvim_get_current_tabpage()
  child.cmd("tabnew")
  child.api.nvim_set_current_tabpage(tab_review)
  vim.uv.sleep(300) -- the deferred TabEnter work
  child.cmd("tabclose " .. child.fn.tabpagenr("$"))
  vim.uv.sleep(300)
  eq(child.lua_get(buffer_maps(BUF_NEW, "\\va")), true)
  -- Its BufEnter handling is still there: the next file gets the keys.
  child.type_keys("]F")
  E.wait_ready(FILE_SECOND)
end

return T
