-- Notes outside the diff view: resolving a plain buffer to a repo-relative
-- file, drawing the working-tree review's drafts on it, and following edits.
local H = dofile("tests/helpers.lua")
local eq = H.eq

local utils = require("fathom.utils")
local hooks = require("fathom.hooks")
local config = require("fathom.config")
local drafts = require("fathom.drafts")
local signs = require("fathom.ui.signs")
local storage = require("fathom.core.storage")
local review_local = require("fathom.review_local")

local bufnr, root

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      config.setup()
      root = vim.fn.tempname()
      storage.roots_set(root .. "/data", root .. "/cache")
      review_local.target_cache_clear()
    end,
    post_case = function()
      if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
        vim.api.nvim_buf_delete(bufnr, { force = true })
      end
      bufnr = nil
      storage.roots_set(nil, nil)
      vim.fn.delete(root, "rf")
    end,
  },
})

T["relative_to_root"] = MiniTest.new_set()

T["relative_to_root"]["should make paths inside the repo root-relative"] = function()
  eq(utils.relative_to_root("lua/fathom/init.lua"), "lua/fathom/init.lua")
  eq(utils.relative_to_root(vim.fn.getcwd() .. "/lua/fathom/init.lua"), "lua/fathom/init.lua")
  eq(utils.relative_to_root("./lua/fathom/init.lua"), "lua/fathom/init.lua")
end

T["relative_to_root"]["should return nil when the path is outside the repo"] = function()
  eq(utils.relative_to_root(vim.fn.tempname() .. "/x.lua"), nil)
  eq(utils.relative_to_root(vim.fn.getcwd()), nil)
  eq(utils.relative_to_root(""), nil)
end

T["get_cursor_position"] = MiniTest.new_set()

T["get_cursor_position"]["should fall back to the current file buffer when no review is open"] = function()
  bufnr = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(bufnr, "tests/notes_target.lua")
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "one", "two", "three" })
  vim.api.nvim_set_current_buf(bufnr)
  vim.api.nvim_win_set_cursor(0, { 2, 0 })

  local file, line, side = hooks.get_cursor_position()
  eq(file, "tests/notes_target.lua")
  eq(line, 2)
  eq(side, "new")
end

T["get_cursor_position"]["should refuse scratch buffers"] = function()
  bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(bufnr, "tests/scratch.lua")
  vim.api.nvim_set_current_buf(bufnr)
  eq(hooks.get_cursor_position(), nil)
end

local function open_target(lines)
  bufnr = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(bufnr, "tests/notes_target.lua")
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.api.nvim_set_current_buf(bufnr)
end

local function sign_rows(buf)
  local rows = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, signs.namespace, 0, -1, { details = true })) do
    if mark[4].sign_text then
      table.insert(rows, mark[2])
    end
  end
  return rows
end

T["render_plain_buffer"] = MiniTest.new_set()

T["render_plain_buffer"]["should draw a sign for a working-tree draft on the buffer's file"] = function()
  open_target({ "one", "two", "three" })
  assert(drafts.draft_add({ path = "tests/notes_target.lua", line = 3, type = "note", body = "look here" }))
  signs.render_plain_buffer(bufnr)
  eq(sign_rows(bufnr), { 2 })
end

T["render_plain_buffer"]["should draw nothing for drafts on other files or the old side"] = function()
  open_target({ "one", "two", "three" })
  assert(drafts.draft_add({ path = "tests/other.lua", line = 1, body = "elsewhere" }))
  assert(drafts.draft_add({ path = "tests/notes_target.lua", line = 2, side = "LEFT", body = "old side" }))
  signs.render_plain_buffer(bufnr)
  eq(sign_rows(bufnr), {})
end

T["render_plain_buffer"]["should show the draft as virtual lines when ui.virtual_text is on"] = function()
  config.setup({ ui = { virtual_text = true } })
  open_target({ "one", "two", "three" })
  assert(drafts.draft_add({ path = "tests/notes_target.lua", line = 2, type = "issue", body = "check this" }))
  signs.render_plain_buffer(bufnr)
  local text = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, signs.namespace, 0, -1, { details = true })) do
    for _, line in ipairs(mark[4].virt_lines or {}) do
      table.insert(text, table.concat(vim.tbl_map(function(chunk) return chunk[1] end, line)))
    end
  end
  H.expect_match(table.concat(text, "\n"), "check this", true)
  H.expect_match(table.concat(text, "\n"), "draft", true)
end

T["sync_positions"] = MiniTest.new_set()

local function anchor_of(id)
  local review = assert(drafts.review_current())
  return require("fathom.core.review").review_draft_find(review, id).anchor
end

T["sync_positions"]["should follow lines inserted above a note"] = function()
  open_target({ "one", "two", "three" })
  local draft = assert(drafts.draft_add({ path = "tests/notes_target.lua", line = 3, body = "on three" }))
  signs.render_plain_buffer(bufnr)

  vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "added", "added" })
  eq(signs.sync_positions(bufnr), 1)
  eq(anchor_of(draft.id).line, 5)
  eq(vim.api.nvim_buf_get_lines(bufnr, 4, 5, false), { "three" })
end

T["sync_positions"]["should keep both ends of a range"] = function()
  open_target({ "one", "two", "three", "four" })
  local draft = assert(drafts.draft_add({ path = "tests/notes_target.lua", line = 2, line_end = 3, body = "two to three" }))
  signs.render_plain_buffer(bufnr)

  vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, {}) -- delete line one
  eq(signs.sync_positions(bufnr), 1)
  eq({ anchor_of(draft.id).line, anchor_of(draft.id).line_end }, { 1, 2 })
end

T["sync_positions"]["should report nothing moved when nothing changed"] = function()
  open_target({ "one", "two" })
  assert(drafts.draft_add({ path = "tests/notes_target.lua", line = 2, body = "still here" }))
  signs.render_plain_buffer(bufnr)
  eq(signs.sync_positions(bufnr), 0)
end

T["sync_positions"]["should report nothing when the buffer was never drawn"] = function()
  open_target({ "one" })
  eq(signs.sync_positions(bufnr), 0)
end

T["setup"] = MiniTest.new_set()

T["setup"]["should register the CodeDiffOpen autocmd when set up"] = function()
  require("fathom").setup()
  local autocmds = vim.api.nvim_get_autocmds({ group = "fathom", event = "User", pattern = "CodeDiffOpen" })
  eq(#autocmds > 0, true)
end

return T
