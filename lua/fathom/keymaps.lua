-- The review's keys: buffer-local maps on the two diff buffers (every
-- action) and on the file panel (reviewed marks and file navigation),
-- removed when the review closes. Each action is a config.keymaps option.
-- It also keeps codediff's maps off Vim's own keys in a review's tab.
local M = {}

local config = require("fathom.config")
local diff_tab = require("fathom.diff_tab")

---@class fathom.KeyAction
---@field name string its option in config.keymaps
---@field section "Comments"|"Navigation"|"Actions" where the help lists it
---@field desc string
---@field run fun() Normal mode
---@field run_lines fun(line_first: integer, line_last: integer)|nil Visual mode, on the selected lines

---@type table<integer, { mode: string, lhs: string, replaced: table|nil }[]> the maps fathom set, by buffer, with the buffer's own map each took the place of
local maps_by_buffer = {}
---@type integer|nil autocmds that map buffers entering the diff windows
local maps_augroup = nil

-- The view keys codediff maps by default that are Vim's own commands or
-- Neovim's default mappings: macros, till, go to file (three of them), line
-- up, the comment operator, middle of the line, Rot13. Its ]c, [c, do and dp
-- do what diff mode's do, so they stay. tests/e2e/test_native_keys.lua looks
-- for any codediff adds.
M.CODEDIFF_KEYS_NATIVE = { "q", "t", "gf", "]f", "[f", "-", "gc", "gm", "g?" }

---@type table<string, true> CODEDIFF_KEYS_NATIVE as the bytes typed
local codediff_bytes_native = {}
for _, lhs in ipairs(M.CODEDIFF_KEYS_NATIVE) do
  codediff_bytes_native[vim.keycode(lhs)] = true
end

---@type table<integer, true> review tabs where codediff leaves Vim's keys alone
local tabs_native = {}
---@type function|nil fathom's stand-in for codediff's set_tab_keymap
local set_tab_keymap_native = nil

---Whether codediff's map of `lhs` is kept off `tabpage`: the tab is a
---review's and the key is Vim's.
---@param tabpage integer
---@param lhs string
---@return boolean
function M.codediff_key_withheld(tabpage, lhs)
  return tabs_native[tabpage] == true and codediff_bytes_native[vim.keycode(lhs)] == true
end

---Have codediff skip Vim's keys whenever it maps its view keys on a review's
---tab (it does on every file switch and layout change). Its other tabs get
---them all.
---@param lifecycle table
local function codediff_set_tab_keymap_wrap(lifecycle)
  local set_tab_keymap = lifecycle.set_tab_keymap
  if not set_tab_keymap or set_tab_keymap == set_tab_keymap_native then
    return
  end
  set_tab_keymap_native = function(tabpage, mode, lhs, ...)
    if not tabs_native[tabpage] then
      return set_tab_keymap(tabpage, mode, lhs, ...)
    end
    local lhs_kept = vim.tbl_filter(function(key)
      return not M.codediff_key_withheld(tabpage, key)
    end, config.keys(lhs))
    if #lhs_kept == 0 then
      return true
    end
    return set_tab_keymap(tabpage, mode, lhs_kept, ...)
  end
  lifecycle.set_tab_keymap = set_tab_keymap_native
end

---Give Vim's keys back on `tabpage`, a review's: remove the view keys
---codediff has mapped over them, on the diff buffers and the file panel, and
---keep it from mapping them again. The panel's own list keys stay.
---@param tabpage integer
function M.native_keys_keep(tabpage)
  local lifecycle = diff_tab.lifecycle()
  if not lifecycle or tabs_native[tabpage] then
    return
  end
  codediff_set_tab_keymap_wrap(lifecycle)
  tabs_native[tabpage] = true
  if not lifecycle.del_buf_keymap then
    return
  end
  local buf_old, buf_new = lifecycle.get_buffers(tabpage)
  local explorer = diff_tab.explorer(tabpage)
  for _, buf in pairs({ buf_old or -1, buf_new or -1, explorer and explorer.bufnr or -1 }) do
    for _, lhs in ipairs(M.CODEDIFF_KEYS_NATIVE) do
      lifecycle.del_buf_keymap(tabpage, buf, "n", lhs)
    end
  end
end

---@param direction "next"|"prev"
local function file_step(direction)
  local explorer = diff_tab.explorer(vim.api.nvim_get_current_tabpage())
  if not explorer then
    return
  end
  local handled, moved = require("fathom.reviewed").unreviewed_step(explorer, direction)
  if not handled then
    -- No file is marked: codediff's own step (it honours cycle_next_file).
    require("codediff.ui.explorer")["navigate_" .. direction](explorer)
    moved = true
  end
  if moved then
    vim.defer_fn(diff_tab.hunk_first_jump, 100)
  end
end

---@param opts { stay: boolean|nil, mark_only: boolean|nil }|nil
local function reviewed_toggle(opts)
  local explorer = diff_tab.explorer(vim.api.nvim_get_current_tabpage())
  if not explorer then
    return
  end
  if require("fathom.reviewed").mark_toggle(explorer, opts) then
    vim.defer_fn(diff_tab.hunk_first_jump, 100)
  end
end

---@param delta integer 1 next, -1 previous
local function comment_step(delta)
  -- In a review: drafts and threads across files; else this file's drafts.
  if require("fathom.ui.thread").navigate(delta) then
    return
  end
  local drafts = require("fathom.drafts")
  if delta > 0 then
    drafts.goto_next()
    return
  end
  drafts.goto_prev()
end

---An add action for one comment type (nil: the popup picks it).
---@param name string
---@param comment_type string|nil
---@param desc string
---@return fathom.KeyAction
local function comment_add_action(name, comment_type, desc)
  return {
    name = name,
    section = "Comments",
    desc = desc,
    run = function()
      require("fathom.drafts").add_at_cursor(comment_type)
    end,
    run_lines = function(line_first, line_last)
      require("fathom.drafts").add_for_range(comment_type, line_first, line_last)
    end,
  }
end

---Every review action, in the order the help lists them.
---@type fathom.KeyAction[]
M.ACTIONS = {
  comment_add_action("add_comment", nil, "Comment on the line or selection (pick the type)"),
  comment_add_action("add_note", "note", "Note on the line or selection"),
  comment_add_action("add_suggestion", "suggestion", "Suggestion on the line or selection"),
  comment_add_action("add_issue", "issue", "Issue on the line or selection"),
  comment_add_action("add_praise", "praise", "Praise on the line or selection"),
  {
    name = "add_file_comment",
    section = "Comments",
    desc = "Comment on the file",
    run = function()
      require("fathom.drafts").file_comment()
    end,
  },
  {
    name = "edit_comment",
    section = "Comments",
    desc = "Edit the draft here",
    run = function()
      require("fathom.ui.thread").edit_at_cursor()
    end,
  },
  {
    name = "delete_comment",
    section = "Comments",
    desc = "Delete the draft here (:Fathom restore undoes)",
    run = function()
      require("fathom.drafts").delete_at_cursor()
    end,
  },
  {
    name = "next_comment",
    section = "Navigation",
    desc = "Next draft or thread",
    run = function()
      comment_step(1)
    end,
  },
  {
    name = "prev_comment",
    section = "Navigation",
    desc = "Previous draft or thread",
    run = function()
      comment_step(-1)
    end,
  },
  {
    name = "toggle_reviewed",
    section = "Navigation",
    desc = "Mark the file reviewed and go to the next unreviewed one",
    run = function()
      reviewed_toggle(nil)
    end,
  },
  {
    name = "toggle_reviewed_stay",
    section = "Navigation",
    desc = "Toggle the file's reviewed mark",
    run = function()
      reviewed_toggle({ stay = true })
    end,
  },
  {
    name = "mark_reviewed_next",
    section = "Navigation",
    desc = "Mark the file reviewed, go to the next unreviewed one",
    run = function()
      reviewed_toggle({ mark_only = true })
    end,
  },
  {
    name = "next_hunk",
    section = "Navigation",
    desc = "Next hunk",
    run = function()
      require("codediff").next_hunk()
    end,
  },
  {
    name = "prev_hunk",
    section = "Navigation",
    desc = "Previous hunk",
    run = function()
      require("codediff").prev_hunk()
    end,
  },
  {
    name = "next_file",
    section = "Navigation",
    desc = "Next unreviewed file",
    run = function()
      file_step("next")
    end,
  },
  {
    name = "prev_file",
    section = "Navigation",
    desc = "Previous unreviewed file",
    run = function()
      file_step("prev")
    end,
  },
  {
    name = "toggle_file_panel",
    section = "Navigation",
    desc = "Show or hide the file panel",
    run = function()
      local explorer = diff_tab.explorer(vim.api.nvim_get_current_tabpage())
      if explorer then
        require("codediff.ui.explorer").toggle_visibility(explorer)
      end
    end,
  },
  {
    name = "list_comments",
    section = "Navigation",
    desc = "List the drafts",
    run = function()
      require("fathom.drafts").list()
    end,
  },
  {
    name = "overview",
    section = "Actions",
    desc = "PR overview: description and conversation",
    run = function()
      require("fathom.ui.overview").open()
    end,
  },
  {
    name = "thread_open",
    section = "Actions",
    desc = "Thread or draft on this line",
    run = function()
      require("fathom.ui.thread").open()
    end,
  },
  {
    name = "pull",
    section = "Actions",
    desc = "Pull the PR from GitHub",
    run = function()
      require("fathom.pr").pull()
    end,
  },
  {
    name = "forward",
    section = "Actions",
    desc = "Move the PR review to the PR's new head",
    run = function()
      require("fathom.pr").forward()
    end,
  },
  {
    name = "move_draft",
    section = "Actions",
    desc = "Put the draft picked on the finish screen here",
    run = function()
      require("fathom.pr").draft_move()
    end,
    run_lines = function(line_first, line_last)
      require("fathom.pr").draft_move({ line_first, line_last })
    end,
  },
  {
    name = "export_clipboard",
    section = "Actions",
    desc = "Copy the drafts to the clipboard",
    run = function()
      require("fathom.drafts").export_clipboard()
    end,
  },
  {
    name = "clear_comments",
    section = "Actions",
    desc = "Archive every draft",
    run = function()
      require("fathom.drafts").review_clear()
    end,
  },
  {
    name = "close",
    section = "Actions",
    desc = "Finish the review (or :q, :wq)",
    run = function()
      require("fathom.drafts").review_finish()
    end,
  },
  {
    name = "show_help",
    section = "Actions",
    desc = "This list",
    run = function()
      require("fathom.ui.help").toggle()
    end,
  },
}

---Leave Visual mode and call `fn` with the selected lines, in order.
---@param fn fun(line_first: integer, line_last: integer)
---@return fun()
local function on_selected_lines(fn)
  return function()
    local line_first, line_last = vim.fn.line("v"), vim.fn.line(".")
    if line_first > line_last then
      line_first, line_last = line_last, line_first
    end
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
    fn(line_first, line_last)
  end
end

---The buffer-local map of `lhs` on `buf`, nil when there is none.
---@param buf integer
---@param mode string
---@param lhs string
---@return table|nil
local function buffer_map_of(buf, mode, lhs)
  local map = vim.api.nvim_buf_call(buf, function()
    return vim.fn.maparg(lhs, mode, false, true)
  end)
  return map.buffer == 1 and map or nil
end

---@param buf integer
---@param mode string
---@param lhs string
---@param rhs fun()
---@param desc string
local function map_set(buf, mode, lhs, rhs, desc)
  local replaced = buffer_map_of(buf, mode, lhs)
  vim.keymap.set(mode, lhs, rhs, { buffer = buf, silent = true, nowait = true, desc = "fathom: " .. desc })
  maps_by_buffer[buf] = maps_by_buffer[buf] or {}
  table.insert(maps_by_buffer[buf], { mode = mode, lhs = lhs, replaced = replaced })
end

---Remove the maps fathom set on `buf`, and put back those they replaced. A
---map something else has set there since stays.
---@param buf integer
local function buffer_unmap(buf)
  local maps = maps_by_buffer[buf]
  maps_by_buffer[buf] = nil
  if not maps or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  -- Last first: a key given to two actions was replaced twice.
  for index = #maps, 1, -1 do
    local map = maps[index]
    local current = buffer_map_of(buf, map.mode, map.lhs)
    if current and vim.startswith(current.desc or "", "fathom: ") then
      pcall(vim.keymap.del, map.mode, map.lhs, { buffer = buf })
      if map.replaced then
        vim.api.nvim_buf_call(buf, function()
          vim.fn.mapset(map.mode, false, map.replaced)
        end)
      end
    end
  end
end

---Map every enabled action on a diff buffer, replacing what fathom mapped
---there before.
---@param buf integer
function M.buffer_map(buf)
  buffer_unmap(buf)
  local keymaps = config.get().keymaps
  for _, action in ipairs(M.ACTIONS) do
    for _, lhs in ipairs(config.keys(keymaps[action.name])) do
      map_set(buf, "n", lhs, action.run, action.desc)
      if action.run_lines then
        map_set(buf, "x", lhs, on_selected_lines(action.run_lines), action.desc)
      end
    end
  end
end

---The file on the panel row under the cursor; nil on a group or directory row.
---@param explorer table
---@return table|nil
local function panel_row_file(explorer)
  local node = explorer.tree:get_node()
  local data = node and node.data
  if not data or not data.path or data.type == "group" or data.type == "directory" then
    return nil
  end
  return data
end

---Map the reviewed marks (on the row under the cursor) and file navigation
---on the file panel. A navigation key codediff already maps there is left
---to codediff.
---@param explorer table
function M.panel_map(explorer)
  local buf = explorer.bufnr
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  buffer_unmap(buf)
  local keymaps = config.get().keymaps

  local marks = {
    { name = "toggle_reviewed_stay", opts = { stay = true }, desc = "Toggle the row's reviewed mark" },
    { name = "mark_reviewed_next", opts = { mark_only = true }, desc = "Mark the row reviewed, go to the next unreviewed file" },
  }
  for _, mark in ipairs(marks) do
    for _, lhs in ipairs(config.keys(keymaps[mark.name])) do
      map_set(buf, "n", lhs, function()
        local file = panel_row_file(explorer)
        if not file then
          return
        end
        require("fathom.reviewed").mark_toggle(explorer, vim.tbl_extend("force", mark.opts, { file = file }))
      end, mark.desc)
    end
  end

  for _, step in ipairs({ { name = "next_file", direction = "next" }, { name = "prev_file", direction = "prev" } }) do
    for _, lhs in ipairs(config.keys(keymaps[step.name])) do
      local taken = vim.api.nvim_buf_call(buf, function()
        return vim.fn.maparg(lhs, "n", false, true).buffer == 1
      end)
      if not taken then
        map_set(buf, "n", lhs, function()
          file_step(step.direction)
        end, step.direction == "next" and "Next unreviewed file" or "Previous unreviewed file")
      end
    end
  end
end

---Map `buf` once codediff registers it as a diff buffer of `tabpage`; not
---when the keys were set up again or torn down meanwhile. codediff
---registers a file's two buffers together, so the other pane's buffer is
---mapped then as well, rather than on its own poll a moment later.
---@param tabpage integer
---@param buf integer
local function buffer_map_when_registered(tabpage, buf)
  local augroup = maps_augroup
  diff_tab.when_diff_buffer(tabpage, buf, function()
    M.buffer_map(buf)
    local lifecycle = diff_tab.lifecycle()
    local buf_old, buf_new = lifecycle.get_buffers(tabpage)
    for _, buf_pane in ipairs({ buf_old or -1, buf_new or -1 }) do
      if buf_pane ~= buf and not maps_by_buffer[buf_pane] and vim.api.nvim_buf_is_valid(buf_pane) then
        M.buffer_map(buf_pane)
      end
    end
  end, function()
    return maps_augroup == augroup
  end)
end

---Remove every map fathom set, on every buffer.
function M.buffers_clear()
  for buf in pairs(maps_by_buffer) do
    buffer_unmap(buf)
  end
  maps_by_buffer = {}
end

---Put the review's keys on `tabpage`: its diff buffers, whatever its diff
---windows show (a file switch in flight), each buffer entering them later,
---and its file panel. Floats and the panel are never diff buffers.
---@param tabpage integer
function M.setup(tabpage)
  local lifecycle = diff_tab.lifecycle()
  if not lifecycle then
    vim.notify("codediff.nvim is not available", vim.log.levels.WARN, { title = "fathom.nvim" })
    return
  end
  if maps_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, maps_augroup)
  end
  maps_augroup = vim.api.nvim_create_augroup("fathom_keymaps", { clear = true })
  M.buffers_clear()

  local buf_old, buf_new = lifecycle.get_buffers(tabpage)
  local candidates = { buf_old, buf_new }
  for _, win in ipairs(diff_tab.diff_windows(tabpage)) do
    table.insert(candidates, vim.api.nvim_win_get_buf(win))
  end
  local seen = {}
  for _, buf in pairs(candidates) do
    if not seen[buf] then
      seen[buf] = true
      buffer_map_when_registered(tabpage, buf)
    end
  end

  local explorer = diff_tab.explorer(tabpage)
  if explorer then
    M.panel_map(explorer)
  end

  vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter" }, {
    group = maps_augroup,
    callback = function(event)
      if vim.api.nvim_get_current_tabpage() ~= tabpage then
        return
      end
      buffer_map_when_registered(tabpage, event.buf)
    end,
  })
end

---The review closed: stop mapping, close the help, remove every map.
function M.teardown()
  if maps_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, maps_augroup)
    maps_augroup = nil
  end
  require("fathom.ui.help").close()
  M.buffers_clear()
end

return M
