-- A pull request's review focus: the files to read first (Core, in order),
-- then Peripheral, each with its author's one-sentence intent. :Review N
-- reads it from the PR body's "## Review focus" section as
-- { core = { { path, intent? } }, peripheral = { ... } }; paths may be globs.
local M = {}

---@class ReviewFocusEntry
---@field path string
---@field intent? string
---@field match fun(path: string): boolean

---@class ReviewFocus
---@field core ReviewFocusEntry[]
---@field peripheral ReviewFocusEntry[]

---@param pattern string
---@return fun(path: string): boolean
local function matcher(pattern)
  if pattern:sub(-1) == "/" then
    return function(path)
      return path:sub(1, #pattern) == pattern
    end
  end
  if not pattern:find("[*?%[{]") then
    return function(path)
      return path == pattern
    end
  end
  local ok, glob = pcall(vim.glob.to_lpeg, pattern)
  if not ok then
    return function(path)
      return path == pattern
    end
  end
  return function(path)
    return glob:match(path) ~= nil
  end
end

---@param list any
---@return ReviewFocusEntry[]
local function entries(list)
  local result = {}
  for _, item in ipairs(type(list) == "table" and list or {}) do
    if type(item) == "table" and type(item.path) == "string" and item.path ~= "" then
      local intent = type(item.intent) == "string" and vim.trim(item.intent) or ""
      table.insert(result, { path = item.path, intent = intent ~= "" and intent or nil, match = matcher(item.path) })
    end
  end
  return result
end

---@param path string
---@return ReviewFocus|nil nil when the file is missing, invalid or lists no files
function M.read(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or #lines == 0 then
    return nil
  end
  local ok_json, data = pcall(vim.json.decode, table.concat(lines, "\n"), { luanil = { object = true, array = true } })
  if not ok_json or type(data) ~= "table" then
    return nil
  end
  return M.from_table(data)
end

---@param data table { core = { { path, intent? } }, peripheral = { ... } }
---@return ReviewFocus|nil nil when it lists no files
function M.from_table(data)
  local focus = { core = entries(data.core), peripheral = entries(data.peripheral) }
  if #focus.core == 0 and #focus.peripheral == 0 then
    return nil
  end
  return focus
end

---@param line string
---@param in_comment boolean
---@return string text, boolean in_comment
local function strip_html_comments(line, in_comment)
  local text = {}
  while line ~= "" do
    if in_comment then
      local i = line:find("-->", 1, true)
      if not i then
        break
      end
      line, in_comment = line:sub(i + 3), false
    else
      local i = line:find("<!--", 1, true)
      if not i then
        table.insert(text, line)
        break
      end
      table.insert(text, line:sub(1, i - 1))
      line, in_comment = line:sub(i + 4), true
    end
  end
  return table.concat(text), in_comment
end

local SEPARATORS = { "—", "–", "--", "-", ":" }

---@param intent string
---@return string|nil
local function clean_intent(intent)
  intent = intent:gsub("^[ \t]+", "")
  for _, sep in ipairs(SEPARATORS) do
    if intent:sub(1, #sep) == sep then
      intent = intent:sub(#sep + 1)
      break
    end
  end
  intent = vim.trim(intent)
  return intent ~= "" and intent or nil
end

---The "## Review focus" section of a PR body as { core = { { path, intent? } },
---peripheral = { ... } }. nil when the section is missing or lists no files.
---@param body string|nil
---@return table|nil
function M.parse_body(body)
  local result = { core = {}, peripheral = {} }
  local seen, count = {}, 0
  local in_comment, in_focus, section = false, false, nil
  for line in ((body or ""):gsub("\r", "") .. "\n"):gmatch("(.-)\n") do
    local text
    text, in_comment = strip_html_comments(line, in_comment)
    local lower = text:lower()
    if lower:match("^##[ \t]+review focus[ \t]*$") then
      in_focus, section = true, nil
    elseif in_focus and (text:match("^#[ \t]") or text:match("^##[ \t]")) then
      in_focus = false
    elseif in_focus and text:match("^###[ \t]") then
      local name = vim.trim(lower:gsub("^###[ \t]+", ""))
      section = (name == "core" or name == "peripheral") and name or nil
    elseif in_focus and section then
      local path, rest = text:match("^[ \t]*[-*+][ \t]+`([^`]+)`(.*)$")
      if path then
        path = path:gsub("^%./", "")
        if not seen[path] then
          seen[path], count = true, count + 1
          table.insert(result[section], { path = path, intent = clean_intent(rest) })
        end
      end
    end
  end
  return count > 0 and result or nil
end

---@type table|nil
local session_data = nil

---The focus for the next review, as parse_body returns it; nil clears it.
---@param data table|nil
function M.set(data)
  session_data = data
end

---The focus to use: config.focus.file, else the one set for this review. nil
---while the option is off.
---@return ReviewFocus|nil
function M.current()
  local cfg = require("review.config").get().focus or {}
  if not cfg.enabled then
    return nil
  end
  if cfg.file and cfg.file ~= "" then
    return M.read(cfg.file)
  end
  return session_data and M.from_table(session_data) or nil
end

---Where a file sits in the focus. An exact path beats a glob; otherwise the
---first entry that matches wins, Core before Peripheral.
---@param focus ReviewFocus
---@param path string
---@return { rank: integer, core: boolean, intent?: string }|nil
function M.entry_for(focus, path)
  local lists = { { focus.core, 0, true }, { focus.peripheral, #focus.core, false } }
  for _, exact in ipairs({ true, false }) do
    for _, list in ipairs(lists) do
      for i, entry in ipairs(list[1]) do
        if exact and entry.path == path or not exact and entry.match(path) then
          return { rank = list[2] + i, core = list[3], intent = entry.intent }
        end
      end
    end
  end
  return nil
end

---Order each group's files in place: Core in listed order, then Peripheral,
---then the rest in their existing order.
---@param focus ReviewFocus
---@param status_result table codediff's { unstaged, staged, conflicts }
---@return boolean changed
function M.sort(focus, status_result)
  local changed = false
  for _, group in ipairs({ "conflicts", "unstaged", "staged" }) do
    local files = status_result[group]
    if type(files) == "table" and #files > 1 then
      local keyed = {}
      for i, file in ipairs(files) do
        local entry = M.entry_for(focus, file.path)
        keyed[i] = { file = file, rank = entry and entry.rank or math.huge, index = i }
      end
      table.sort(keyed, function(a, b)
        if a.rank ~= b.rank then
          return a.rank < b.rank
        end
        return a.index < b.index
      end)
      for i, item in ipairs(keyed) do
        if files[i] ~= item.file then
          files[i], changed = item.file, true
        end
      end
    end
  end
  return changed
end

-- Focus by explorer; false once an explorer was seen without one.
local by_explorer = setmetatable({}, { __mode = "k" })

---@param explorer table
---@param path string|nil
---@return { rank: integer, core: boolean, intent?: string }|nil
function M.entry(explorer, path)
  local focus = explorer and by_explorer[explorer]
  if not focus or not path then
    return nil
  end
  if focus.cache[path] == nil then
    focus.cache[path] = M.entry_for(focus, path) or false
  end
  return focus.cache[path] or nil
end

---@param explorer table
---@return boolean
function M.active(explorer)
  return explorer ~= nil and by_explorer[explorer] and true or false
end

---Read the focus and reorder the explorer's files, now and on every refresh.
---codediff builds its tree from data.status_result in list order, so sorting
---that before each rebuild orders the rows and <Tab>/]f with them.
---@param explorer table
---@return boolean reordered true when this first attach changed the order
function M.attach(explorer)
  if by_explorer[explorer] ~= nil then
    return false
  end
  local focus = M.current()
  by_explorer[explorer] = focus or false
  if not focus then
    return false
  end
  focus.cache = {}

  -- codediff compares each refresh with the sorted list, so it always sees a
  -- change; only rebuild when the sorted list really differs.
  local last = nil
  local inner = explorer.on_data or function() end
  explorer.on_data = function(value, changes)
    if changes and changes.list and value.status_result then
      M.sort(focus, value.status_result)
      if vim.deep_equal(value.status_result, last) then
        changes = vim.tbl_extend("force", changes, { list = false })
      end
      last = vim.deepcopy(value.status_result)
    end
    return inner(value, changes)
  end

  local status = explorer.data.status_result
  if not status then
    return false
  end
  local changed = M.sort(focus, status)
  last = vim.deepcopy(status)
  if changed then
    require("codediff.ui.explorer.tree").rebuild(explorer)
  end
  return changed
end

return M
