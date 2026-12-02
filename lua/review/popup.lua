local M = {}

local config = require("review.config")

local ns = vim.api.nvim_create_namespace("review_popup")
local buffer_count = 0

---Centered over the diff panes in a codediff tab, else centered in the editor.
local function placement()
  local width, height = 60, 12
  local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
  local session = ok and lifecycle.get_session(vim.api.nvim_get_current_tabpage())
  local wins = {}
  for _, win in ipairs(session and { session.original_win, session.modified_win } or {}) do
    if win and vim.api.nvim_win_is_valid(win) then
      table.insert(wins, win)
    end
  end
  if #wins == 0 then
    return { relative = "editor", position = "50%", size = { width = width, height = height } }
  end

  local top, left, bottom, right = math.huge, math.huge, 0, 0
  for _, win in ipairs(wins) do
    local pos = vim.api.nvim_win_get_position(win)
    top, left = math.min(top, pos[1]), math.min(left, pos[2])
    bottom = math.max(bottom, pos[1] + vim.api.nvim_win_get_height(win))
    right = math.max(right, pos[2] + vim.api.nvim_win_get_width(win))
  end
  width = math.min(right - left, math.max(width, math.floor((right - left) * 0.7)))
  height = math.min(height, bottom - top)
  return {
    relative = "editor",
    position = {
      row = top + math.floor((bottom - top - height) / 2),
      col = left + math.floor((right - left - width) / 2),
    },
    size = { width = width, height = height },
  }
end

---The selected type's chip: its color as the background.
---@param type_hl string
---@return string
local function selected_hl(type_hl)
  local name = type_hl .. "Selected"
  local fg = vim.api.nvim_get_hl(0, { name = type_hl, link = false }).fg
  if not fg then
    vim.api.nvim_set_hl(0, name, { reverse = true, bold = true })
    return name
  end
  local bg = vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg
  vim.api.nvim_set_hl(0, name, { fg = bg or 0, bg = fg, bold = true })
  return name
end

---@param initial_type? "note"|"suggestion"|"issue"|"praise"|"question"
---@param initial_text? string
---@param callback fun(comment_type: string|nil, text: string|nil)
function M.open(initial_type, initial_text, callback)
  local ok_popup, Popup = pcall(require, "nui.popup")
  local ok_layout, Layout = pcall(require, "nui.layout")

  if not (ok_popup and ok_layout) then
    vim.notify("nui.nvim is required for comment input", vim.log.levels.ERROR, { title = "review.nvim" })
    callback(nil, nil)
    return
  end

  -- Save current window to restore focus later
  local prev_win = vim.api.nvim_get_current_win()

  local function restore_focus()
    vim.defer_fn(function()
      if prev_win and vim.api.nvim_win_is_valid(prev_win) then
        vim.api.nvim_set_current_win(prev_win)
      end
      vim.cmd("stopinsert")
    end, 10)
  end

  local cfg = config.get()
  local type_keys = cfg.comment_order
  local current_type_idx = 1


  -- Find initial type index
  if initial_type then
    for i, key in ipairs(type_keys) do
      if key == initial_type then
        current_type_idx = i
        break
      end
    end
  end

  -- Type selector popup (top)
  local type_popup = Popup({
    border = {
      style = "rounded",
      text = {
        top = " Type ",
        top_align = "center",
      },
    },
    win_options = {
      winhighlight = "Normal:Normal,FloatBorder:FloatBorder",
    },
  })

  -- Text input popup (bottom) - using Popup for multi-line support
  local text_popup = Popup({
    border = {
      style = "rounded",
      text = {
        top = " Comment ",
        top_align = "center",
      },
    },
    win_options = {
      winhighlight = "Normal:Normal,FloatBorder:FloatBorder",
    },
    buf_options = {
      modifiable = true,
      readonly = false,
    },
  })

  local layout = Layout(
    placement(),
    Layout.Box({
      Layout.Box(type_popup, { size = 3 }),
      Layout.Box(text_popup, { grow = 1 }),
    }, { dir = "col" })
  )

  local function render_types()
    local line, chips = "", {}
    for i, key in ipairs(type_keys) do
      local info = cfg.comment_types[key]
      local icon = info and info.icon or ""
      local name = info and info.name or key
      local chip = string.format(" %s %s ", icon, name)
      table.insert(chips, { start = #line, finish = #line + #chip, hl = info and info.hl, selected = i == current_type_idx })
      line = line .. chip .. (i < #type_keys and " " or "")
    end
    vim.api.nvim_set_option_value("modifiable", true, { buf = type_popup.bufnr })
    vim.api.nvim_buf_set_lines(type_popup.bufnr, 0, -1, false, { line })
    vim.api.nvim_set_option_value("modifiable", false, { buf = type_popup.bufnr })

    vim.api.nvim_buf_clear_namespace(type_popup.bufnr, ns, 0, -1)
    for _, chip in ipairs(chips) do
      if chip.hl then
        vim.api.nvim_buf_set_extmark(type_popup.bufnr, ns, 0, chip.start, {
          end_col = chip.finish,
          hl_group = chip.selected and selected_hl(chip.hl) or chip.hl,
        })
      end
    end

    -- Borders take the selected type's color
    local info = cfg.comment_types[type_keys[current_type_idx]]
    local border_hl = info and info.hl or "FloatBorder"
    for _, popup in ipairs({ type_popup, text_popup }) do
      if popup.winid and vim.api.nvim_win_is_valid(popup.winid) then
        vim.wo[popup.winid].winhighlight = string.format("Normal:Normal,FloatBorder:%s,FloatTitle:%s", border_hl, border_hl)
      end
    end
  end

  local function cycle_type(step)
    return function()
      current_type_idx = (current_type_idx - 1 + step) % #type_keys + 1
      render_types()
    end
  end

  local function get_text()
    local lines = vim.api.nvim_buf_get_lines(text_popup.bufnr, 0, -1, false)
    local text = table.concat(lines, "\n")
    -- Trim trailing whitespace/newlines
    text = text:gsub("%s+$", "")
    return text
  end

  -- Text from the last :w, used when :wq closes the window first
  local done, written_text = false, nil

  ---@param text? string
  local function submit(text)
    if done then return end
    done = true
    text = text or get_text()
    pcall(function() layout:unmount() end)
    if text and text ~= "" then
      callback(type_keys[current_type_idx], text)
    else
      callback(nil, nil)
    end
    restore_focus()
  end

  local function close()
    if done then return end
    done = true
    pcall(function() layout:unmount() end)
    callback(nil, nil)
    restore_focus()
  end

  layout:mount()
  render_types()

  -- Set initial text if provided
  if initial_text and initial_text ~= "" then
    local lines = vim.split(initial_text, "\n")
    vim.api.nvim_buf_set_lines(text_popup.bufnr, 0, -1, false, lines)
  end

  -- :w stores the text, :wq submits it, :q! cancels; :q on unwritten text is refused (E37)
  local bufnr = text_popup.bufnr
  buffer_count = buffer_count + 1
  vim.bo[bufnr].buftype = "acwrite"
  vim.bo[bufnr].bufhidden = "wipe" -- with 'hidden', :q would close a modified buffer silently
  -- nui unmounts on QuitPre, before :q checks for unwritten text
  for _, au in ipairs(vim.api.nvim_get_autocmds({ event = "QuitPre", buffer = bufnr })) do
    vim.api.nvim_del_autocmd(au.id)
  end
  vim.api.nvim_buf_set_name(bufnr, "review://comment/" .. buffer_count)
  vim.bo[bufnr].modified = false
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = bufnr,
    callback = function()
      written_text = get_text()
      vim.bo[bufnr].modified = false
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(text_popup.winid),
    once = true,
    callback = function()
      vim.schedule(function()
        if written_text then
          submit(written_text)
        else
          close()
        end
      end)
    end,
  })

  -- Focus the text popup and enter insert mode
  vim.api.nvim_set_current_win(text_popup.winid)
  -- Set after focusing so FileType autocmds (setlocal spell...) apply to this window
  vim.bo[text_popup.bufnr].filetype = "markdown"
  vim.wo[text_popup.winid].wrap = true
  vim.wo[text_popup.winid].linebreak = true
  vim.cmd("startinsert")

  local km = cfg.keymaps

  -- Cycle types
  if km.popup_cycle_type then
    vim.keymap.set({ "i", "n" }, km.popup_cycle_type, cycle_type(1), { buffer = text_popup.bufnr, noremap = true })
  end
  if km.popup_cycle_type_prev then
    vim.keymap.set({ "i", "n" }, km.popup_cycle_type_prev, cycle_type(-1), { buffer = text_popup.bufnr, noremap = true })
  end

  -- Submit (both modes)
  if km.popup_submit then
    vim.keymap.set({ "i", "n" }, km.popup_submit, function() submit() end, { buffer = text_popup.bufnr, noremap = true })
  end

  -- Cancel
  vim.keymap.set("n", "<Esc>", close, { buffer = text_popup.bufnr, noremap = true })
  if km.popup_cancel then
    vim.keymap.set("n", km.popup_cancel, close, { buffer = text_popup.bufnr, noremap = true })
  end
end

return M
