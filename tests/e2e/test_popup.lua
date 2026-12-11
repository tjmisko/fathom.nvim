-- The comment popup: placement over the diff, type cycling and colors, and
-- submitting with :wq.
local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local sandbox = E.sandbox()

local function make_repo()
  local dir = E.tempdir()
  local lines = {}
  for i = 1, 30 do
    lines[i] = "local x" .. i .. " = " .. i
  end
  vim.fn.writefile(lines, dir .. "/api.lua")
  E.git(dir, "init", "-q", "--initial-branch=main")
  E.git(dir, "add", ".")
  E.git(dir, "commit", "-q", "-m", "init")
  lines[15] = "local x15 = 'changed'"
  vim.fn.writefile(lines, dir .. "/api.lua")
  return dir
end

local repo

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      vim.fn.delete(sandbox .. "/data/nvim/fathom", "rf")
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

local function open_popup()
  child.cmd("Fathom open")
  E.wait_ready("api.lua")
  child.type_keys("15G", "\\va")
  E.wait_for(E.IN_POPUP, "comment popup")
end

local function count()
  return child.lua_get([[require("fathom.drafts").count()]])
end

local function stored_type()
  return child.lua_get(E.DRAFTS .. "[1].type")
end

---The type and comment windows (each float carries its own border), top first: { row, col, width, height }.
local POPUP_WINS = [[(function()
  local ns = vim.api.nvim_create_namespace("fathom_popup")
  local out = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    local is_text = vim.api.nvim_buf_get_name(buf):find("fathom://comment/", 1, true) ~= nil
    local is_type = #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}) > 0
    if vim.api.nvim_win_get_config(win).relative ~= "" and (is_text or is_type) then
      local pos = vim.api.nvim_win_get_position(win)
      table.insert(out, { pos[1], pos[2], vim.api.nvim_win_get_width(win), vim.api.nvim_win_get_height(win) })
    end
  end
  table.sort(out, function(a, b) return a[1] < b[1] end)
  return out
end)()]]

---Span of the two diff panes: { top, left, bottom, right }.
local DIFF_SPAN = [[(function()
  local s = require("codediff.ui.lifecycle").get_session(vim.api.nvim_get_current_tabpage())
  local top, left, bottom, right = math.huge, math.huge, 0, 0
  for _, win in ipairs({ s.original_win, s.modified_win }) do
    local pos = vim.api.nvim_win_get_position(win)
    top, left = math.min(top, pos[1]), math.min(left, pos[2])
    bottom = math.max(bottom, pos[1] + vim.api.nvim_win_get_height(win))
    right = math.max(right, pos[2] + vim.api.nvim_win_get_width(win))
  end
  return { top, left, bottom, right }
end)()]]

T["should center the popup across both diff panes when opened in a review"] = function()
  open_popup()
  local span = child.lua_get(DIFF_SPAN)
  local wins = child.lua_get(POPUP_WINS)
  eq(#wins, 2)
  local left = wins[1][2]
  local right = wins[1][2] + wins[1][3]
  -- wider than one pane, inside the diff, and centered to within a cell or two
  local pane_width = (span[4] - span[2]) / 2
  eq(wins[1][3] > pane_width, true)
  eq(left >= span[2] and right <= span[4], true)
  eq(math.abs((left - span[2]) - (span[4] - right)) <= 3, true)
  local top, bottom = wins[1][1], wins[2][1] + wins[2][4]
  eq(top >= span[1] and bottom <= span[3], true)
end

T["should submit the comment when :wq is typed"] = function()
  open_popup()
  child.type_keys("looks off", "<Esc>", ":wq<CR>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "comment stored")
  E.wait_for(E.BACK_IN_DIFF, "focus back in diff")
  eq(child.lua_get([[require("fathom.drafts").review_current().drafts[1].body]]), "looks off")
  eq(child.lua_get(POPUP_WINS), {})
end

T["should keep the popup open and store nothing when :w is typed"] = function()
  open_popup()
  child.type_keys("draft", "<Esc>", ":w<CR>")
  vim.uv.sleep(200)
  eq(count(), 0)
  eq(#child.lua_get(POPUP_WINS), 2)
  child.type_keys(":q<CR>") -- written, so :q submits what was written
  E.wait_for([[require("fathom.drafts").count() == 1]], "comment stored")
end

T["should refuse :q and keep the popup when the text is not written"] = function()
  open_popup()
  child.type_keys("unsaved", "<Esc>")
  local ok, err = pcall(child.type_keys, ":q<CR>")
  eq(ok, false)
  expect_match(tostring(err), "E37")
  eq(#child.lua_get(POPUP_WINS), 2)
  eq(count(), 0)
end

T["should discard the comment when :q! is typed"] = function()
  open_popup()
  child.type_keys("throw away", "<Esc>", ":q!<CR>")
  E.wait_for(E.BACK_IN_DIFF, "focus back in diff")
  E.wait_for("#" .. POPUP_WINS .. " == 0", "popup closed")
  eq(count(), 0)
end

T["should cycle the type backwards when <S-Tab> is pressed"] = function()
  open_popup()
  child.type_keys("<S-Tab>", "fyi", "<C-s>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "comment stored")
  eq(stored_type(), "note")
end

T["should move between the file's hunks with <C-n> and <C-p> when they are configured"] = function()
  local lines = vim.fn.readfile(repo .. "/api.lua")
  lines[5], lines[25] = "local x5 = 'changed'", "local x25 = 'changed'"
  vim.fn.writefile(lines, repo .. "/api.lua")
  child.lua([[
    local km = require("fathom.config").get().keymaps
    km.next_hunk, km.prev_hunk = "<C-n>", "<C-p>"
  ]])
  child.cmd("Fathom open")
  E.wait_ready("api.lua")
  child.type_keys("1G", "<C-n>")
  eq(child.fn.line("."), 5)
  child.type_keys("<C-n>")
  eq(child.fn.line("."), 15)
  child.type_keys("<C-n>")
  eq(child.fn.line("."), 25)
  child.type_keys("<C-p>")
  eq(child.fn.line("."), 15)
  eq(child.lua_get([[vim.fn.maparg("<C-n>", "n", false, true).buffer]]), 1)
end

T["should default to an issue when the popup opens"] = function()
  open_popup()
  child.type_keys("broken", "<C-s>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "comment stored")
  eq(stored_type(), "issue")
end

T["should offer issue, suggestion, question and note, in that order, when cycling with <Tab>"] = function()
  open_popup()
  child.type_keys("<Tab><Tab>", "why this?", "<C-s>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "comment stored")
  eq(stored_type(), "question")
end

T["should wrap long lines at word boundaries when typing in the comment buffer"] = function()
  open_popup()
  eq(child.lua_get([[{ vim.wo.wrap, vim.wo.linebreak }]]), { true, true })
end

T["should color the selected type chip and the borders with the type's color"] = function()
  open_popup()
  child.type_keys("<Tab><Tab>") -- question
  local chip_hls = child.lua_get([[(function()
    local ns = vim.api.nvim_create_namespace("fathom_popup")
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local buf = vim.api.nvim_win_get_buf(win)
      local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
      if #marks > 0 then
        return vim.tbl_map(function(m) return m[4].hl_group end, marks)
      end
    end
    return {}
  end)()]])
  eq(chip_hls, { "FathomIssue", "FathomSuggestion", "FathomQuestionSelected", "FathomNote" })
  expect_match(child.lua_get([[vim.wo.winhighlight]]), "FloatBorder:FathomQuestion")
end

return T
