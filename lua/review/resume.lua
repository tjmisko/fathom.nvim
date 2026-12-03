-- The question a paused review asks on open: resume it or discard it. A
-- small float in the style of the finish screen, answered with one key.
local M = {}

local ns = vim.api.nvim_create_namespace("review_resume")

local CHOICES = {
  { key = "r", choice = "resume", label = "Resume", note = "pick up where you paused" },
  { key = "d", choice = "discard", label = "Discard", note = "clear comments and marks, stash edits" },
}

---@param number integer
---@param summary string e.g. "0 comments, 3 reviewed, 1 edited"
---@return string[] lines, table[] highlights { line, col_start, col_end, group }
local function render(number, summary)
  local lines = {
    string.format(" #%d has a paused review", number),
    " " .. summary,
    "",
  }
  local hls = { { 0, 0, -1, "Title" }, { 1, 0, -1, "Comment" } }
  for _, c in ipairs(CHOICES) do
    table.insert(lines, string.format("  %s  %-10s%s", c.key, c.label, c.note))
    table.insert(hls, { #lines - 1, 2, 3, "Special" })
    table.insert(hls, { #lines - 1, 15, -1, "Comment" })
  end
  table.insert(lines, "")
  table.insert(lines, "  q  Cancel")
  table.insert(hls, { #lines - 1, 2, 3, "Special" })
  return lines, hls
end

---Ask whether to resume or discard the paused review of #`number`.
---@param number integer
---@param summary string
---@param on_choice fun(choice: "resume"|"discard"|nil) nil when cancelled
function M.ask(number, summary, on_choice)
  local lines, hls = render(number, summary)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "review_resume"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  for _, hl in ipairs(hls) do
    vim.api.nvim_buf_set_extmark(buf, ns, hl[1], hl[2], {
      end_col = hl[3] >= 0 and hl[3] or #lines[hl[1] + 1],
      hl_group = hl[4],
    })
  end

  local width = 4
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line) + 2)
  end
  width = math.min(width, vim.o.columns - 4)
  local height = #lines
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    border = "rounded",
    title = " Paused review ",
    title_pos = "center",
  })
  vim.wo[win].cursorline = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"

  local answered = false
  local function answer(choice)
    if answered then
      return
    end
    answered = true
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    on_choice(choice)
  end

  local opts = { buffer = buf, nowait = true, silent = true }
  for _, c in ipairs(CHOICES) do
    vim.keymap.set("n", c.key, function()
      answer(c.choice)
    end, opts)
  end
  vim.keymap.set("n", "<CR>", function()
    answer("resume")
  end, opts)
  for _, lhs in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", lhs, function()
      answer(nil)
    end, opts)
  end
  -- Leaving the float any other way (a mouse click, :q) cancels.
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    once = true,
    callback = function()
      vim.schedule(function()
        answer(nil)
      end)
    end,
  })
end

return M
