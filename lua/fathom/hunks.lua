-- Hunks per file in the explorer, split into added, changed and removed.
local M = {}

local anchor = require("fathom.core.anchor")

---Count the hunks in `git diff -U0` output by the file they belong to.
---@param lines string[]
---@return table<string, { added: integer, changed: integer, removed: integer }>
function M.parse(lines)
  local counts, old_path, path, in_header = {}, nil, nil, false
  for _, line in ipairs(lines) do
    if line:sub(1, 11) == "diff --git " then
      old_path, path, in_header = nil, nil, true
    elseif in_header and line:sub(1, 4) == "--- " then
      old_path = anchor.path_from_marker(line:sub(5))
    elseif in_header and line:sub(1, 4) == "+++ " then
      path = anchor.path_from_marker(line:sub(5)) or old_path
    elseif path and line:sub(1, 3) == "@@ " then
      in_header = false
      local old_len = line:match("^@@ %-%d+,(%d+)") or "1"
      local new_len = line:match("^@@ %-[%d,]+ %+%d+,(%d+)") or "1"
      local kind = old_len == "0" and "added" or new_len == "0" and "removed" or "changed"
      counts[path] = counts[path] or { added = 0, changed = 0, removed = 0 }
      counts[path][kind] = counts[path][kind] + 1
    end
  end
  return counts
end

---The `git diff` arguments for one explorer group, or nil when it has none.
---@param data table explorer data
---@param group string
---@return string[]|nil
local function diff_args(data, group)
  if data.base_revision then
    local target = data.target_revision
    if target and target ~= "WORKING" then
      return { data.base_revision, target }
    end
    return { data.base_revision }
  elseif group == "staged" then
    return { "--cached" }
  elseif group == "unstaged" then
    return {}
  end
  return nil
end

-- Counts by group, computed once per event-loop tick: an explorer render
-- asks for each row in the same tick.
local memo = nil

---@param explorer table
---@param file { path: string, group: string, status?: string }
---@return { added: integer, changed: integer, removed: integer }|nil
function M.for_file(explorer, file)
  local data = explorer.data
  if not data.git_root then
    return nil
  end
  if not (memo and memo.explorer == explorer) then
    memo = { explorer = explorer, groups = {} }
    vim.schedule(function()
      memo = nil
    end)
  end
  local counts = memo.groups[file.group]
  if not counts then
    local args = diff_args(data, file.group)
    if not args then
      return nil
    end
    local cmd = { "git", "-C", data.git_root, "diff" }
    vim.list_extend(cmd, anchor.DIFF_ARGS)
    table.insert(cmd, "--unified=0")
    vim.list_extend(cmd, args)
    local out = vim.fn.systemlist(cmd)
    counts = vim.v.shell_error == 0 and M.parse(out) or {}
    memo.groups[file.group] = counts
  end
  if counts[file.path] then
    return counts[file.path]
  end
  -- Untracked files have no diff: the whole file is one added hunk
  if file.status == "??" then
    return { added = 1, changed = 0, removed = 0 }
  end
  return nil
end

return M
