-- The compose float for a draft: a row of type chips above a markdown buffer
-- for the text. It is a file-like buffer: :w keeps the text, :wq (or :q
-- after :w) saves the draft, :q! drops it, and :q on unwritten text is
-- refused (E37). popup_submit saves at once; popup_cycle_type moves between
-- the types. A window of fathom's own, so plain keys are fine in it.
local M = {}

local config = require("fathom.config")

local namespace = vim.api.nvim_create_namespace("fathom_popup")

-- The box when there are no diff panes to center it over.
M.WIDTH_DEFAULT = 60
M.HEIGHT_DEFAULT = 12
-- Rows of the type window, borders included.
local TYPE_ROWS = 3

---@type integer how many compose buffers were made, for unique names
local compose_count = 0

---@class fathom.ComposeBox
---@field row integer
---@field col integer
---@field width integer
---@field height integer outer size, borders included

---Where the box goes: centered over both diff panes in a review tab, wider
---than one pane; else centered in the editor.
---@return fathom.ComposeBox
function M.box_place()
  local diff_tab = require("fathom.diff_tab")
  local tabpage = vim.api.nvim_get_current_tabpage()
  local windows = diff_tab.session(tabpage) and diff_tab.diff_windows(tabpage) or {}
  if #windows == 0 then
    return {
      row = math.floor((vim.o.lines - M.HEIGHT_DEFAULT) / 2),
      col = math.floor((vim.o.columns - M.WIDTH_DEFAULT) / 2),
      width = M.WIDTH_DEFAULT,
      height = M.HEIGHT_DEFAULT,
    }
  end

  local span_top, span_left, span_bottom, span_right = math.huge, math.huge, 0, 0
  for _, win in ipairs(windows) do
    local position = vim.api.nvim_win_get_position(win)
    span_top = math.min(span_top, position[1])
    span_left = math.min(span_left, position[2])
    span_bottom = math.max(span_bottom, position[1] + vim.api.nvim_win_get_height(win))
    span_right = math.max(span_right, position[2] + vim.api.nvim_win_get_width(win))
  end
  local span_width, span_height = span_right - span_left, span_bottom - span_top
  local width = math.min(span_width, math.max(M.WIDTH_DEFAULT, math.floor(span_width * 0.7)))
  local height = math.min(M.HEIGHT_DEFAULT, span_height)
  return {
    row = span_top + math.floor((span_height - height) / 2),
    col = span_left + math.floor((span_width - width) / 2),
    width = width,
    height = height,
  }
end

---The chip of the chosen type: the type's color as its background.
---@param type_hl string
---@return string group
local function chip_chosen_hl(type_hl)
  local group = type_hl .. "Selected"
  local type_fg = vim.api.nvim_get_hl(0, { name = type_hl, link = false }).fg
  if not type_fg then
    vim.api.nvim_set_hl(0, group, { reverse = true, bold = true })
    return group
  end
  local normal_bg = vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg
  vim.api.nvim_set_hl(0, group, { fg = normal_bg or 0, bg = type_fg, bold = true })
  return group
end

---@class fathom.ComposeChip
---@field col_start integer
---@field col_end integer
---@field hl string|nil
---@field chosen boolean

---The chips line: " icon Name " per type, one space apart.
---@param type_names string[]
---@param type_chosen integer index into type_names
---@return string line
---@return fathom.ComposeChip[] chips
function M.chips_line(type_names, type_chosen)
  local comment_types = config.get().comment_types
  local parts, chips, col = {}, {}, 0
  for index, name in ipairs(type_names) do
    local info = comment_types[name]
    local chip = " " .. (info and info.icon or "") .. " " .. (info and info.name or name) .. " "
    table.insert(chips, { col_start = col, col_end = col + #chip, hl = info and info.hl, chosen = index == type_chosen })
    table.insert(parts, chip)
    col = col + #chip + 1
  end
  return table.concat(parts, " "), chips
end

---@param box fathom.ComposeBox
---@param row_offset integer
---@param rows integer outer rows
---@param title string
---@param enter boolean
---@param buf integer
---@return integer win
local function window_open(box, row_offset, rows, title, enter, buf)
  return vim.api.nvim_open_win(buf, enter, {
    relative = "editor",
    row = box.row + row_offset,
    col = box.col,
    width = math.max(1, box.width - 2),
    height = math.max(1, rows - 2),
    style = "minimal",
    border = "rounded",
    title = " " .. title .. " ",
    title_pos = "center",
    zindex = 60,
  })
end

---Open the compose float. `on_done` gets the type and the text (trailing
---whitespace dropped), or nil and nil when it was cancelled or left empty.
---@param type_initial string|nil the type chosen at first; default the first of comment_order
---@param text_initial string|nil
---@param on_done fun(comment_type: string|nil, text: string|nil)
function M.open(type_initial, text_initial, on_done)
  local cfg = config.get()
  local type_names = cfg.comment_order
  local type_chosen = 1
  for index, name in ipairs(type_names) do
    if name == type_initial then
      type_chosen = index
      break
    end
  end

  local win_previous = vim.api.nvim_get_current_win()
  local box = M.box_place()

  local type_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[type_buf].bufhidden = "wipe"
  local text_buf = vim.api.nvim_create_buf(false, true)
  compose_count = compose_count + 1
  vim.api.nvim_buf_set_name(text_buf, "fathom://comment/" .. compose_count)
  vim.bo[text_buf].buftype = "acwrite"
  -- With 'hidden', :q would otherwise hide a modified buffer without a word.
  vim.bo[text_buf].bufhidden = "wipe"
  vim.bo[text_buf].swapfile = false
  if text_initial and text_initial ~= "" then
    vim.api.nvim_buf_set_lines(text_buf, 0, -1, false, vim.split(text_initial, "\n"))
  end
  vim.bo[text_buf].modified = false

  local type_win = window_open(box, 0, TYPE_ROWS, "Type", false, type_buf)
  local text_win = window_open(box, TYPE_ROWS, math.max(box.height - TYPE_ROWS, 3), "Comment", true, text_buf)

  local function types_paint()
    local line, chips = M.chips_line(type_names, type_chosen)
    vim.bo[type_buf].modifiable = true
    vim.api.nvim_buf_set_lines(type_buf, 0, -1, false, { line })
    vim.bo[type_buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(type_buf, namespace, 0, -1)
    for _, chip in ipairs(chips) do
      if chip.hl then
        local hl = chip.chosen and chip_chosen_hl(chip.hl) or chip.hl
        vim.api.nvim_buf_set_extmark(type_buf, namespace, 0, chip.col_start, { end_col = chip.col_end, hl_group = hl })
      end
    end
    -- Both borders take the chosen type's color.
    local info = cfg.comment_types[type_names[type_chosen]]
    local border_hl = info and info.hl or "FloatBorder"
    local winhighlight = "Normal:Normal,FloatBorder:" .. border_hl .. ",FloatTitle:" .. border_hl
    for _, win in ipairs({ type_win, text_win }) do
      if vim.api.nvim_win_is_valid(win) then
        vim.wo[win].winhighlight = winhighlight
      end
    end
  end

  local finished = false
  ---@type string|nil the text as of the last :w
  local text_written = nil

  local function text_read()
    local text = table.concat(vim.api.nvim_buf_get_lines(text_buf, 0, -1, false), "\n")
    return (text:gsub("%s+$", ""))
  end

  ---@param text string|nil nil: cancelled
  local function finish(text)
    if finished then
      return
    end
    finished = true
    for _, win in ipairs({ text_win, type_win }) do
      if vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
    if text and text ~= "" then
      on_done(type_names[type_chosen], text)
    else
      on_done(nil, nil)
    end
    vim.defer_fn(function()
      if vim.api.nvim_win_is_valid(win_previous) then
        vim.api.nvim_set_current_win(win_previous)
      end
      vim.cmd("stopinsert")
    end, 10)
  end

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = text_buf,
    callback = function()
      text_written = text_read()
      vim.bo[text_buf].modified = false
    end,
  })
  -- :wq, :q after :w, :q!, or either window closed some other way.
  for _, win in ipairs({ text_win, type_win }) do
    vim.api.nvim_create_autocmd("WinClosed", {
      pattern = tostring(win),
      once = true,
      callback = function()
        vim.schedule(function()
          finish(text_written)
        end)
      end,
    })
  end

  types_paint()
  -- After the window has the cursor, so FileType autocmds (setlocal spell)
  -- apply to it.
  vim.bo[text_buf].filetype = "markdown"
  vim.wo[text_win].wrap = true
  vim.wo[text_win].linebreak = true
  vim.cmd("startinsert")

  local function type_step(delta)
    return function()
      type_chosen = (type_chosen - 1 + delta) % #type_names + 1
      types_paint()
    end
  end
  local function map(modes, key, fn)
    for _, lhs in ipairs(config.keys(key)) do
      vim.keymap.set(modes, lhs, fn, { buffer = text_buf })
    end
  end
  map({ "i", "n" }, cfg.keymaps.popup_cycle_type, type_step(1))
  map({ "i", "n" }, cfg.keymaps.popup_cycle_type_prev, type_step(-1))
  map({ "i", "n" }, cfg.keymaps.popup_submit, function()
    finish(text_read())
  end)
  map("n", "<Esc>", function()
    finish(nil)
  end)
  map("n", cfg.keymaps.popup_cancel, function()
    finish(nil)
  end)
end

return M
