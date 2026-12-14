-- What fathom draws on codediff's file panel: on each file row its hunk
-- counts and reviewed check mark (and, with a review focus, the core marker
-- and intent); in the winbar the group header, the open file's intent and
-- the reviewed count. codediff reads its formatters on every render, so
-- fathom wraps them; its setup replaces the options, so they are wrapped
-- again for each review.
local M = {}

local diff_tab = require("fathom.diff_tab")
local focus = require("fathom.focus")
local frame = require("fathom.ui.frame")

local CHECK_MARK = "✓ "
local CORE_MARKER = "▎"

---Redraw the panel when it shows.
---@param explorer table
function M.redraw(explorer)
  if explorer.is_hidden or not explorer.bufnr or not vim.api.nvim_buf_is_valid(explorer.bufnr) then
    return
  end
  explorer.tree:render()
end

---The panel of the review shown now.
---@return table|nil
local function explorer_current()
  local tabpage = diff_tab.current()
  if not tabpage then
    return nil
  end
  return diff_tab.explorer(tabpage)
end

---"+1 ~2 -1 ": the file's added, changed and removed hunks, colored as
---gitsigns colors them; counts of zero are left out.
---@param counts { added: integer, changed: integer, removed: integer }
---@return { text: string, hl: string }[]
function M.hunk_segments(counts)
  local segments = {}
  local kinds = {
    { count = counts.added, sign = "+", hl = "Added" },
    { count = counts.changed, sign = "~", hl = "Changed" },
    { count = counts.removed, sign = "-", hl = "Removed" },
  }
  for _, kind in ipairs(kinds) do
    if kind.count > 0 then
      table.insert(segments, { text = kind.sign .. kind.count .. " ", hl = kind.hl })
    end
  end
  return segments
end

---@param text string
---@return string text with % doubled, for a 'winbar'
local function statusline_escape(text)
  return (text:gsub("%%", "%%%%"))
end

---`text` within `width` cells, cut with an ellipsis; "" when fewer than 8
---cells are left, too few to say anything.
---@param text string
---@param width integer
---@return string
function M.text_fit(text, width)
  if frame.text_width(text) <= width then
    return text
  end
  if width < 8 then
    return ""
  end
  local cut = frame.text_truncate(text, width)
  return (cut:gsub("%s+…$", "…"))
end

---The file row's layout with fathom's segments added.
---@param explorer table
---@param context table the row: path, group, status
---@param layout table codediff's layout for the row
---@return table
local function file_row_layout(explorer, context, layout)
  layout = vim.tbl_extend("force", {}, layout)
  local reviewed = require("fathom.reviewed").file_is_reviewed(explorer, context)
  local right = { { segments = { { text = reviewed and CHECK_MARK or "  ", hl = "FathomReviewed" } } } }
  local counts = require("fathom.hunks").for_file(explorer, context)
  if counts then
    table.insert(right, 1, { segments = M.hunk_segments(counts), truncate_priority = 3 })
  end
  layout.right = vim.list_extend(right, layout.right or {})

  if not focus.active(explorer) then
    return layout
  end
  local entry = focus.entry(explorer, context.path)
  local marker = { segments = { { text = entry and entry.core and CORE_MARKER or " ", hl = "FathomFocusCore" } } }
  layout.left = vim.list_extend({ marker }, layout.left or {})
  if entry and entry.intent then
    -- The intent gives way first, before the name and the directory.
    table.insert(layout.left, { segments = { { text = "  " .. entry.intent, hl = "FathomFocusIntent" } }, truncate_priority = 0 })
  end
  return layout
end

---Keep the first row (a group header) scrolled out of view while the winbar
---shows it.
---@param explorer table
local function group_row_hide(explorer)
  local win = explorer.winid
  if not win or not vim.api.nvim_win_is_valid(win) or vim.wo[win].winbar == "" then
    return
  end
  local node = explorer.tree and explorer.tree:get_node(1)
  local is_group = node and node.data and node.data.type == "group"
  if not is_group or vim.api.nvim_buf_line_count(explorer.bufnr) < 2 then
    return
  end
  vim.wo[win].scrolloff = 0
  vim.api.nvim_win_call(win, function()
    local view = vim.fn.winsaveview()
    if view.topline > 1 and view.lnum > 1 then
      return
    end
    view.topline = math.max(view.topline, 2)
    view.lnum = math.max(view.lnum, 2)
    vim.fn.winrestview(view)
  end)
end

---@class fathom.PanelGroup
---@field name string
---@field layout table codediff's layout of the group row
---@field files table[]

---Set the winbar: the group headers, the open file's intent between them and
---the count, and reviewed/total on the right above the check marks.
---@param explorer table
---@param groups fathom.PanelGroup[]
local function winbar_set(explorer, groups)
  local win = explorer.winid
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  local reviewed = require("fathom.reviewed")
  local parts, header_width, files_reviewed, files_total = {}, 0, 0, 0
  for _, group in ipairs(groups) do
    if #group.files > 0 or #groups == 1 then
      for _, region in ipairs(group.layout.left or {}) do
        for _, segment in ipairs(region.segments or {}) do
          table.insert(parts, "%#" .. (segment.hl or "WinBar") .. "#" .. statusline_escape(segment.text))
          header_width = header_width + frame.text_width(segment.text)
        end
      end
    end
    for _, file in ipairs(group.files) do
      files_total = files_total + 1
      if reviewed.file_is_reviewed(explorer, file) then
        files_reviewed = files_reviewed + 1
      end
    end
  end

  -- After the check mark: a space, the status letter, then its margin.
  local ok, codediff_config = pcall(require, "codediff.config")
  local margin = ok and codediff_config.options.explorer.status_right_margin or 1
  local count = files_reviewed .. "/" .. files_total
  local entry = focus.entry(explorer, explorer.data.current_file_path)
  if entry and entry.intent then
    local label = entry.core and "Core" or "Peripheral"
    local room = vim.api.nvim_win_get_width(win) - header_width - #count - 2 - margin - #label - 5
    local intent = M.text_fit(entry.intent, room)
    if intent ~= "" then
      table.insert(parts, "%#WinBar# │ %#FathomFocusCore#" .. label .. "%#WinBar# " .. statusline_escape(intent))
    end
  end
  table.insert(parts, "%=%#FathomReviewed#" .. count .. "%#WinBar#" .. string.rep(" ", 2 + margin))

  local winbar = table.concat(parts)
  -- Setting the winbar renders the panel again, which comes back here.
  if vim.wo[win].winbar ~= winbar then
    vim.wo[win].winbar = winbar
  end
  group_row_hide(explorer)
end

---@type fathom.PanelGroup[]|nil group rows of the render in progress
local groups_pending = nil

---Note a group row; once the render is over, pin every group noted in the
---winbar. Several renders may run first: each group is kept once.
---@param explorer table
---@param group fathom.PanelGroup
local function group_pin(explorer, group)
  if not groups_pending then
    groups_pending = {}
    vim.schedule(function()
      local groups = groups_pending or {}
      groups_pending = nil
      winbar_set(explorer, groups)
    end)
  end
  for _, pending in ipairs(groups_pending) do
    if pending.name == group.name then
      pending.layout, pending.files = group.layout, group.files
      return
    end
  end
  table.insert(groups_pending, group)
end

---@type fun(context: table): table|nil the file formatter fathom installed
local formatter_file = nil
---@type fun(context: table): table|nil the group formatter fathom installed
local formatter_group = nil

---Wrap codediff's file and group formatters, unless fathom's are still in place.
local function formatters_install()
  local ok_config, codediff_config = pcall(require, "codediff.config")
  local ok_defaults, formatters_default = pcall(require, "codediff.ui.explorer.formatters")
  if not ok_config or not ok_defaults then
    return
  end
  local options = codediff_config.options and codediff_config.options.explorer
  if not options then
    return
  end
  options.formatters = options.formatters or {}
  local formatters = options.formatters

  if not formatter_file or formatters.file ~= formatter_file then
    local formatter_inner = formatters.file or formatters_default.file
    formatter_file = function(context)
      local layout = formatter_inner(context)
      local explorer = explorer_current()
      if not explorer then
        return layout
      end
      return file_row_layout(explorer, context, layout)
    end
    formatters.file = formatter_file
  end

  if not formatter_group or formatters.group ~= formatter_group then
    local formatter_inner = formatters.group or formatters_default.group
    formatter_group = function(context)
      local layout = formatter_inner(context)
      local explorer = explorer_current()
      if explorer then
        group_pin(explorer, { name = context.name, layout = layout, files = context.files or {} })
      end
      return layout
    end
    formatters.group = formatter_group
  end
end

local header_augroup = vim.api.nvim_create_augroup("fathom_panel_header", { clear = true })

---Hide the group row again whenever the panel's cursor or any view moves.
---@param explorer table
local function group_row_keep_hidden(explorer)
  vim.api.nvim_clear_autocmds({ group = header_augroup })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = header_augroup,
    buffer = explorer.bufnr,
    callback = function()
      group_row_hide(explorer)
    end,
  })
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = header_augroup,
    callback = function()
      group_row_hide(explorer)
    end,
  })
end

---Decorate the panel of the review on `tabpage`. It rendered once already,
---before the formatters were in place, so it is drawn again; then the
---review opens on its first file not reviewed.
---@param tabpage integer
function M.attach(tabpage)
  formatters_install()
  local reviewed = require("fathom.reviewed")
  reviewed.writes_follow(tabpage)
  local explorer = diff_tab.explorer(tabpage)
  if not explorer then
    return
  end
  local reordered = focus.attach(explorer)
  M.redraw(explorer)
  group_row_keep_hidden(explorer)
  reviewed.resume(explorer, reordered)
end

return M
