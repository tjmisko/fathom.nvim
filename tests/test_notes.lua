-- Notes on any file, without a diff: which buffer and line a note goes on,
-- the working tree's drafts drawn on an ordinary buffer, and notes that
-- follow the lines they are on as the buffer is edited. The project's own
-- repository is the working tree here; reviews go to a scratch directory.
local helpers = dofile("tests/helpers.lua")
local eq, expect_match = helpers.eq, helpers.expect_match

local config = require("fathom.config")
local core_review = require("fathom.core.review")
local diff_tab = require("fathom.diff_tab")
local drafts = require("fathom.drafts")
local repo = require("fathom.repo")
local review_local = require("fathom.review_local")
local signs = require("fathom.ui.signs")
local storage = require("fathom.core.storage")

local NOTED_PATH = "tests/fixture_noted.lua"

---@type integer|nil
local buf_noted = nil
---@type string
local storage_dir

---Show a listed buffer named `path` (relative to the project) holding
---`lines`, and make it current.
---@param lines string[]
---@param path string|nil defaults to NOTED_PATH
---@return integer buf
local function buffer_show(lines, path)
  buf_noted = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf_noted, path or NOTED_PATH)
  vim.api.nvim_buf_set_lines(buf_noted, 0, -1, false, lines)
  vim.api.nvim_set_current_buf(buf_noted)
  return buf_noted
end

---The 0-based rows of `buf` that carry a fathom sign.
---@param buf integer
---@return integer[]
local function sign_rows(buf)
  local rows = {}
  for _, extmark in ipairs(vim.api.nvim_buf_get_extmarks(buf, signs.namespace, 0, -1, { details = true })) do
    if extmark[4].sign_text ~= nil then
      rows[#rows + 1] = extmark[2]
    end
  end
  table.sort(rows)
  return rows
end

---The text of every virtual line fathom drew on `buf`.
---@param buf integer
---@return string
local function virtual_text(buf)
  local texts = {}
  for _, extmark in ipairs(vim.api.nvim_buf_get_extmarks(buf, signs.namespace, 0, -1, { details = true })) do
    for _, virtual_line in ipairs(extmark[4].virt_lines or {}) do
      local chunks = vim.tbl_map(function(chunk)
        return chunk[1]
      end, virtual_line)
      texts[#texts + 1] = table.concat(chunks)
    end
  end
  return table.concat(texts, "\n")
end

---The anchor of the working tree review's draft `id`, as saved.
---@param id string
---@return table
local function anchor_saved(id)
  return core_review.review_draft_find(assert(drafts.review_current()), id).anchor
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      config.setup()
      storage_dir = vim.fn.tempname()
      storage.roots_set(storage_dir .. "/data", storage_dir .. "/cache")
      review_local.target_cache_clear()
    end,
    post_case = function()
      if buf_noted and vim.api.nvim_buf_is_valid(buf_noted) then
        vim.api.nvim_buf_delete(buf_noted, { force = true })
      end
      buf_noted = nil
      storage.roots_set(nil, nil)
      vim.fn.delete(storage_dir, "rf")
    end,
  },
})

T["path_relative"] = MiniTest.new_set()

T["path_relative"]["should give the path from the repository root when the path is in the repository"] = function()
  local project_dir = vim.fn.getcwd()
  eq(repo.path_relative("plugin/fathom.lua"), "plugin/fathom.lua")
  eq(repo.path_relative(project_dir .. "/plugin/fathom.lua"), "plugin/fathom.lua")
  eq(repo.path_relative("./lua/../plugin/fathom.lua"), "plugin/fathom.lua")
end

T["path_relative"]["should give nil when the path is not a file inside the repository"] = function()
  eq(repo.path_relative(vim.fn.tempname() .. "/elsewhere.lua"), nil)
  eq(repo.path_relative(vim.fn.getcwd()), nil)
  eq(repo.path_relative(vim.fn.getcwd() .. "-sibling/file.lua"), nil)
end

T["path_relative"]["should give nil when there is no path"] = function()
  eq(repo.path_relative(""), nil)
  eq(repo.path_relative(nil), nil)
end

T["cursor_position"] = MiniTest.new_set()

T["cursor_position"]["should give the file, the line and the new side when the cursor is in a file buffer and no review is open"] = function()
  buffer_show({ "alpha", "beta", "gamma", "delta" })
  vim.api.nvim_win_set_cursor(0, { 3, 2 })
  eq({ diff_tab.cursor_position() }, { NOTED_PATH, 3, "new" })
end

T["cursor_position"]["should give nothing when the buffer is a scratch buffer"] = function()
  buf_noted = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf_noted, NOTED_PATH)
  vim.api.nvim_set_current_buf(buf_noted)
  eq(diff_tab.cursor_position(), nil)
end

T["cursor_position"]["should give nothing when the file is outside the repository"] = function()
  buffer_show({ "alpha" }, vim.fn.tempname() .. "/outside.lua")
  eq(diff_tab.cursor_position(), nil)
end

T["render_plain_buffer"] = MiniTest.new_set()

T["render_plain_buffer"]["should put a sign on the draft's line when the working tree review has a draft on the file"] = function()
  local buf = buffer_show({ "alpha", "beta", "gamma", "delta" })
  assert(drafts.draft_add({ path = NOTED_PATH, line = 4, type = "question", body = "why delta" }))
  signs.render_plain_buffer(buf)
  eq(sign_rows(buf), { 3 })
end

T["render_plain_buffer"]["should draw nothing when the drafts are on another file or on the old side"] = function()
  local buf = buffer_show({ "alpha", "beta", "gamma" })
  assert(drafts.draft_add({ path = "tests/fixture_other.lua", line = 2, body = "not this file" }))
  assert(drafts.draft_add({ path = NOTED_PATH, line = 1, side = "LEFT", body = "the old alpha" }))
  signs.render_plain_buffer(buf)
  eq(sign_rows(buf), {})
end

T["render_plain_buffer"]["should draw nothing and not fail when the buffer is a scratch buffer"] = function()
  buf_noted = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf_noted, 0, -1, false, { "alpha" })
  signs.render_plain_buffer(buf_noted)
  eq(sign_rows(buf_noted), {})
end

T["render_plain_buffer"]["should show the draft's text under its line when ui.virtual_text is on"] = function()
  config.setup({ ui = { virtual_text = true } })
  local buf = buffer_show({ "alpha", "beta", "gamma" })
  assert(drafts.draft_add({ path = NOTED_PATH, line = 1, type = "suggestion", body = "rename alpha" }))
  signs.render_plain_buffer(buf)
  local shown = virtual_text(buf)
  expect_match(shown, "rename alpha", true)
  expect_match(shown, "draft", true)
end

T["sync_positions"] = MiniTest.new_set()

T["sync_positions"]["should move the note down when lines are added above it"] = function()
  local buf = buffer_show({ "alpha", "beta", "gamma" })
  local draft = assert(drafts.draft_add({ path = NOTED_PATH, line = 2, body = "on beta" }))
  signs.render_plain_buffer(buf)

  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "new 1", "new 2", "new 3" })
  eq(signs.sync_positions(buf), 1)
  eq(anchor_saved(draft.id).line, 5)
  eq(vim.api.nvim_buf_get_lines(buf, 4, 5, false), { "beta" })
  eq(sign_rows(buf), { 4 })
end

T["sync_positions"]["should move both ends of a range when a line above it is deleted"] = function()
  local buf = buffer_show({ "alpha", "beta", "gamma", "delta", "epsilon" })
  local draft = assert(drafts.draft_add({ path = NOTED_PATH, line = 3, line_end = 5, body = "gamma to epsilon" }))
  signs.render_plain_buffer(buf)

  vim.api.nvim_buf_set_lines(buf, 1, 2, false, {})
  eq(signs.sync_positions(buf), 1)
  local anchor = anchor_saved(draft.id)
  eq({ anchor.line, anchor.line_end }, { 2, 4 })
end

T["sync_positions"]["should move nothing when the lines above the note are unchanged"] = function()
  local buf = buffer_show({ "alpha", "beta", "gamma" })
  local draft = assert(drafts.draft_add({ path = NOTED_PATH, line = 1, body = "on alpha" }))
  signs.render_plain_buffer(buf)
  vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "gamma, edited below the note" })
  eq(signs.sync_positions(buf), 0)
  eq(anchor_saved(draft.id).line, 1)
end

T["sync_positions"]["should move nothing when the buffer was never drawn"] = function()
  local buf = buffer_show({ "alpha" })
  eq(signs.sync_positions(buf), 0)
end

T["sync_positions"]["should move nothing when the buffer is gone"] = function()
  local buf = buffer_show({ "alpha", "beta" })
  assert(drafts.draft_add({ path = NOTED_PATH, line = 2, body = "on beta" }))
  signs.render_plain_buffer(buf)
  vim.api.nvim_buf_delete(buf, { force = true })
  eq(signs.sync_positions(buf), 0)
end

T["setup"] = MiniTest.new_set()

T["setup"]["should listen for codediff opening a view when fathom is set up"] = function()
  require("fathom").setup()
  local listeners = vim.api.nvim_get_autocmds({ group = "fathom", event = "User", pattern = "CodeDiffOpen" })
  eq(#listeners >= 1, true)
end

return T
