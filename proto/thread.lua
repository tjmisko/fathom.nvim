-- Prototype of threads in the diff: signs on the lines, and the thread view
-- in one of two forms, chosen by FATHOM_PROTO_THREAD:
--   float  a window anchored under the thread's line (default)
--   split  a window at the bottom that follows the cursor and ]n / [n
-- Mock threads on the file the runner opens:  proto/run thread
local M = {}

local ns = vim.api.nvim_create_namespace("fathom_proto_thread")
local PAD = 1

-- Mock threads -------------------------------------------------------------------
-- Lines are looked up by text, so the prototype works on whatever pr.lua holds.

local threads = {
  {
    find = "^local function notify",
    state = "open",
    comments = {
      { author = "octocat", ago = "2 hours ago", body = "Every module has its own notify with the same title. Could this live in one place, so the title can change once?" },
      { author = "claude", ago = "38 minutes ago", body = "Moved to `fathom.util.notify` in e4f5a6b; the others call it now." },
      { author = "tjmisko", draft = true, body = "Check that the health check still uses its own title; it should say fathom.health." },
    },
  },
  {
    find = "^M%.session = nil",
    state = "draft",
    comments = {
      { author = "tjmisko", draft = true, type = "issue", body = "Module-level session state makes two reviews in two tabs impossible. Key sessions by tab." },
    },
  },
  {
    find = "^local progress = {}",
    state = "resolved",
    comments = {
      { author = "octocat", ago = "yesterday", body = "Should the spinner stop when the window loses focus?" },
      { author = "claude", ago = "yesterday", body = "It stops when the review tab closes; focus does not matter for a corner float." },
    },
  },
  {
    find = "^%s+local function render%(",
    state = "outdated",
    comments = {
      { author = "octocat", ago = "3 hours ago", body = "render() runs on every timer tick even when the text has not changed." },
    },
  },
}

local SIGNS = {
  open = { text = "◆", hl = "FathomSignOpen", label = "open" },
  draft = { text = "●", hl = "FathomSignDraft", label = "your draft" },
  resolved = { text = "◇", hl = "FathomSignResolved", label = "resolved" },
  outdated = { text = "◌", hl = "FathomSignOutdated", label = "outdated" },
}

-- Highlights ---------------------------------------------------------------------

local function hl_get(name)
  return vim.api.nvim_get_hl(0, { name = name, link = false })
end

local function setup_highlights()
  local function fg_of(name, from, extra)
    vim.api.nvim_set_hl(0, name, vim.tbl_extend("force", { fg = hl_get(from).fg }, extra or {}))
  end
  fg_of("FathomMuted", "Comment")
  fg_of("FathomFaint", "NonText")
  fg_of("FathomKey", "Special")
  fg_of("FathomTitle", "Title", { bold = true })
  fg_of("FathomAuthor", "Function", { bold = true })
  fg_of("FathomDraftAuthor", "Special", { bold = true })
  fg_of("FathomSignOpen", "DiagnosticInfo")
  fg_of("FathomSignDraft", "Special")
  fg_of("FathomSignResolved", "NonText")
  fg_of("FathomSignOutdated", "DiagnosticWarn")
  fg_of("FathomTypeIssue", "DiagnosticError")
  vim.api.nvim_set_hl(0, "FathomRule", { link = "FloatBorder" })
end

-- Thread rendering ---------------------------------------------------------------

local function wrap(text, width)
  local out, current = {}, ""
  for word in text:gmatch("%S+") do
    if current == "" then
      current = word
    elseif vim.fn.strdisplaywidth(current .. " " .. word) <= width then
      current = current .. " " .. word
    else
      table.insert(out, current)
      current = word
    end
  end
  if current ~= "" then
    table.insert(out, current)
  end
  return out
end

local function spaces(n)
  return string.rep(" ", math.max(n, 0))
end

local function new_canvas()
  local c = { lines = {}, spans = {} }
  function c.line(chunks)
    local text = ""
    for _, chunk in ipairs(chunks or {}) do
      if chunk[2] then
        table.insert(c.spans, { #c.lines, #text, #text + #chunk[1], chunk[2] })
      end
      text = text .. chunk[1]
    end
    table.insert(c.lines, text)
  end
  return c
end

local function render_thread(thread, width, with_title)
  local c = new_canvas()
  local pad = { spaces(PAD), nil }
  local text_width = width - PAD * 2
  local sign = SIGNS[thread.state]
  if with_title then
    local where = "lua/fathom/pr.lua:" .. thread.line
    c.line({ pad, { sign.text .. " ", sign.hl }, { where, "FathomTitle" }, { "  " .. sign.label, "FathomMuted" } })
    c.line()
  end
  for i, cmt in ipairs(thread.comments) do
    if i > 1 then
      c.line({ pad, { string.rep("╌", text_width), "FathomFaint" } })
    end
    local right = cmt.draft and "draft, sent with the review" or cmt.ago
    local left = "@" .. cmt.author
    local gap = text_width - #left - vim.fn.strdisplaywidth(right) - (cmt.type and #cmt.type + 2 or 0)
    local head = { pad, { left, cmt.draft and "FathomDraftAuthor" or "FathomAuthor" } }
    if cmt.type then
      table.insert(head, { "  " .. cmt.type, "FathomTypeIssue" })
    end
    table.insert(head, { spaces(gap), nil })
    table.insert(head, { right, "FathomMuted" })
    c.line(head)
    for _, text in ipairs(wrap(cmt.body, text_width)) do
      c.line({ pad, { text, thread.state == "resolved" and "FathomMuted" or nil } })
    end
  end
  return c
end

local function paint(buf, c)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, c.lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, span in ipairs(c.spans) do
    if span[3] > span[2] then
      vim.api.nvim_buf_set_extmark(buf, ns, span[1], span[2], { end_col = span[3], hl_group = span[4] })
    end
  end
end

local FOOTER = {
  { " r ", "FathomKey" }, { "reply  ", "FathomMuted" },
  { "e ", "FathomKey" }, { "edit draft  ", "FathomMuted" },
  { "]n [n ", "FathomKey" }, { "next, previous  ", "FathomMuted" },
  { "q ", "FathomKey" }, { "close ", "FathomMuted" },
}

-- State --------------------------------------------------------------------------

local state = {}

local function thread_at(line)
  for _, t in ipairs(threads) do
    if t.line == line then
      return t
    end
  end
end

local function close_view()
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    vim.api.nvim_win_close(state.win, true)
  end
  state.win = nil
end

-- Float: anchored under the thread's line --------------------------------------

local function open_float(thread)
  close_view()
  local width = math.min(76, vim.api.nvim_win_get_width(state.code_win) - 10)
  local c = render_thread(thread, width, false)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  paint(buf, c)
  local sign = SIGNS[thread.state]
  state.win = vim.api.nvim_open_win(buf, false, {
    relative = "win",
    win = state.code_win,
    bufpos = { thread.line - 1, 0 },
    row = 1,
    col = 6,
    width = width,
    height = math.min(#c.lines, 14),
    border = "rounded",
    title = { { " " .. sign.text .. " ", sign.hl }, { "line " .. thread.line .. "  " .. sign.label .. " ", "FathomMuted" } },
    footer = FOOTER,
    footer_pos = "right",
    zindex = 50,
  })
  local wo = vim.wo[state.win]
  wo.wrap = false
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.fillchars = "eob: "
end

-- Split: at the bottom, follows the cursor ---------------------------------------

local function split_show(thread)
  local width = vim.api.nvim_win_get_width(state.win)
  local c
  if thread then
    c = render_thread(thread, width, true)
  else
    c = new_canvas()
    c.line({ { spaces(PAD), nil }, { "No thread on this line.", "FathomFaint" }, { "  ]n", "FathomKey" }, { " goes to the next one", "FathomFaint" } })
  end
  paint(state.split_buf, c)
end

local function open_split()
  state.split_buf = vim.api.nvim_create_buf(false, true)
  vim.cmd("botright 12split")
  state.win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(state.win, state.split_buf)
  local wo = vim.wo[state.win]
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.winfixheight = true
  wo.wrap = false
  wo.fillchars = "eob: "
  vim.api.nvim_set_current_win(state.code_win)
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = vim.api.nvim_win_get_buf(state.code_win),
    callback = function()
      split_show(thread_at(vim.api.nvim_win_get_cursor(state.code_win)[1]))
    end,
  })
end

-- Navigation ---------------------------------------------------------------------

local function jump(delta)
  local line = vim.api.nvim_win_get_cursor(state.code_win)[1]
  local target
  local sorted = vim.deepcopy(threads)
  table.sort(sorted, function(a, b) return a.line < b.line end)
  if delta > 0 then
    for _, t in ipairs(sorted) do
      if t.line > line then
        target = t
        break
      end
    end
  else
    for i = #sorted, 1, -1 do
      if sorted[i].line < line then
        target = sorted[i]
        break
      end
    end
  end
  if not target then
    return
  end
  vim.api.nvim_win_set_cursor(state.code_win, { target.line, 0 })
  if state.mode == "float" and state.win then
    open_float(thread_at(target.line))
  end
end

function M.open()
  setup_highlights()
  state.mode = vim.env.FATHOM_PROTO_THREAD == "split" and "split" or "float"
  state.code_win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(state.code_win)
  vim.wo[state.code_win].signcolumn = "yes:1"

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for _, t in ipairs(threads) do
    for i, text in ipairs(lines) do
      if text:match(t.find) then
        t.line = i
        break
      end
    end
    t.line = t.line or 1
    local sign = SIGNS[t.state]
    vim.api.nvim_buf_set_extmark(buf, ns, t.line - 1, 0, { sign_text = sign.text, sign_hl_group = sign.hl })
  end

  local o = { buffer = buf }
  vim.keymap.set("n", "]n", function() jump(1) end, o)
  vim.keymap.set("n", "[n", function() jump(-1) end, o)
  vim.keymap.set("n", "<leader>vt", function()
    local t = thread_at(vim.api.nvim_win_get_cursor(0)[1])
    if t and state.mode == "float" then
      open_float(t)
    end
  end, o)
  vim.keymap.set("n", "q", close_view, o)

  if state.mode == "split" then
    open_split()
  end
  -- Start on the first thread, opened, so a screenshot shows it.
  vim.api.nvim_win_set_cursor(state.code_win, { 1, 0 })
  jump(1)
  if state.mode == "float" then
    open_float(thread_at(vim.api.nvim_win_get_cursor(state.code_win)[1]))
  else
    split_show(thread_at(vim.api.nvim_win_get_cursor(state.code_win)[1]))
  end
  vim.cmd("normal! zz")
end

if ... == nil then
  M.open()
end

return M
