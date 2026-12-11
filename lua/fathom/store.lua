local M = {}

local storage = require("fathom.storage")

---@class Comment
---@field id string
---@field file string
---@field line number
---@field line_end? number
---@field side? "old"|"new"
---@field type "note"|"suggestion"|"issue"|"praise"|"question"
---@field text string
---@field created_at number
---@field branch? string branch checked out when the comment was made
---@field outdated? boolean moving the review to a new head could not carry it; its lines are on the old head

---@type table<string, Comment[]>
M.comments = {}

local id_counter = 0
local loaded = false

---@return string
local function generate_id()
  id_counter = id_counter + 1
  return string.format("comment_%d_%d", os.time(), id_counter)
end

local function persist()
  storage.save(M.comments)
end

function M.reset()
  M.comments = {}
  id_counter = 0
  loaded = false
end

function M.load()
  if loaded then
    return
  end
  M.comments = storage.load()
  -- Update id_counter to avoid collisions
  for _, comments in pairs(M.comments) do
    for _, comment in ipairs(comments) do
      local num = tonumber(comment.id:match("comment_%d+_(%d+)"))
      if num and num > id_counter then
        id_counter = num
      end
    end
  end
  loaded = true
end

---@param file string
---@param line number
---@param type "note"|"suggestion"|"issue"|"praise"|"question"
---@param text string
---@param line_end? number
---@param side? "old"|"new"
---@return Comment
function M.add(file, line, type, text, line_end, side)
  if not M.comments[file] then
    M.comments[file] = {}
  end

  local comment = {
    id = generate_id(),
    file = file,
    line = line,
    line_end = (line_end and line_end ~= line) and line_end or nil,
    side = side or "new",
    type = type,
    text = text,
    created_at = os.time(),
    branch = storage.git_branch(),
  }

  table.insert(M.comments[file], comment)
  persist()
  return comment
end

---@param id string
---@return Comment|nil
function M.get(id)
  for _, comments in pairs(M.comments) do
    for _, comment in ipairs(comments) do
      if comment.id == id then
        return comment
      end
    end
  end
  return nil
end

---@param file string
---@param side? "old"|"new"
---@return Comment[]
function M.get_for_file(file, side)
  local comments = M.comments[file] or {}
  if not side then
    return comments
  end
  local filtered = {}
  for _, comment in ipairs(comments) do
    if comment.line == 0 or (comment.side or "new") == side then
      table.insert(filtered, comment)
    end
  end
  return filtered
end

---@param file string
---@return Comment|nil
function M.get_file_comment(file)
  local comments = M.comments[file] or {}
  for _, comment in ipairs(comments) do
    if comment.line == 0 then
      return comment
    end
  end
  return nil
end

---@param file string
---@param line number
---@param side? "old"|"new"
---@return Comment|nil
function M.get_at_line(file, line, side)
  local comments = M.comments[file] or {}
  for _, comment in ipairs(comments) do
    local line_end = comment.line_end or comment.line
    if line >= comment.line and line <= line_end then
      if not side or (comment.side or "new") == side then
        return comment
      end
    end
  end
  return nil
end

---@param file string
---@param start_line number
---@param end_line number
---@param side? "old"|"new"
---@return Comment|nil
function M.get_overlapping(file, start_line, end_line, side)
  local comments = M.comments[file] or {}
  for _, comment in ipairs(comments) do
    local c_end = comment.line_end or comment.line
    if comment.line <= end_line and c_end >= start_line then
      if not side or (comment.side or "new") == side then
        return comment
      end
    end
  end
  return nil
end

---@param id string
---@param text string
---@param new_type? "note"|"suggestion"|"issue"|"praise"|"question"
---@return boolean
function M.update(id, text, new_type)
  for _, comments in pairs(M.comments) do
    for _, comment in ipairs(comments) do
      if comment.id == id then
        comment.text = text
        if new_type then
          comment.type = new_type
        end
        persist()
        return true
      end
    end
  end
  return false
end

---Move a comment to new lines (used when the buffer it lives in was edited).
---@param id string
---@param line number
---@param line_end? number
---@return boolean
function M.move(id, line, line_end)
  local comment = M.get(id)
  if not comment then
    return false
  end
  comment.line = line
  comment.line_end = (line_end and line_end ~= line) and line_end or nil
  persist()
  return true
end

---Re-anchor a comment: its file, lines, side and outdated mark (moving the
---review to a new head, or fixing an outdated comment). Line 0 is a file
---comment. Fields left nil keep their value, except line_end and outdated,
---which are set as given.
---@param id string
---@param fields { file: string|nil, line: number|nil, line_end: number|nil, side: "old"|"new"|nil, outdated: boolean|nil }
---@return boolean
function M.relocate(id, fields)
  for file, comments in pairs(M.comments) do
    for i, comment in ipairs(comments) do
      if comment.id == id then
        local target = fields.file or file
        comment.line = fields.line or comment.line
        comment.line_end = (fields.line_end and fields.line_end ~= comment.line) and fields.line_end or nil
        comment.side = fields.side or comment.side
        comment.outdated = fields.outdated == true or nil
        if target ~= file then
          table.remove(comments, i)
          if #comments == 0 then
            M.comments[file] = nil
          end
          comment.file = target
          M.comments[target] = M.comments[target] or {}
          table.insert(M.comments[target], comment)
        end
        persist()
        return true
      end
    end
  end
  return false
end

---@param id string
---@return boolean
function M.delete(id)
  for file, comments in pairs(M.comments) do
    for i, comment in ipairs(comments) do
      if comment.id == id then
        table.remove(comments, i)
        if #comments == 0 then
          M.comments[file] = nil
        end
        persist()
        return true
      end
    end
  end
  return false
end

---@return Comment[]
function M.get_all()
  local all = {}
  for _, comments in pairs(M.comments) do
    for _, comment in ipairs(comments) do
      table.insert(all, comment)
    end
  end
  table.sort(all, function(a, b)
    if a.file ~= b.file then
      return a.file < b.file
    end
    return a.line < b.line
  end)
  return all
end

---@return table<string, Comment[]>
function M.get_all_by_file()
  return M.comments
end

---@return number
function M.count()
  local count = 0
  for _, comments in pairs(M.comments) do
    count = count + #comments
  end
  return count
end

---Comments made on other branches than `branch`, grouped by branch name.
---@param branch string|nil
---@return table<string, number> counts by branch
function M.count_from_other_branches(branch)
  local counts = {}
  for _, comments in pairs(M.comments) do
    for _, comment in ipairs(comments) do
      if comment.branch and branch and comment.branch ~= branch then
        counts[comment.branch] = (counts[comment.branch] or 0) + 1
      end
    end
  end
  return counts
end

---Archive the persisted file and start over. Nothing is deleted outright.
---@return string|nil archived file path
function M.archive_and_clear()
  local archived = storage.archive()
  M.reset()
  storage.clear()
  require("fathom.reviewed").reset()
  return archived
end

function M.clear()
  M.archive_and_clear()
end

return M
