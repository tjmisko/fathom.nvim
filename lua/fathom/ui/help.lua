-- The key list (show_help, <leader>v? by default): every enabled review
-- action by section, then the view keys codediff has here. A float of fathom's own,
-- so q, <Esc> and ? close it.
local M = {}

local config = require("fathom.config")

---@type { buf: integer, win: integer }|nil
local help_open = nil

---A key as the help shows it: <Tab> as Tab, <C-s> as Ctrl-s; plain keys and
---leader sequences as written.
---@param key string
---@return string
function M.key_label(key)
  local inner = key:match("^<([^<>]+)>$")
  if not inner then
    return key
  end
  local inner_lower = inner:lower()
  if inner_lower == "leader" or inner_lower == "localleader" then
    return key
  end
  return (inner:gsub("^C%-", "Ctrl-"))
end

---Append a titled section to `lines`, keys padded to `key_width` so the
---descriptions line up. An empty section adds nothing.
---@param lines string[]
---@param title string
---@param entries { key: string, desc: string }[]
---@param key_width integer
function M.section_append(lines, title, entries, key_width)
  if #entries == 0 then
    return
  end
  table.insert(lines, "")
  table.insert(lines, "  " .. title)
  for _, entry in ipairs(entries) do
    table.insert(lines, "   " .. entry.key .. string.rep(" ", key_width - #entry.key + 3) .. entry.desc)
  end
end

---@param keys string[]
---@return string
local function keys_label(keys)
  return table.concat(vim.tbl_map(M.key_label, keys), " ")
end

---The keys of codediff's view action `name` that work in the current tab: in
---a review, not the ones that are Vim's.
---@param view table codediff's keymaps.view options
---@param name string
---@return string[]
local function codediff_keys(view, name)
  local tabpage = vim.api.nvim_get_current_tabpage()
  return vim.tbl_filter(function(key)
    return not require("fathom.keymaps").codediff_key_withheld(tabpage, key)
  end, config.keys(view[name]))
end

---The entries by section: fathom's enabled actions, then codediff's keys.
---@return table<string, { key: string, desc: string }[]>
local function entries_by_section()
  local keymaps = config.get().keymaps
  local sections = { Comments = {}, Navigation = {}, Actions = {} }
  for _, action in ipairs(require("fathom.keymaps").ACTIONS) do
    local keys = config.keys(keymaps[action.name])
    if #keys > 0 then
      table.insert(sections[action.section], { key = keys_label(keys), desc = action.desc })
    end
  end

  local ok, codediff_config = pcall(require, "codediff.config")
  local view = ok and codediff_config.options and codediff_config.options.keymaps and codediff_config.options.keymaps.view or {}
  local file_next, file_prev = codediff_keys(view, "next_file"), codediff_keys(view, "prev_file")
  if #file_next > 0 and #file_prev > 0 then
    table.insert(sections.Navigation, { key = file_next[1] .. " " .. file_prev[1], desc = "Next/previous file, reviewed or not (codediff)" })
  end
  for _, extra in ipairs({ { name = "toggle_layout", desc = "Toggle the layout (codediff)" }, { name = "show_help", desc = "codediff's help" } }) do
    local keys = codediff_keys(view, extra.name)
    if #keys > 0 then
      table.insert(sections.Actions, { key = keys[1], desc = extra.desc })
    end
  end
  return sections
end

---The help's lines.
---@return string[]
function M.lines()
  local sections = entries_by_section()
  local key_width = 0
  for _, entries in pairs(sections) do
    for _, entry in ipairs(entries) do
      key_width = math.max(key_width, #entry.key)
    end
  end
  local lines = {}
  for _, title in ipairs({ "Comments", "Navigation", "Actions" }) do
    M.section_append(lines, title, sections[title], key_width)
  end
  table.insert(lines, "")
  return lines
end

---Close the help when it is open.
function M.close()
  local open = help_open
  help_open = nil
  if open and vim.api.nvim_win_is_valid(open.win) then
    vim.api.nvim_win_close(open.win, true)
  end
end

---Open the help, or close it when it is open.
---@param lines string[]|nil another key list than the review's
---@param title string|nil
function M.toggle(lines, title)
  if help_open then
    M.close()
    return
  end
  lines = lines or M.lines()
  local width = 30
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line) + 2)
  end
  width = math.min(width, vim.o.columns - 4)
  local height = math.min(#lines, vim.o.lines - 4)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " " .. (title or "Fathom Keymaps") .. " ",
    title_pos = "center",
    zindex = 60,
  })
  help_open = { buf = buf, win = win }

  for _, lhs in ipairs({ "q", "<Esc>", "?" }) do
    vim.keymap.set("n", lhs, M.close, { buffer = buf, nowait = true })
  end
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if help_open and help_open.win == win then
        help_open = nil
      end
    end,
  })
end

return M
