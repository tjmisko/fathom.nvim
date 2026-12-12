-- A working-tree review typed the way a user types it, in a child Neovim
-- with the real codediff.nvim: open, comment through the compose float,
-- move between files, delete, export, and send from the finish screen.
-- Several cases compare the screen with tests/e2e/screenshots/.
local helpers = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = helpers.eq, helpers.expect_match, helpers.expect_no_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local SCREEN_ROWS = 40 -- E.restart's 'lines'

local SCREENSHOT_OPTIONS = {
  directory = "tests/e2e/screenshots",
  -- Row 1 is codediff's tab label (a shortened temp path); the last row is
  -- the command line, where notifications come and go.
  ignore_text = { 1, SCREEN_ROWS },
  -- Built-in highlight groups change between Neovim versions.
  ignore_attr = true,
}

local CACHE_COMMITTED = {
  "local Cache = {}",
  "Cache.__index = Cache",
  "",
  "function Cache.new(limit)",
  "  return setmetatable({ limit = limit, items = {} }, Cache)",
  "end",
  "",
  "function Cache:get(key)",
  "  return self.items[key]",
  "end",
  "",
  "return Cache",
}

local CACHE_EDITED = {
  "local Cache = {}",
  "Cache.__index = Cache",
  "",
  "function Cache.new(limit)",
  "  return setmetatable({ limit = limit, items = {}, size = 0 }, Cache)",
  "end",
  "",
  "function Cache:get(key)",
  "  return self.items[key]",
  "end",
  "",
  "function Cache:put(key, value)",
  "  if self.size >= self.limit then",
  "    self.items = {}",
  "    self.size = 0",
  "  end",
  "  self.items[key] = value",
  "  self.size = self.size + 1",
  "end",
  "",
  "return Cache",
}

local STORE_COMMITTED = {
  "local store = {}",
  "",
  "function store.path(name)",
  '  return "/var/lib/app/" .. name',
  "end",
  "",
  "return store",
}

local STORE_EDITED = {
  "local store = {}",
  "",
  "function store.path(name)",
  '  assert(name ~= "", "empty name")',
  '  return "/var/lib/app/" .. name',
  "end",
  "",
  "function store.exists(name)",
  "  return vim.uv.fs_stat(store.path(name)) ~= nil",
  "end",
  "",
  "return store",
}

---The screen, with U+FE0F taken out of every cell: an emoji's variation
---selector is reported with the cell or not depending on redraw timing.
---@return table
local function screen_stable()
  local screenshot = child.get_screenshot()
  for _, row in ipairs(screenshot.text) do
    for column, cell in ipairs(row) do
      row[column] = (cell:gsub("\239\184\143", ""))
    end
  end
  return screenshot
end

local function screen_matches_reference()
  MiniTest.expect.reference_screenshot(screen_stable(), nil, SCREENSHOT_OPTIONS)
end

---@return integer
local function draft_count()
  return child.lua_get([[require("fathom.drafts").count()]])
end

local function review_open()
  child.cmd("Fathom open")
  E.wait_ready("cache.lua")
end

---Write a comment on `line` through the compose float, pressing <Tab>
---`type_steps` times first (issue, suggestion, question, note), and wait
---until it is saved and the cursor is back in the diff.
---@param line integer
---@param type_steps integer
---@param text string
local function comment_write(line, type_steps, text)
  local count_before = draft_count()
  child.type_keys(tostring(line) .. "G", "\\va")
  E.wait_for(E.IN_POPUP, "the compose float")
  child.type_keys(string.rep("<Tab>", type_steps), text, "<C-s>")
  E.wait_for(string.format([[require("fathom.drafts").count() == %d]], count_before + 1), "the draft saved")
  E.wait_for(E.BACK_IN_DIFF, "the cursor back in the diff")
end

local T = E.suite({
  start = function()
    return E.repo_with_changes(
      { ["cache.lua"] = CACHE_COMMITTED, ["store.lua"] = STORE_COMMITTED },
      { ["cache.lua"] = CACHE_EDITED, ["store.lua"] = STORE_EDITED }
    )
  end,
})

T["should open on the first file with the cursor in the modified pane and no drafts when Fathom open runs"] = function()
  eq(child.fn.exists(":Fathom"), 2)
  review_open()
  eq(draft_count(), 0)
  screen_matches_reference()
end

T["should save an issue by default and the type picked with Tab when comments are written in the float"] = function()
  review_open()
  child.type_keys("5G", "\\va")
  E.wait_for(E.IN_POPUP, "the compose float")
  screen_matches_reference()
  child.type_keys("size starts at zero but put never checks for an existing key", "<C-s>")
  E.wait_for([[require("fathom.drafts").count() == 1]], "the first draft saved")
  E.wait_for(E.BACK_IN_DIFF, "the cursor back in the diff")

  comment_write(14, 3, "clearing everything at the limit is a reset, not eviction")

  eq(child.lua_get(E.DRAFT_SUMMARY), "issue@cache.lua:5,note@cache.lua:14")
  E.wait_for(E.MARK_COUNT .. " >= 2", "both signs drawn")
  screen_matches_reference()
end

T["should go to the next unreviewed file and archive a draft once confirmed when the draft is deleted"] = function()
  review_open()
  child.type_keys("]F")
  E.wait_ready("store.lua")

  comment_write(4, 0, "an empty name should be an error the caller can handle")
  eq(child.lua_get(E.DRAFT_SUMMARY), "issue@store.lua:4")
  E.wait_for(E.MARK_COUNT .. " >= 1", "the sign drawn")

  -- The confirmation goes through vim.ui.select, an inputlist here: 1 is yes.
  child.type_keys("4G", "\\vd", "1<CR>")
  E.wait_for([[require("fathom.drafts").count() == 0]], "the draft deleted")
  E.wait_for(E.MARK_COUNT .. " == 0", "the sign gone")
  local archived = child.lua_get([[require("fathom.core.review").review_archive_list(require("fathom.drafts").target_current().repo)]])
  eq(#archived >= 1, true)
  screen_matches_reference()
end

T["should report codediff and every part of its API fathom uses when checkhealth runs with codediff installed"] = function()
  child.cmd("checkhealth fathom")
  E.wait_for([[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("git repository", 1, true) ~= nil]], "the health report")
  local report = child.lua_get([[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")]])
  for _, line_expected in ipairs({
    "OK codediff.nvim %d",
    "OK codediff.ui.lifecycle API",
    "OK codediff file panel accessor",
    "OK codediff.ui.explorer API",
    "OK codediff.ui.explorer.tree API",
    "OK codediff file panel formatters",
    "OK git repository",
  }) do
    expect_match(report, line_expected)
  end
  expect_no_match(report, "ERROR", true)
end

T["should copy the export, show it and call on_export once while keeping the drafts when the export key is pressed"] = function()
  review_open()
  comment_write(5, 0, "size starts at zero but put never checks for an existing key")
  comment_write(14, 1, "evict one entry instead of all of them")
  child.lua([[
    _G.exports_seen = {}
    require("fathom.config").get().export.on_export = function(markdown, drafts_exported)
      table.insert(_G.exports_seen, { markdown = markdown, draft_count = #drafts_exported })
    end
  ]])

  child.type_keys("\\vy")
  E.wait_for([[vim.bo.filetype == "markdown"]], "the export shown in a split")
  screen_matches_reference()

  local copied = child.fn.getreg("+")
  expect_match(copied, "\n1. **[ISSUE]** `cache.lua:5` - size starts at zero", true)
  expect_match(copied, "\n2. **[SUGGESTION]** `cache.lua:14` - evict one entry", true)
  eq(child.lua_get([[_G.exports_seen]]), { { markdown = copied, draft_count = 2 } })
  eq(draft_count(), 2)

  child.type_keys("q")
  E.wait_for(E.READY, "the cursor back in the modified pane")
end

T["should copy the drafts, close the tab and archive the review when the finish screen sends to the clipboard"] = function()
  review_open()
  comment_write(5, 0, "size starts at zero but put never checks for an existing key")
  child.fn.setreg("+", "")

  -- A local review's finish screen has GitHub hidden and the clipboard on.
  child.type_keys("\\vq")
  E.wait_for([[vim.bo.filetype == "fathom_finish"]], "the finish screen")
  child.type_keys("<CR>")
  E.wait_for([[vim.fn.tabpagenr("$") == 1]], "the review tab closed")

  expect_match(child.fn.getreg("+"), "**[ISSUE]** `cache.lua:5`", true)
  eq(child.lua_get([[require("fathom.diff_tab").current()]]), vim.NIL)
  eq(draft_count(), 0)
  local archived = child.lua_get([[require("fathom.core.review").review_archive_list(require("fathom.drafts").target_current().repo)]])
  eq(#archived, 1)
  expect_match(table.concat(vim.fn.readfile(archived[1]), "\n"), "never checks for an existing key", true)
end

return T
