-- Markdown tables on a canvas, for ui.overview's markdown_render: aligned
-- columns with a rule under the header, and long cells wrapped inside their
-- column. A table with too many columns for the width is drawn as one
-- "header: value" list for each row instead.
--
-- Other people write these tables, so every step takes time in proportion to
-- the text: rows keep only the cells they have, and no pattern backtracks.
local M = {}

local frame = require("fathom.ui.frame")

M.GAP = 2
---A column is never made narrower than this to fit; the list is used instead.
M.COLUMN_WIDTH_MIN = 12

---@alias fathom.TableAlign "left"|"center"|"right"

---@class fathom.Table
---@field header string[]
---@field aligns fathom.TableAlign[] one for each column
---@field rows string[][] a short row has fewer cells than the header
---@field last integer index of the table's last source line

-- Parsing -------------------------------------------------------------------------

---A row's cells, trimmed. Every | splits, inside inline code too, except \|,
---which stands for a | in the text. The outer pipes are optional.
---@param line string
---@return string[]
function M.cells_split(line)
  line = vim.trim(line)
  local cells, parts = {}, {}
  local pos = line:sub(1, 1) == "|" and 2 or 1
  while pos <= #line do
    local at = line:find("[|\\]", pos)
    if not at then
      break
    end
    table.insert(parts, line:sub(pos, at - 1))
    if line:sub(at, at) == "|" then
      table.insert(cells, vim.trim(table.concat(parts)))
      parts = {}
      pos = at + 1
    elseif line:sub(at + 1, at + 1) == "|" then
      table.insert(parts, "|")
      pos = at + 2
    else
      table.insert(parts, "\\")
      pos = at + 1
    end
  end
  table.insert(parts, line:sub(pos))
  local rest = vim.trim(table.concat(parts))
  if rest ~= "" then
    table.insert(cells, rest)
  end
  return cells
end

---The alignments a delimiter row (|---|:-:|) sets; nil for any other line.
---@param line string|nil
---@return fathom.TableAlign[]|nil
local function delimiter_aligns(line)
  if not line or not line:find("|", 1, true) or line:find("[^%s|:%-]") then
    return nil
  end
  local aligns = {}
  for _, cell in ipairs(M.cells_split(line)) do
    local left, right = cell:match("^(:?)%-+(:?)$")
    if not left then
      return nil
    end
    table.insert(aligns, right == "" and "left" or left == "" and "right" or "center")
  end
  return #aligns > 0 and aligns or nil
end

---Does a line under a table end it: a blank line, or the start of another
---block?
---@param line string
---@return boolean
local function row_ends_table(line)
  local text = vim.trim(line)
  if text == "" or text:find("^>") or text:find("^```") or text:find("^~~~") then
    return true
  end
  if text:find("^#+%s") or text:find("^[-*+]%s") or text:find("^%d+[.)]%s") then
    return true
  end
  if text:find("^%-%-%-+$") or text:find("^%*%*%*+$") or text:find("^___+$") then
    return true
  end
  -- </details> right under a table, but not a row that starts with a tag.
  return text:find("^<[/!%a]") ~= nil and not text:find("|", 1, true)
end

---The table whose header is `lines[index]`; nil when there is none. The
---delimiter row under it decides, and must have as many cells.
---@param lines string[]
---@param index integer
---@return fathom.Table|nil
function M.parse(lines, index)
  local aligns = delimiter_aligns(lines[index + 1])
  if not aligns then
    return nil
  end
  local header = M.cells_split(lines[index])
  if #header ~= #aligns then
    return nil
  end
  local rows = {}
  local last = index + 1
  while lines[last + 1] and not row_ends_table(lines[last + 1]) do
    last = last + 1
    local cells = M.cells_split(lines[last])
    for column = #cells, #header + 1, -1 do
      cells[column] = nil
    end
    table.insert(rows, cells)
  end
  return { header = header, aligns = aligns, rows = rows, last = last }
end

-- Drawing -------------------------------------------------------------------------

---Each column's width: its widest cell where that fits. When the table is too
---wide, the widest columns share what the others leave. Nil when a column
---would get less than COLUMN_WIDTH_MIN.
---@param parsed fathom.Table
---@param width integer
---@return integer[]|nil
function M.column_widths(parsed, width)
  local count = #parsed.header
  local room = width - M.GAP * (count - 1)
  if room < count then
    return nil
  end
  local natural = {}
  for column, cell in ipairs(parsed.header) do
    natural[column] = math.max(1, frame.text_width(cell))
  end
  for _, row in ipairs(parsed.rows) do
    for column, cell in ipairs(row) do
      natural[column] = math.max(natural[column], frame.text_width(cell))
    end
  end
  local needed, order = 0, {}
  for column, cells in ipairs(natural) do
    needed = needed + math.min(cells, M.COLUMN_WIDTH_MIN)
    order[column] = column
  end
  if needed > room then
    return nil
  end
  table.sort(order, function(a, b)
    if natural[a] ~= natural[b] then
      return natural[a] < natural[b]
    end
    return a < b
  end)
  local widths = {}
  for index, column in ipairs(order) do
    widths[column] = math.min(natural[column], math.floor(room / (count - index + 1)))
    room = room - widths[column]
  end
  return widths
end

---Draw one row in columns, as many lines as its tallest cell.
---@param canvas fathom.Canvas
---@param cells string[]
---@param aligns fathom.TableAlign[]
---@param widths integer[]
---@param indent integer
---@param group string|nil
---@param inline fathom.CanvasSnippet|nil where the cells' text is highlighted
local function row_draw(canvas, cells, aligns, widths, indent, group, inline)
  local wrapped, height = {}, 1
  for column, cell in ipairs(cells) do
    wrapped[column] = frame.text_wrap(cell, widths[column])
    height = math.max(height, #wrapped[column])
  end
  local places = {}
  for index = 1, height do
    -- Spaces are written only before text, so no line ends in them.
    local chunks, bytes, spaces = {}, 0, indent
    for column, pieces in ipairs(wrapped) do
      local piece = pieces[index] or ""
      local slack = widths[column] - frame.text_width(piece)
      local before = aligns[column] == "right" and slack or aligns[column] == "center" and math.floor(slack / 2) or 0
      if piece ~= "" then
        table.insert(chunks, { frame.spaces(spaces + before), nil })
        table.insert(chunks, { piece, group })
        bytes = bytes + spaces + before
        places[column] = places[column] or {}
        places[column][index] = { row = #canvas.lines, col = bytes, limit = bytes + #piece }
        bytes = bytes + #piece
        spaces = slack - before + M.GAP
      else
        spaces = spaces + widths[column] + M.GAP
      end
    end
    canvas.line(chunks)
  end
  if not inline then
    return
  end
  -- Cell by cell, not line by line: the parser reads a cell's pieces in order.
  for column, pieces in ipairs(wrapped) do
    for index, piece in ipairs(pieces) do
      table.insert(inline.rows, places[column][index])
      table.insert(inline.code, piece)
    end
  end
end

---Draw the table as a "header: value" list for each row, a blank line between
---rows. Empty cells are left out.
---@param canvas fathom.Canvas
---@param parsed fathom.Table
---@param indent integer
---@param width integer
---@param inline fathom.CanvasSnippet
local function list_draw(canvas, parsed, indent, width, inline)
  local lead = frame.spaces(indent)
  local labels = {}
  for column, cell in ipairs(parsed.header) do
    labels[column] = cell == "" and "" or frame.text_truncate(cell, math.max(1, math.floor(width / 2) - 1)) .. ":"
  end
  if #parsed.rows == 0 then
    for _, label in ipairs(labels) do
      if label ~= "" then
        canvas.line({ { lead, nil }, { label, "FathomHeading" } })
      end
    end
    return
  end
  local hang = 2
  local drawn = false
  for _, row in ipairs(parsed.rows) do
    local first = true
    for column, cell in ipairs(row) do
      if cell ~= "" then
        if first and drawn then
          canvas.line()
        end
        first, drawn = false, true
        local label = labels[column]
        -- A word as wide as the label holds its place while the value wraps.
        local holder = string.rep("x", frame.text_width(label))
        local pieces = frame.text_wrap(holder .. " " .. cell, math.max(1, width - hang))
        for index, piece in ipairs(pieces) do
          local chunks = { { lead, nil }, { frame.spaces(hang), nil } }
          if index == 1 and label ~= "" then
            piece = piece:sub(#holder + 2)
            chunks = { { lead, nil }, { label, "FathomHeading" }, { piece ~= "" and " " or "", nil } }
          elseif index == 1 then
            chunks = { { lead, nil } }
          end
          local col = 0
          for _, chunk in ipairs(chunks) do
            col = col + #chunk[1]
          end
          table.insert(chunks, { piece, nil })
          local at = canvas.line(chunks)
          if piece ~= "" then
            table.insert(inline.rows, { row = at, col = col, limit = col + #piece })
            table.insert(inline.code, piece)
          end
        end
      end
    end
  end
end

---Append a table to a canvas.
---@param canvas fathom.Canvas
---@param parsed fathom.Table
---@param indent integer columns before the table
---@param width integer columns for the table
---@param inline fathom.CanvasSnippet the cells' text is added to it
function M.render(canvas, parsed, indent, width, inline)
  local widths = M.column_widths(parsed, width)
  if not widths then
    list_draw(canvas, parsed, indent, width, inline)
    return
  end
  row_draw(canvas, parsed.header, parsed.aligns, widths, indent, "FathomHeading", nil)
  local rules = {}
  for column, cells in ipairs(widths) do
    rules[column] = string.rep("─", cells)
  end
  canvas.line({ { frame.spaces(indent), nil }, { table.concat(rules, frame.spaces(M.GAP)), "FathomFaint" } })
  for _, row in ipairs(parsed.rows) do
    row_draw(canvas, row, parsed.aligns, widths, indent, nil, inline)
  end
end

return M
