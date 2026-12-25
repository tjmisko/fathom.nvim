-- The text of the finish screen's list, a normal editable buffer: the review
-- body, then each draft as a heading line over its text. A heading starts
-- with the draft's id between two invisible separators, which the screen
-- conceals, so the text alone says which draft is which.
--
-- Everything here is lines in, lines out. An edit keeps the headings whole
-- or is refused; removing a heading's line removes its draft.
local M = {}

-- U+2063, invisible separator: nobody types it.
M.SEPARATOR = "\226\129\163"

---@class fathom.ListDraft
---@field id string
---@field lines string[] what is under the heading, blank lines included

---@class fathom.ListBlocks
---@field body string[]
---@field drafts fathom.ListDraft[]

---The heading line of a draft.
---@param id string
---@param label string what the reader sees
---@return string
function M.heading(id, label)
  return M.SEPARATOR .. id .. M.SEPARATOR .. label
end

---The id at the start of a heading line, and how many bytes to conceal.
---@param line string
---@return string|nil id
---@return integer|nil size
function M.heading_id(line)
  local id = line:match("^" .. M.SEPARATOR .. "([%w_%-]+)" .. M.SEPARATOR)
  if not id then
    return nil
  end
  return id, #id + 2 * #M.SEPARATOR
end

---A text without the blank lines around it. The first line keeps its
---indentation, which means something in code.
---@param text string
---@return string
function M.text_trim(text)
  local trimmed = text:gsub("%s+$", "")
  while trimmed:match("^[ \t]*\n") do
    trimmed = trimmed:gsub("^[ \t]*\n", "", 1)
  end
  return trimmed
end

---A text as the lines under a heading: a blank line on both sides, so it is
---a paragraph of its own to Vim (cip, dap).
---@param text string
---@return string[]
function M.text_lines(text)
  local lines = { "" }
  vim.list_extend(lines, vim.split(M.text_trim(text), "\n", { plain = true }))
  table.insert(lines, "")
  return lines
end

---@param lines string[]
---@return string
function M.lines_text(lines)
  return M.text_trim(table.concat(lines, "\n"))
end

---The buffer's lines. Every part keeps at least one line to write on.
---@param blocks fathom.ListBlocks
---@param headings table<string, string> heading lines by draft id
---@return string[]
function M.compose(blocks, headings)
  local lines = {}
  local function part_append(part)
    vim.list_extend(lines, #part > 0 and part or { "" })
  end
  part_append(blocks.body)
  for _, draft in ipairs(blocks.drafts) do
    table.insert(lines, headings[draft.id])
    part_append(draft.lines)
  end
  return lines
end

---Is a heading, or its id, inside the line? A lone separator is only a
---character somebody's text happens to have.
---@param line string
---@return boolean
local function heading_inside(line)
  return line:find(M.SEPARATOR .. "[%w_%-]+" .. M.SEPARATOR) ~= nil
end

---Split the buffer's lines at the headings. nil when a heading was changed,
---moved into another line, copied, or is not known.
---@param lines string[]
---@param headings table<string, string>
---@return fathom.ListBlocks|nil
function M.parse(lines, headings)
  local blocks = { body = {}, drafts = {} }
  local part = blocks.body
  local seen = {}
  for _, line in ipairs(lines) do
    if heading_inside(line) then
      local id = M.heading_id(line)
      if not id or seen[id] or headings[id] ~= line then
        return nil
      end
      seen[id] = true
      part = {}
      table.insert(blocks.drafts, { id = id, lines = part })
    else
      table.insert(part, line)
    end
  end
  return blocks
end

---The new lines without what is left of removed drafts: dd on a heading
---takes one line, and the text that was under it goes too. Lines that were
---there before are matched by a diff; an inserted line belongs with the line
---above it.
---@param lines_old string[]
---@param lines_new string[]
---@param removed table<string, boolean>
---@return string[]
local function leftovers_drop(lines_old, lines_new, removed)
  local dropped_old = {}
  local dropping = false
  for index, line in ipairs(lines_old) do
    local id = M.heading_id(line)
    if id then
      dropping = removed[id] == true
    end
    dropped_old[index] = dropping
  end
  local hunks = vim.text.diff(table.concat(lines_old, "\n") .. "\n", table.concat(lines_new, "\n") .. "\n", { result_type = "indices" })
  ---@cast hunks integer[][]
  local changed, shift_at = {}, {}
  for _, hunk in ipairs(hunks) do
    local start_old, count_old, start_new, count_new = unpack(hunk)
    for index = start_new, start_new + count_new - 1 do
      changed[index] = true
    end
    -- With a count of 0 the start is the line before the hunk.
    local next_old = count_old == 0 and start_old + 1 or start_old + count_old
    local next_new = count_new == 0 and start_new + 1 or start_new + count_new
    shift_at[next_new] = next_old - next_new
  end
  local kept = {}
  local shift = 0
  dropping = false
  for index, line in ipairs(lines_new) do
    shift = shift_at[index] or shift
    if M.heading_id(line) then
      dropping = false
    elseif not changed[index] then
      dropping = dropped_old[index + shift] == true
    end
    if not dropping then
      table.insert(kept, line)
    end
  end
  return kept
end

---How many separators are in lines that are not headings: a piece of a
---heading that was cut up leaves one.
---@param lines string[]
---@return integer
local function separators_loose(lines)
  local count = 0
  for _, line in ipairs(lines) do
    if not heading_inside(line) then
      local _, found = line:gsub(M.SEPARATOR, "")
      count = count + found
    end
  end
  return count
end

---Were comments put in another order with their text left behind (:m on a
---heading, :sort)? Moving whole comments is fine.
---@param before fathom.ListBlocks
---@param after fathom.ListBlocks
---@return boolean
local function text_left_behind(before, after)
  local texts, place = {}, {}
  for index, draft in ipairs(before.drafts) do
    texts[draft.id], place[draft.id] = M.lines_text(draft.lines), index
  end
  local reordered, changed = false, M.lines_text(before.body) ~= M.lines_text(after.body)
  local last = 0
  for _, draft in ipairs(after.drafts) do
    local index = place[draft.id]
    if index then
      reordered = reordered or index < last
      last = math.max(last, index)
      changed = changed or texts[draft.id] ~= M.lines_text(draft.lines)
    end
  end
  if reordered and changed then
    return true
  end
  -- :sort keeps the headings in order but gathers the text elsewhere.
  local emptied = 0
  for _, draft in ipairs(after.drafts) do
    if texts[draft.id] and texts[draft.id] ~= "" and M.lines_text(draft.lines) == "" then
      emptied = emptied + 1
    end
  end
  return emptied > 1 and changed and #M.lines_text(after.body) > #M.lines_text(before.body)
end

---@class fathom.ListEditOpts
---@field inserting boolean|nil the edit was made in insert mode
---@field history boolean|nil the lines are an earlier state, back by undo or redo: they are taken as they are
---@field texts table<string, string>|nil the text of each draft taken out of the list, by id

---Read an edit of the buffer. A heading is gone on purpose only when whole
---lines were deleted in normal or visual mode; replaced or emptied (cc) it
---counts as damaged. A heading pasted back brings its own text along, and the
---lines it landed on stay with the comment above.
---@param lines_old string[] the lines before the edit
---@param lines_new string[]
---@param headings table<string, string> of every draft shown so far, removed ones too
---@param opts fathom.ListEditOpts|nil
---@return fathom.ListBlocks|nil blocks nil when the edit damages a heading
---@return string[]|nil removed ids of the drafts whose heading was deleted
function M.edit_read(lines_old, lines_new, headings, opts)
  opts = opts or {}
  local blocks = M.parse(lines_new, headings)
  local before = M.parse(lines_old, headings)
  if not blocks or not before then
    return nil
  end
  local present, shown = {}, {}
  for _, draft in ipairs(blocks.drafts) do
    present[draft.id] = true
  end
  local removed, removed_set = {}, {}
  for _, draft in ipairs(before.drafts) do
    shown[draft.id] = true
    if not present[draft.id] then
      table.insert(removed, draft.id)
      removed_set[draft.id] = true
    end
  end
  if opts.history then
    return blocks, removed
  end
  if separators_loose(lines_new) > separators_loose(lines_old) and #removed > 0 then
    return nil
  end
  if #removed > 0 then
    if opts.inserting or #lines_new >= #lines_old then
      return nil
    end
    blocks = M.parse(leftovers_drop(lines_old, lines_new, removed_set), headings)
    if not blocks then
      return nil
    end
  end
  if text_left_behind(before, blocks) then
    return nil
  end
  local above = blocks.body
  for _, draft in ipairs(blocks.drafts) do
    local text = not shown[draft.id] and opts.texts and opts.texts[draft.id] or nil
    if text and M.lines_text(draft.lines) ~= M.text_trim(text) then
      vim.list_extend(above, draft.lines)
      draft.lines = M.text_lines(text)
    end
    above = draft.lines
  end
  return blocks, removed
end

---Make `buf` hold `lines`, replacing only the lines that differ, so the
---cursor and marks elsewhere stay.
---@param buf integer
---@param lines string[]
function M.buf_write(buf, lines)
  local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local first = 0
  while first < #current and first < #lines and current[first + 1] == lines[first + 1] do
    first = first + 1
  end
  local last = 0
  while last < #current - first and last < #lines - first and current[#current - last] == lines[#lines - last] do
    last = last + 1
  end
  if first == #current and first == #lines then
    return
  end
  vim.api.nvim_buf_set_lines(buf, first, #current - last, false, vim.list_slice(lines, first + 1, #lines - last))
end

---The draft a row is in: 0 for the review body, else its place in the list.
---@param lines string[]
---@param row integer 1-based
---@return integer
function M.index_at(lines, row)
  local index = 0
  for i = 1, math.min(row, #lines) do
    if M.heading_id(lines[i]) then
      index = index + 1
    end
  end
  return index
end

---The row to write on for a heading at `row`: the first line of its text
---that is not blank, else the last line under it.
---@param lines string[]
---@param row integer 1-based, a heading
---@return integer
function M.text_row(lines, row)
  local last = row
  for i = row + 1, #lines do
    if M.heading_id(lines[i]) then
      break
    end
    if vim.trim(lines[i]) ~= "" then
      return i
    end
    last = i
  end
  -- Between the two blank lines there is nothing yet: the first one after
  -- the gap under the heading.
  return math.min(last, row + 2)
end

return M
