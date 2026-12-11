local M = {}

local hooks = require("fathom.hooks")

local config = require("fathom.config")
local comments = require("fathom.comments")
local export = require("fathom.export")
local reviewed = require("fathom.reviewed")

-- Track which buffers have keymaps set and what keys were mapped
local keymapped_buffers = {}

--- Check if a keymap is enabled (not false, nil, or empty string)
---@param key string|false|nil
---@return boolean
local function is_enabled(key)
  if type(key) == "table" then
    return #key > 0
  end
  return key ~= nil and key ~= false and key ~= ""
end

---A keymap option as a list of keys: a key, or several for one action.
---@param key string|string[]|false|nil
---@return string[]
local function keys_of(key)
  if type(key) == "table" then
    return vim.tbl_filter(is_enabled, key)
  end
  return is_enabled(key) and { key } or {}
end

--- Delete a keymap from a buffer if it exists
---@param bufnr number
---@param mode string
---@param lhs string|nil
local function del_keymap(bufnr, mode, lhs)
  if lhs and vim.api.nvim_buf_is_valid(bufnr) then
    pcall(vim.keymap.del, mode, lhs, { buffer = bufnr })
  end
end

--- Delete all tracked keymaps from a buffer
---@param bufnr number
local function clear_buffer_keymaps(bufnr)
  local tracked = keymapped_buffers[bufnr]
  if tracked then
    for _, entry in ipairs(tracked) do
      del_keymap(bufnr, entry[1], entry[2])
    end
  end
end

--- Format a keymap string for display
---@param key string
---@return string
local function format_key(key)
  local inner = key:match("^<(.+)>$")
  if not inner then return key end
  if inner:lower() == "leader" or inner:lower() == "localleader" then return key end

  -- Handle modifiers: C- -> Ctrl-, S- stays as S-
  inner = inner:gsub("^C%-", "Ctrl-")
  return inner
end

--- Build help lines for a section
---@param entries {key: string, desc: string}[]
---@param title string
---@param lines string[]
---@param max_key_width number
local function add_section(entries, title, lines, max_key_width)
  if #entries == 0 then return end
  table.insert(lines, "")
  table.insert(lines, "  " .. title)
  for _, entry in ipairs(entries) do
    local padding = string.rep(" ", max_key_width - #entry.key + 3)
    table.insert(lines, "   " .. entry.key .. padding .. entry.desc)
  end
end

local help_popup = nil

local function close_help()
  if help_popup then
    help_popup:unmount()
    help_popup = nil
  end
end

local function show_help()
  if help_popup then
    close_help()
    return
  end

  local cfg = config.get()
  local km = cfg.keymaps
  local readonly = cfg.codediff.readonly

  local comment_entries = {}
  local nav_entries = {}
  local action_entries = {}

  local function entry(key_name, desc, tbl)
    local key = km[key_name]
    if not is_enabled(key) then return end
    table.insert(tbl, { key = table.concat(vim.tbl_map(format_key, keys_of(key)), " "), desc = desc })
  end

  if readonly then
    entry("readonly_add", "Add comment", comment_entries)
    entry("readonly_edit", "Edit comment", comment_entries)
    entry("readonly_delete", "Delete comment", comment_entries)
    entry("readonly_add_file", "File-level comment", comment_entries)
  else
    entry("add_comment", "Add comment (pick type)", comment_entries)
    entry("add_note", "Add note", comment_entries)
    entry("add_suggestion", "Add suggestion", comment_entries)
    entry("add_issue", "Add issue", comment_entries)
    entry("add_praise", "Add praise", comment_entries)
    entry("add_file_comment", "File comment", comment_entries)
    entry("edit_comment", "Edit comment", comment_entries)
    entry("delete_comment", "Delete comment", comment_entries)
  end

  entry("next_comment", "Next comment", nav_entries)
  entry("prev_comment", "Previous comment", nav_entries)
  entry(readonly and "readonly_toggle_reviewed" or "toggle_reviewed", "Mark file reviewed, go to next", nav_entries)
  entry("toggle_reviewed_stay", "Toggle file reviewed", nav_entries)
  entry("mark_reviewed_next", "Mark file reviewed, go to next unreviewed", nav_entries)
  entry("next_hunk", "Next hunk", nav_entries)
  entry("prev_hunk", "Previous hunk", nav_entries)
  entry("next_file", "Next unreviewed file", nav_entries)
  entry("prev_file", "Previous unreviewed file", nav_entries)
  local ok_cd, cd_config = pcall(require, "codediff.config")
  local view_keys = ok_cd and cd_config.options.keymaps and cd_config.options.keymaps.view or {}
  if is_enabled(view_keys.next_file) and is_enabled(view_keys.prev_file) then
    table.insert(nav_entries, { key = view_keys.next_file .. " " .. view_keys.prev_file, desc = "Next/previous file (all files)" })
  end
  entry("toggle_file_panel", "Toggle file panel", nav_entries)
  entry("list_comments", "List comments", nav_entries)

  entry("forward", "Move a PR review to the PR's new head", action_entries)
  entry("move_draft", "Put the draft picked on the finish screen here", action_entries)
  entry("overview", "PR overview: description and conversation", action_entries)
  entry("thread_open", "Thread or draft on this line", action_entries)
  entry("export_clipboard", "Export to clipboard", action_entries)
  entry("send_sidekick", "Send to sidekick", action_entries)
  entry("clear_comments", "Clear all", action_entries)
  entry("toggle_readonly", "Toggle readonly/edit", action_entries)
  entry("close", "Export & close review", action_entries)
  entry("show_help", "This help", action_entries)
  table.insert(action_entries, { key = "t", desc = "Toggle layout" })
  table.insert(action_entries, { key = "g?", desc = "Codediff help" })

  local all_entries = {}
  vim.list_extend(all_entries, comment_entries)
  vim.list_extend(all_entries, nav_entries)
  vim.list_extend(all_entries, action_entries)

  local max_key_width = 0
  for _, e in ipairs(all_entries) do
    max_key_width = math.max(max_key_width, #e.key)
  end

  local lines = {}
  add_section(comment_entries, "Comments", lines, max_key_width)
  add_section(nav_entries, "Navigation", lines, max_key_width)
  add_section(action_entries, "Actions", lines, max_key_width)
  table.insert(lines, "")

  local max_line_width = 0
  for _, line in ipairs(lines) do
    max_line_width = math.max(max_line_width, #line)
  end

  local width = math.max(max_line_width + 2, 30)
  local height = #lines

  local Popup = require("nui.popup")
  help_popup = Popup({
    position = "50%",
    size = { width = width, height = height },
    border = {
      style = "rounded",
      text = {
        top = " Fathom Keymaps ",
        top_align = "center",
      },
    },
    buf_options = {
      modifiable = false,
      buftype = "nofile",
    },
  })

  help_popup:mount()

  local buf = help_popup.bufnr
  vim.api.nvim_set_option_value("modifiable", true, { buf = buf })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })

  vim.api.nvim_set_current_win(help_popup.winid)

  local map_opts = { noremap = true, nowait = true }
  help_popup:map("n", "?", close_help, map_opts)
  help_popup:map("n", "q", close_help, map_opts)
  help_popup:map("n", "<Esc>", close_help, map_opts)
end

-- Jump to the first hunk of the file in the current diff pane
local function jump_to_first_hunk()
  local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
  if not ok then return end
  local tabpage = vim.api.nvim_get_current_tabpage()
  local session = lifecycle.get_session(tabpage)
  if not session or not session.stored_diff_result then return end
  local diff_result = session.stored_diff_result
  if #diff_result.changes == 0 then return end

  local orig_buf, mod_buf = lifecycle.get_buffers(tabpage)
  local current_buf = vim.api.nvim_get_current_buf()
  if current_buf ~= orig_buf and current_buf ~= mod_buf then return end -- e.g. the file panel
  local is_original = current_buf == orig_buf

  local first_hunk = diff_result.changes[1]
  local target_line = is_original and first_hunk.original.start_line or first_hunk.modified.start_line
  pcall(vim.api.nvim_win_set_cursor, 0, { target_line, 0 })
end

-- File navigation: skip files marked as reviewed. With no marks, use
-- codediff's own navigation (it honours cycle_next_file).
---@param direction "next"|"prev"
---@return fun()
local function navigate(direction)
  return function()
    local explorer_obj = hooks.get_explorer(vim.api.nvim_get_current_tabpage())
    if not explorer_obj then return end
    local handled, moved = reviewed.skip_to_unreviewed(explorer_obj, direction)
    if not handled then
      require("codediff.ui.explorer")["navigate_" .. direction](explorer_obj)
      moved = true
    end
    if moved then
      vim.defer_fn(jump_to_first_hunk, 100)
    end
  end
end

---@param bufnr number
local function set_buffer_keymaps(bufnr)
  -- Clear existing keymaps first
  clear_buffer_keymaps(bufnr)

  local cfg = config.get()
  local km = cfg.keymaps
  local readonly = cfg.codediff.readonly
  local mapped = {}

  local function set(keys, rhs, desc)
    for _, lhs in ipairs(keys_of(keys)) do
      vim.keymap.set("n", lhs, rhs, { buffer = bufnr, noremap = true, silent = true, nowait = true, desc = desc })
      table.insert(mapped, { "n", lhs })
    end
  end

  local function set_visual(keys, rhs, desc)
    for _, lhs in ipairs(keys_of(keys)) do
      vim.keymap.set("x", lhs, rhs, { buffer = bufnr, noremap = true, silent = true, nowait = true, desc = desc })
      table.insert(mapped, { "x", lhs })
    end
  end

  local function toggle_reviewed()
    local explorer_obj = hooks.get_explorer(vim.api.nvim_get_current_tabpage())
    if explorer_obj and reviewed.toggle_current(explorer_obj) then
      vim.defer_fn(jump_to_first_hunk, 100)
    end
  end

  set(km.toggle_reviewed_stay, function()
    local explorer_obj = hooks.get_explorer(vim.api.nvim_get_current_tabpage())
    if explorer_obj then
      reviewed.toggle_current(explorer_obj, { stay = true })
    end
  end, "Toggle file reviewed")
  set(km.mark_reviewed_next, function()
    local explorer_obj = hooks.get_explorer(vim.api.nvim_get_current_tabpage())
    if explorer_obj and reviewed.toggle_current(explorer_obj, { mark_only = true }) then
      vim.defer_fn(jump_to_first_hunk, 100)
    end
  end, "Mark file reviewed, go to next unreviewed")

  if readonly then
    -- READONLY MODE: Full review keymaps
    set(km.readonly_add, function() comments.add_with_menu() end, "Add comment (pick type)")
    set_visual(km.readonly_add, ":<C-u>lua require('fathom.comments').add_for_range()<CR>", "Add comment for selection")
    set(km.readonly_add_file, function() comments.file_comment() end, "File comment")
    set(km.readonly_delete, function() comments.delete_at_cursor() end, "Delete comment")
    set(km.readonly_edit, function() require("fathom.ui.thread").edit_at_cursor() end, "Edit comment")
    set(km.readonly_toggle_reviewed, toggle_reviewed, "Toggle file reviewed")
    set(km.list_comments, function() comments.list() end, "List all comments")
    set(km.export_clipboard, function() export.to_clipboard() end, "Export to clipboard")
    set(km.send_sidekick, function() export.to_sidekick() end, "Send to sidekick")
    set(km.clear_comments, function() require("fathom").clear() end, "Clear all comments")
    -- In a PR review, drafts and threads across files; else this file's comments.
    set(km.next_comment, function()
      if not require("fathom.ui.thread").navigate(1) then comments.goto_next() end
    end, "Next comment")
    set(km.prev_comment, function()
      if not require("fathom.ui.thread").navigate(-1) then comments.goto_prev() end
    end, "Previous comment")
  else
    -- EDIT MODE: Typed add keymaps with visual mode support
    set(km.add_comment, function() comments.add_with_menu() end, "Add comment (pick type)")
    set_visual(km.add_comment, ":<C-u>lua require('fathom.comments').add_for_range()<CR>", "Add comment for selection")
    set(km.add_note, function() comments.add_at_cursor("note") end, "Add note")
    set_visual(km.add_note, ":<C-u>lua require('fathom.comments').add_for_range('note')<CR>", "Add note for selection")
    set(km.add_suggestion, function() comments.add_at_cursor("suggestion") end, "Add suggestion")
    set_visual(km.add_suggestion, ":<C-u>lua require('fathom.comments').add_for_range('suggestion')<CR>", "Add suggestion for selection")
    set(km.add_issue, function() comments.add_at_cursor("issue") end, "Add issue")
    set_visual(km.add_issue, ":<C-u>lua require('fathom.comments').add_for_range('issue')<CR>", "Add issue for selection")
    set(km.add_praise, function() comments.add_at_cursor("praise") end, "Add praise")
    set_visual(km.add_praise, ":<C-u>lua require('fathom.comments').add_for_range('praise')<CR>", "Add praise for selection")
    set(km.add_file_comment, function() comments.file_comment() end, "File comment")
    set(km.delete_comment, function() comments.delete_at_cursor() end, "Delete comment")
    set(km.edit_comment, function() require("fathom.ui.thread").edit_at_cursor() end, "Edit comment")
    set(km.toggle_reviewed, toggle_reviewed, "Toggle file reviewed")
  end

  -- Navigation and close - available in both modes (or edit mode only for nav)
  set(km.next_hunk, function() require("codediff").next_hunk() end, "Next hunk")
  set(km.prev_hunk, function() require("codediff").prev_hunk() end, "Previous hunk")
  set(km.next_file, navigate("next"), "Next file")
  set(km.prev_file, navigate("prev"), "Previous file")
  set(km.toggle_file_panel, function()
    local tabpage = vim.api.nvim_get_current_tabpage()
    local explorer_obj = hooks.get_explorer(tabpage)
    if explorer_obj then
      require("codediff.ui.explorer").toggle_visibility(explorer_obj)
    end
  end, "Toggle file panel")
  set(km.forward, function() require("fathom.pr").forward() end, "Move the review to the PR's new head")
  set(km.move_draft, function() require("fathom.pr").draft_move() end, "Put the picked draft on this line")
  set_visual(km.move_draft, function()
    local first, last = vim.fn.line("v"), vim.fn.line(".")
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
    require("fathom.pr").draft_move({ first, last })
  end, "Put the picked draft on these lines")
  set(km.overview, function() require("fathom.ui.overview").open() end, "Open the PR overview")
  set(km.thread_open, function() require("fathom.ui.thread").open() end, "Open the thread on this line")
  set(km.close, function() require("fathom").close() end, "Close")
  set(km.toggle_readonly, function() require("fathom").toggle_readonly() end, "Toggle readonly mode")
  set(km.show_help, show_help, "Show help")

  keymapped_buffers[bufnr] = mapped
end

---The file on the explorer row under the cursor, or nil on a group or directory row.
---@param explorer table
---@return table|nil
local function explorer_cursor_file(explorer)
  local node = explorer.tree:get_node()
  if not node or not node.data or not node.data.path or node.data.type == "group" or node.data.type == "directory" then
    return nil
  end
  return node.data
end

---Reviewed marks on the file panel act on the row under the cursor.
---@param explorer table
local function set_explorer_keymaps(explorer)
  local bufnr = explorer.bufnr
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then return end
  clear_buffer_keymaps(bufnr)

  local km = config.get().keymaps
  local mapped = {}
  local function set(keys, opts, desc)
    for _, lhs in ipairs(keys_of(keys)) do
      vim.keymap.set("n", lhs, function()
        local file = explorer_cursor_file(explorer)
        if file then
          reviewed.toggle_current(explorer, vim.tbl_extend("force", opts, { file = file }))
        end
      end, { buffer = bufnr, noremap = true, silent = true, nowait = true, desc = desc })
      table.insert(mapped, { "n", lhs })
    end
  end

  set(km.toggle_reviewed_stay, { stay = true }, "Toggle file reviewed")
  set(km.mark_reviewed_next, { mark_only = true }, "Mark file reviewed, go to next unreviewed")

  -- File navigation works from the panel too, unless codediff uses the key there.
  local function set_navigation(keys, direction, desc)
    for _, lhs in ipairs(keys_of(keys)) do
      local existing = vim.api.nvim_buf_call(bufnr, function()
        return vim.fn.maparg(lhs, "n", false, true)
      end)
      if existing.buffer ~= 1 then
        vim.keymap.set("n", lhs, navigate(direction), { buffer = bufnr, noremap = true, silent = true, nowait = true, desc = desc })
        table.insert(mapped, { "n", lhs })
      end
    end
  end
  set_navigation(km.next_file, "next", "Next file")
  set_navigation(km.prev_file, "prev", "Previous file")

  keymapped_buffers[bufnr] = mapped
end

-- Autocmd group for keymaps
local augroup = nil

---Put the review keymaps on a diff buffer, once codediff has registered it
---(see hooks.when_diff_buffer). Ends when the keymaps are set up again or
---torn down meanwhile.
---@param tabpage number
---@param bufnr number
local function attach(tabpage, bufnr)
  local group = augroup
  hooks.when_diff_buffer(tabpage, bufnr, function()
    set_buffer_keymaps(bufnr)
  end, function()
    return augroup == group
  end)
end

---@param tabpage number
function M.setup_keymaps(tabpage)
  local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
  if not ok then
    vim.notify("codediff.ui.lifecycle not available", vim.log.levels.WARN, { title = "fathom.nvim" })
    return
  end

  -- Clear old autocmds
  if augroup then
    vim.api.nvim_del_augroup_by_id(augroup)
  end
  augroup = vim.api.nvim_create_augroup("fathom_keymaps", { clear = true })

  -- Clear keymaps from all tracked buffers
  for bufnr in pairs(keymapped_buffers) do
    clear_buffer_keymaps(bufnr)
  end
  keymapped_buffers = {}

  -- Set keymaps on both diff buffers, and on whatever the diff windows show
  -- (a file switch in flight). The current buffer may be the explorer
  -- (session setup runs before focus lands on the diff), so don't use that.
  local orig_buf, mod_buf = lifecycle.get_buffers(tabpage)
  local buffers = { orig_buf, mod_buf }
  for _, win in ipairs(hooks.diff_windows(tabpage)) do
    table.insert(buffers, vim.api.nvim_win_get_buf(win))
  end
  local seen = {}
  for _, bufnr in pairs(buffers) do
    if bufnr and not seen[bufnr] then
      seen[bufnr] = true
      attach(tabpage, bufnr)
    end
  end

  local explorer_obj = hooks.get_explorer(tabpage)
  if explorer_obj then
    set_explorer_keymaps(explorer_obj)
  end

  -- Apply keymaps to diff buffers as they are entered or swapped into a diff
  -- window. BufWinEnter covers the pane the cursor isn't in. Floating
  -- windows (popups) and the explorer are never diff windows.
  vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter" }, {
    group = augroup,
    callback = function(ev)
      if vim.api.nvim_get_current_tabpage() ~= tabpage then return end
      attach(tabpage, ev.buf)
    end,
  })
end

-- Clear keymaps from all tracked buffers
function M.clear_keymaps()
  for bufnr in pairs(keymapped_buffers) do
    clear_buffer_keymaps(bufnr)
  end
  keymapped_buffers = {}
end

-- Cleanup augroup when session closes
function M.cleanup()
  if augroup then
    vim.api.nvim_del_augroup_by_id(augroup)
    augroup = nil
  end
  close_help()
  M.clear_keymaps()
end

M.jump_to_first_hunk = jump_to_first_hunk

M._test = {
  format_key = format_key,
  keys_of = keys_of,
  add_section = add_section,
  is_enabled = is_enabled,
}

return M
