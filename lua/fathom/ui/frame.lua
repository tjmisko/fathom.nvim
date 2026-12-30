-- The pinned-header box shared by fathom's screens: two floats that read as
-- one. The header float has the box's top and a bottom border that is the
-- rule between the two; the list float has no top border, the box's bottom
-- and the footer. The header is not focusable. Closing either closes both;
-- the box is laid out again on VimResized.
--
-- Also here: the canvas the screens draw into (lines plus highlight spans)
-- and the highlight groups they share, derived from the colorscheme.
local M = {}

M.BORDER_HEADER = { "╭", "─", "╮", "│", "┤", "─", "├", "│" }
M.BORDER_LIST = { "", "", "", "│", "╯", "─", "╰", "│" }

local ns = vim.api.nvim_create_namespace("fathom_frame")

---@param name string
---@return table
local function hl_get(name)
  return vim.api.nvim_get_hl(0, { name = name, link = false })
end

---Highlight groups for the screens. Colors only: most themes italicize
---Comment and the Diagnostic groups, and the screens never use italics.
function M.highlights_setup()
  local bg = hl_get("NormalFloat").bg or hl_get("Normal").bg or 0x1e1e2e
  local function pill(name, from)
    vim.api.nvim_set_hl(0, name, { fg = bg, bg = hl_get(from).fg, bold = true })
  end
  pill("FathomPillComment", "DiagnosticInfo")
  pill("FathomPillChanges", "DiagnosticError")
  pill("FathomPillApprove", "DiagnosticOk")

  local function fg_of(name, from, extra)
    vim.api.nvim_set_hl(0, name, vim.tbl_extend("force", { fg = hl_get(from).fg }, extra or {}))
  end
  fg_of("FathomMuted", "Comment")
  fg_of("FathomFaint", "NonText")
  fg_of("FathomKey", "Special")
  fg_of("FathomBar", "Special")
  fg_of("FathomOn", "DiagnosticOk")
  fg_of("FathomOk", "DiagnosticOk")
  fg_of("FathomError", "DiagnosticError")
  fg_of("FathomBusy", "DiagnosticWarn")
  fg_of("FathomWarn", "DiagnosticWarn")
  fg_of("FathomTitle", "Title", { bold = true })
  fg_of("FathomAction", "Title", { bold = true })
  fg_of("FathomTypeIssue", "DiagnosticError")
  fg_of("FathomTypeSuggestion", "DiagnosticInfo")
  fg_of("FathomTypeNote", "DiagnosticHint")
  fg_of("FathomTypePraise", "DiagnosticOk")
  fg_of("FathomTypeQuestion", "DiagnosticWarn")
  fg_of("FathomTypeReply", "DiagnosticWarn")
  -- The PR overview.
  pill("FathomStateOpen", "DiagnosticOk")
  pill("FathomStateClosed", "DiagnosticError")
  pill("FathomStateMerged", "DiagnosticHint")
  fg_of("FathomStateChanges", "DiagnosticError", { bold = true })
  fg_of("FathomStateApproved", "DiagnosticOk", { bold = true })
  fg_of("FathomAuthor", "Function", { bold = true })
  fg_of("FathomAdd", "Added")
  fg_of("FathomDel", "Removed")
  fg_of("FathomHash", "Special")
  fg_of("FathomHeading", "Title", { bold = true })
  fg_of("FathomCode", "String")
  -- Threads in the diff: signs and the thread float.
  fg_of("FathomDraftAuthor", "Special", { bold = true })
  fg_of("FathomSignOpen", "DiagnosticInfo")
  fg_of("FathomSignDraft", "Special")
  fg_of("FathomSignResolved", "NonText")
  fg_of("FathomSignOutdated", "DiagnosticWarn")
  vim.api.nvim_set_hl(0, "FathomRule", { link = "FloatBorder" })
end

-- Canvas ----------------------------------------------------------------------

---@class fathom.CanvasSnippet
---@field rows { row: integer, col: integer, limit: integer }[] where each code line sits, 0-based
---@field code string[]
---@field lang string treesitter language

---@class fathom.Canvas
---@field lines string[]
---@field spans { [1]: integer, [2]: integer, [3]: integer, [4]: string }[] row, col_start, col_end, group
---@field snippets fathom.CanvasSnippet[]
---@field line fun(chunks: ({ [1]: string, [2]: string|nil })[]|nil): integer

---A canvas: append lines built from { text, group } chunks.
---@return fathom.Canvas
function M.canvas_new()
  local canvas = { lines = {}, spans = {}, snippets = {} }
  ---Append one line; returns its 0-based row.
  function canvas.line(chunks)
    local text = ""
    local row = #canvas.lines
    for _, chunk in ipairs(chunks or {}) do
      if chunk[2] then
        table.insert(canvas.spans, { row, #text, #text + #chunk[1], chunk[2] })
      end
      text = text .. chunk[1]
    end
    table.insert(canvas.lines, text)
    return row
  end
  return canvas
end

---Call `fn` for every highlight treesitter gives one line of `code`; none
---when the language has no parser or no highlights query.
---@param code string[]
---@param lang string
---@param fn fun(row: integer, col_start: integer, col_end: integer, group: string) 0-based
local function code_highlights(code, lang, fn)
  local source = table.concat(code, "\n")
  local ok, parser = pcall(vim.treesitter.get_string_parser, source, lang)
  if not ok or not parser then
    return
  end
  local query_ok, query = pcall(vim.treesitter.query.get, lang, "highlights")
  if not query_ok or not query then
    return
  end
  local parsed_ok, trees = pcall(parser.parse, parser)
  if not parsed_ok or not trees or not trees[1] then
    return
  end
  for id, node in query:iter_captures(trees[1]:root(), source) do
    local start_row, start_col, end_row, end_col = node:range()
    if start_row == end_row then
      fn(start_row, start_col, end_col, "@" .. query.captures[id] .. "." .. lang)
    end
  end
end

---@param buf integer
---@param snippet fathom.CanvasSnippet
local function snippet_paint(buf, snippet)
  code_highlights(snippet.code, snippet.lang, function(code_row, col_start, col_end, group)
    local row = snippet.rows[code_row + 1]
    if row and row.col + col_start < row.limit then
      pcall(vim.api.nvim_buf_set_extmark, buf, ns, row.row, row.col + col_start, {
        end_col = math.min(row.col + col_end, row.limit),
        hl_group = group,
        priority = 110,
      })
    end
  end)
end

---Code as { text, group } chunks per line, for virtual lines.
---@param code string[]
---@param lang string|nil
---@return ({ [1]: string, [2]: string|nil })[][]
function M.code_chunks(code, lang)
  -- The group of every byte; a later capture is the more specific one.
  local groups = {}
  for row = 1, #code do
    groups[row] = {}
  end
  if lang then
    code_highlights(code, lang, function(row, col_start, col_end, group)
      for col = col_start + 1, groups[row + 1] and col_end or 0 do
        groups[row + 1][col] = group
      end
    end)
  end
  local out = {}
  for row, text in ipairs(code) do
    local chunks = {}
    local start = 1
    for col = 1, #text do
      if col == #text or groups[row][col + 1] ~= groups[row][col] then
        table.insert(chunks, { text:sub(start, col), groups[row][col] })
        start = col + 1
      end
    end
    out[row] = chunks
  end
  return out
end

---Replace a buffer's text and highlights with a canvas.
---@param buf integer
---@param canvas fathom.Canvas
function M.canvas_paint(buf, canvas)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, canvas.lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, span in ipairs(canvas.spans) do
    if span[3] > span[2] then
      vim.api.nvim_buf_set_extmark(buf, ns, span[1], span[2], { end_col = span[3], hl_group = span[4] })
    end
  end
  for _, snippet in ipairs(canvas.snippets) do
    snippet_paint(buf, snippet)
  end
end

-- Text helpers ----------------------------------------------------------------

---@param text string
---@return integer
function M.text_width(text)
  -- Vim functions take a string with a NUL in it as a blob, and fail.
  return vim.fn.strdisplaywidth((text:gsub("%z", "")))
end

---@param n integer
---@return string
function M.spaces(n)
  return string.rep(" ", math.max(n, 0))
end

---Cut `text` to `width` display cells, ending in an ellipsis when cut.
---@param text string
---@param width integer
---@return string
function M.text_truncate(text, width)
  if width <= 0 then
    return ""
  end
  if M.text_width(text) <= width then
    return text
  end
  local out = vim.fn.strcharpart(text, 0, width - 1)
  while M.text_width(out) > width - 1 do
    out = vim.fn.strcharpart(out, 0, vim.fn.strchars(out) - 1)
  end
  return out .. "…"
end

---A word in pieces of at most `width` cells (a wider character is a piece of
---its own); most words are one piece.
---@param word string
---@param width integer
---@return string[]
local function word_split(word, width)
  if M.text_width(word) <= width then
    return { word }
  end
  local pieces, chars, used = {}, {}, 0
  for _, char in ipairs(vim.fn.split(word, "\\zs")) do
    local char_width = M.text_width(char)
    if used + char_width > width and #chars > 0 then
      table.insert(pieces, table.concat(chars))
      chars, used = {}, 0
    end
    table.insert(chars, char)
    used = used + char_width
  end
  table.insert(pieces, table.concat(chars))
  return pieces
end

---Wrap `text` to `width` cells. Paragraph breaks (blank lines) are kept as
---empty lines; single newlines join. A word too long for a line is broken.
---@param text string
---@param width integer
---@return string[]
function M.text_wrap(text, width)
  local out = {}
  text = text:gsub("%z", "")
  local paragraphs = vim.split(text, "\n%s*\n")
  for index, paragraph in ipairs(paragraphs) do
    if index > 1 then
      table.insert(out, "")
    end
    local current = ""
    for word in paragraph:gmatch("%S+") do
      for index, piece in ipairs(word_split(word, width)) do
        if current == "" then
          current = piece
        elseif index == 1 and M.text_width(current .. " " .. piece) <= width then
          current = current .. " " .. piece
        else
          table.insert(out, current)
          current = piece
        end
      end
    end
    if current ~= "" then
      table.insert(out, current)
    end
  end
  while #out > 0 and out[#out] == "" do
    table.remove(out)
  end
  return out
end

-- The box ---------------------------------------------------------------------

---@class fathom.FrameOpts
---@field title string shown in the header's top border
---@field footer ({ [1]: string, [2]: string })[]|nil chunks for the list's bottom border
---@field width integer widest the box gets; it shrinks to fit the editor
---@field list_height_max integer|nil tallest the list gets; nil fills the editor
---@field list_height_min integer|nil shortest the list gets where the editor has room; 3 when nil
---@field placement "center"|"top"|nil center (default) or from the top row
---@field on_resize fun()|nil after VimResized; redraw here
---@field on_close fun()|nil once, when the box closes for any reason

---@class fathom.Frame
---@field header_buf integer
---@field list_buf integer
---@field header_win integer
---@field list_win integer
---@field width integer current inner width
---@field opts fathom.FrameOpts
---@field header_height integer
---@field list_height integer
---@field closed boolean
---@field augroup integer

---Inner width for the current editor size.
---@param opts fathom.FrameOpts
---@return integer
function M.width_for(opts)
  return math.max(20, math.min(opts.width, vim.o.columns - 4))
end

---Window configs for both floats: the list is as tall as its content up to
---what fits; the box is centered (or at the top).
---@param opts fathom.FrameOpts
---@param header_height integer
---@param list_height integer
---@return { header: table, list: table, width: integer }
function M.layout(opts, header_height, list_height)
  local width = M.width_for(opts)
  header_height = math.max(1, header_height)
  local list_max = vim.o.lines - header_height - 6
  if opts.list_height_max then
    list_max = math.min(list_max, opts.list_height_max)
  end
  list_height = math.max(3, math.min(math.max(list_height, opts.list_height_min or 3), list_max))
  -- top border, header, rule, list, bottom border
  local total = header_height + 1 + list_height + 2
  local row = 0
  if opts.placement ~= "top" then
    row = math.max(0, math.floor((vim.o.lines - total) / 2) - 1)
  end
  local col = math.max(0, math.floor((vim.o.columns - width - 2) / 2))
  return {
    width = width,
    header = { relative = "editor", row = row, col = col, width = width, height = header_height },
    list = { relative = "editor", row = row + header_height + 2, col = col, width = width, height = list_height },
  }
end

---@param buf integer
local function buf_scratch(buf)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = false
end

---@param win integer
local function win_style(win)
  local wo = vim.wo[win]
  wo.cursorline = false
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.foldcolumn = "0"
  wo.wrap = false
  wo.scrolloff = 2
  wo.fillchars = "eob: "
  wo.winhighlight = "Normal:NormalFloat"
end

---Open the box with the list focused.
---@param opts fathom.FrameOpts
---@return fathom.Frame
function M.frame_open(opts)
  local frame = {
    header_buf = vim.api.nvim_create_buf(false, true),
    list_buf = vim.api.nvim_create_buf(false, true),
    opts = opts,
    header_height = 1,
    list_height = 3,
    closed = false,
  }
  buf_scratch(frame.header_buf)
  buf_scratch(frame.list_buf)
  local layout = M.layout(opts, frame.header_height, frame.list_height)
  frame.width = layout.width
  frame.header_win = vim.api.nvim_open_win(frame.header_buf, false, vim.tbl_extend("force", layout.header, {
    border = M.BORDER_HEADER,
    title = { { " " .. opts.title .. " ", "FloatTitle" } },
    title_pos = "left",
    focusable = false,
    zindex = 50,
  }))
  local list_config = vim.tbl_extend("force", layout.list, { border = M.BORDER_LIST, zindex = 50 })
  if opts.footer then
    list_config.footer = opts.footer
    list_config.footer_pos = "right"
  end
  frame.list_win = vim.api.nvim_open_win(frame.list_buf, true, list_config)
  win_style(frame.header_win)
  win_style(frame.list_win)

  frame.augroup = vim.api.nvim_create_augroup("fathom_frame_" .. frame.list_win, { clear = true })
  vim.api.nvim_create_autocmd("VimResized", {
    group = frame.augroup,
    callback = function()
      if frame.closed then
        return
      end
      M.frame_resize(frame, frame.header_height, frame.list_height)
      if opts.on_resize then
        opts.on_resize()
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = frame.augroup,
    pattern = { tostring(frame.list_win), tostring(frame.header_win) },
    callback = function()
      vim.schedule(function()
        M.frame_close(frame)
      end)
    end,
  })
  return frame
end

---Size both floats for content of these heights.
---@param frame fathom.Frame
---@param header_height integer
---@param list_height integer
function M.frame_resize(frame, header_height, list_height)
  if frame.closed then
    return
  end
  frame.header_height = header_height
  frame.list_height = list_height
  local layout = M.layout(frame.opts, header_height, list_height)
  frame.width = layout.width
  if vim.api.nvim_win_is_valid(frame.header_win) then
    vim.api.nvim_win_set_config(frame.header_win, layout.header)
  end
  if vim.api.nvim_win_is_valid(frame.list_win) then
    vim.api.nvim_win_set_config(frame.list_win, layout.list)
  end
end

---@param frame fathom.Frame|nil
---@return boolean
function M.frame_is_open(frame)
  return frame ~= nil and not frame.closed and vim.api.nvim_win_is_valid(frame.list_win)
end

---Close both floats; on_close runs once.
---@param frame fathom.Frame
function M.frame_close(frame)
  if frame.closed then
    return
  end
  frame.closed = true
  pcall(vim.api.nvim_del_augroup_by_id, frame.augroup)
  for _, win in ipairs({ frame.list_win, frame.header_win }) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
  if frame.opts.on_close then
    frame.opts.on_close()
  end
end

return M
