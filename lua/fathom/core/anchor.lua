-- Anchors against unified diffs, as pure functions over `git diff` text.
--
-- An anchor is { commit, path, side, line, line_end } for a line comment or
-- { commit, path } for a file comment. `side` is GitHub's: "RIGHT" is the
-- new version of the file, "LEFT" the old.
--
-- Two questions:
--   anchor_classify: would GitHub take this as a line comment against the
--     PR's diff? Else as a file comment? Else it belongs in the review body.
--   anchor_carry: given the diff from the review's commit A to a new commit
--     B, where does the anchor land in B? A line that only shifted is
--     followed, a renamed file is followed, an edited or deleted line cannot
--     be carried.

local M = {}

---@class fathom.Anchor
---@field commit string
---@field path string
---@field side? "LEFT"|"RIGHT"
---@field line? integer
---@field line_end? integer

---@class fathom.DiffLine
---@field kind " "|"+"|"-"
---@field old? integer line number on the old side (context and deletions)
---@field new? integer line number on the new side (context and additions)

---@class fathom.DiffHunk
---@field old_start integer
---@field old_count integer
---@field new_start integer
---@field new_count integer
---@field lines fathom.DiffLine[]

---@class fathom.DiffFile
---@field old_path string|nil nil for an added file
---@field new_path string|nil nil for a deleted file
---@field status "modified"|"added"|"deleted"|"renamed"|"copied"
---@field binary boolean
---@field hunks fathom.DiffHunk[]

-- The `git diff` options for text that anchors are checked against or carried
-- through. Each settles what the user's git config would change: colors, an
-- external diff or textconv (lines of another text), the a/ and b/ prefixes
-- the parser strips, the context GitHub shows around a change, and following
-- renames.
M.DIFF_ARGS = {
  "--no-color",
  "--no-ext-diff",
  "--no-textconv",
  "--src-prefix=a/",
  "--dst-prefix=b/",
  "--unified=3",
  "--inter-hunk-context=0",
  "--submodule=short",
  "--no-relative",
  "-M",
}

local C_ESCAPES = { a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v", ["\\"] = "\\", ['"'] = '"' }

---Undo git's C-style quoting of a path ("\"caf\\303\\251.txt\"").
---@param text string
---@return string
local function path_unquote(text)
  if text:sub(1, 1) ~= '"' or text:sub(-1) ~= '"' or #text < 2 then
    return text
  end
  local inner = text:sub(2, -2)
  -- One escape after the other: \\101 is a backslash and "101", not "A".
  local out, at = {}, 1
  while at <= #inner do
    local octal = inner:match("^\\([0-3][0-7][0-7])", at)
    local char = not octal and inner:match("^\\(.)", at)
    if octal then
      table.insert(out, string.char(tonumber(octal, 8)))
      at = at + 4
    elseif char then
      table.insert(out, C_ESCAPES[char] or char)
      at = at + 2
    else
      table.insert(out, inner:sub(at, at))
      at = at + 1
    end
  end
  return table.concat(out)
end

---Path from a "--- a/x" or "+++ b/x" line, given what follows the marker; nil
---for /dev/null.
---@param text string
---@return string|nil
function M.path_from_marker(text)
  text = text:gsub("\t.*$", "")
  if text == "/dev/null" then
    return nil
  end
  text = path_unquote(text)
  return (text:gsub("^[ab]/", ""))
end

---Paths from "diff --git a/x b/y". Unquoted names with spaces are ambiguous;
---when both sides are the same path the line is "a/P b/P", so split there.
---@param rest string
---@return string|nil old_path
---@return string|nil new_path
local function paths_from_diff_git(rest)
  local quoted_old, quoted_new = rest:match('^(".-[^\\]") (".*")$')
  if quoted_old then
    return M.path_from_marker(quoted_old), M.path_from_marker(quoted_new)
  end
  local half = (#rest - 1) / 2
  if half == math.floor(half) then
    local old, new = rest:sub(1, half), rest:sub(half + 2)
    if old:sub(3) == new:sub(3) and old:sub(1, 2) == "a/" and new:sub(1, 2) == "b/" then
      return old:sub(3), new:sub(3)
    end
  end
  local old, new = rest:match("^a/(.-) b/(.*)$")
  return old, new
end

---@param file fathom.DiffFile|nil
---@param files fathom.DiffFile[]
local function file_finish(file, files)
  if not file then
    return
  end
  if file.status == "modified" then
    if file.old_path == nil and file.new_path ~= nil then
      file.status = "added"
    elseif file.new_path == nil and file.old_path ~= nil then
      file.status = "deleted"
    elseif file.old_path ~= file.new_path then
      file.status = "renamed"
    end
  end
  table.insert(files, file)
end

---Parse `git diff` output into files and hunks. Tolerates CRLF, "\ No newline
---at end of file", binary files, pure renames and mode changes. Text that is
---not a diff gives an empty list.
---@param diff_text string
---@return fathom.DiffFile[]
function M.diff_parse(diff_text)
  ---@type fathom.DiffFile[]
  local files = {}
  if type(diff_text) ~= "string" or diff_text == "" then
    return files
  end

  ---@type fathom.DiffFile|nil
  local file = nil
  ---@type fathom.DiffHunk|nil
  local hunk = nil
  local old_line, new_line, old_left, new_left = 0, 0, 0, 0

  for raw in (diff_text .. "\n"):gmatch("(.-)\n") do
    local line = raw:gsub("\r$", "")
    local in_hunk_body = hunk and (old_left > 0 or new_left > 0)

    if in_hunk_body and old_left > 0 and new_left > 0 and (line:sub(1, 1) == " " or line == "") then
      table.insert(hunk.lines, { kind = " ", old = old_line, new = new_line })
      old_line, new_line = old_line + 1, new_line + 1
      old_left, new_left = old_left - 1, new_left - 1
    elseif in_hunk_body and old_left > 0 and line:sub(1, 1) == "-" then
      table.insert(hunk.lines, { kind = "-", old = old_line })
      old_line, old_left = old_line + 1, old_left - 1
    elseif in_hunk_body and new_left > 0 and line:sub(1, 1) == "+" then
      table.insert(hunk.lines, { kind = "+", new = new_line })
      new_line, new_left = new_line + 1, new_left - 1
    elseif line:sub(1, 1) == "\\" then
      -- "\ No newline at end of file"
    elseif line:match("^diff %-%-git ") then
      file_finish(file, files)
      hunk = nil
      old_left, new_left = 0, 0
      local old_path, new_path = paths_from_diff_git(line:sub(12))
      file = { old_path = old_path, new_path = new_path, status = "modified", binary = false, hunks = {} }
    elseif file and line:match("^@@ ") then
      local os_, oc, ns, nc = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
      if os_ then
        hunk = {
          old_start = tonumber(os_),
          old_count = oc == "" and 1 or tonumber(oc),
          new_start = tonumber(ns),
          new_count = nc == "" and 1 or tonumber(nc),
          lines = {},
        }
        table.insert(file.hunks, hunk)
        old_line, new_line = hunk.old_start, hunk.new_start
        old_left, new_left = hunk.old_count, hunk.new_count
      end
    elseif file and not hunk then
      if line:match("^%-%-%- ") then
        file.old_path = M.path_from_marker(line:sub(5))
      elseif line:match("^%+%+%+ ") then
        file.new_path = M.path_from_marker(line:sub(5))
      elseif line:match("^new file mode") then
        file.old_path = nil
        file.status = "added"
      elseif line:match("^deleted file mode") then
        file.new_path = nil
        file.status = "deleted"
      elseif line:match("^rename from ") then
        file.old_path = path_unquote(line:sub(13))
        file.status = "renamed"
      elseif line:match("^rename to ") then
        file.new_path = path_unquote(line:sub(11))
        file.status = "renamed"
      elseif line:match("^copy from ") then
        file.old_path = path_unquote(line:sub(11))
        file.status = "copied"
      elseif line:match("^copy to ") then
        file.new_path = path_unquote(line:sub(9))
        file.status = "copied"
      elseif line:match("^Binary files ") or line:match("^GIT binary patch") then
        file.binary = true
      end
    end
  end
  file_finish(file, files)
  return files
end

---@param diff string|fathom.DiffFile[]
---@return fathom.DiffFile[]
local function diff_files(diff)
  if type(diff) == "table" then
    return diff
  end
  return M.diff_parse(diff)
end

---The file entry whose given side has `path`.
---@param files fathom.DiffFile[]
---@param path string
---@param side "LEFT"|"RIGHT"
---@return fathom.DiffFile|nil
local function file_by_side(files, path, side)
  for _, file in ipairs(files) do
    local file_path = side == "LEFT" and file.old_path or file.new_path
    if file_path == path then
      return file
    end
  end
  return nil
end

---Is `path` in the diff on either side?
---@param files fathom.DiffFile[]
---@param path string
---@return fathom.DiffFile|nil
local function file_by_any_side(files, path)
  return file_by_side(files, path, "RIGHT") or file_by_side(files, path, "LEFT")
end

---Index of the hunk that covers `line` on `side`, nil if none.
---@param file fathom.DiffFile
---@param side "LEFT"|"RIGHT"
---@param line integer
---@return integer|nil
local function hunk_index_covering(file, side, line)
  for index, hunk in ipairs(file.hunks) do
    local start = side == "LEFT" and hunk.old_start or hunk.new_start
    local count = side == "LEFT" and hunk.old_count or hunk.new_count
    if count > 0 and line >= start and line < start + count then
      return index
    end
  end
  return nil
end

---@param anchor any
---@return boolean
function M.anchor_is_line(anchor)
  return type(anchor) == "table" and type(anchor.line) == "number"
end

---Where a draft can go on GitHub, given the PR's diff at the review's commit:
---"line" when the line (and line_end, in the same hunk) is inside a hunk on
---its side; "file" when the file is in the diff; "body" otherwise.
---@param diff string|fathom.DiffFile[] `git diff base...commit` text or its parse
---@param anchor fathom.Anchor
---@return "line"|"file"|"body"
function M.anchor_classify(diff, anchor)
  if type(anchor) ~= "table" or type(anchor.path) ~= "string" or anchor.path == "" then
    return "body"
  end
  local files = diff_files(diff)
  if not file_by_any_side(files, anchor.path) then
    return "body"
  end
  if not M.anchor_is_line(anchor) then
    return "file"
  end
  local side = anchor.side == "LEFT" and "LEFT" or "RIGHT"
  local file = file_by_side(files, anchor.path, side)
  if not file then
    return "file"
  end
  local first = anchor.line
  local last = anchor.line_end or anchor.line
  if last < first then
    return "file"
  end
  local first_hunk = hunk_index_covering(file, side, first)
  if not first_hunk then
    return "file"
  end
  if hunk_index_covering(file, side, last) ~= first_hunk then
    return "file"
  end
  return "line"
end

---The path GitHub lists an anchor's file under. An old-side anchor on a
---renamed file has the old path, but the PR's files have only the new one.
---(GitHub takes a thread on either, and keeps the path it was given.)
---@param diff string|fathom.DiffFile[] `git diff base...commit` text or its parse
---@param anchor fathom.Anchor
---@return string
function M.path_listed(diff, anchor)
  local files = diff_files(diff)
  local on_old_line = M.anchor_is_line(anchor) and anchor.side == "LEFT"
  local file = on_old_line and file_by_side(files, anchor.path, "LEFT") or file_by_any_side(files, anchor.path)
  if file and file.status == "renamed" and file.old_path == anchor.path and file.new_path then
    return file.new_path
  end
  return anchor.path
end

---Map one old-side line of `file` to its new-side number.
---@param file fathom.DiffFile
---@param line integer
---@return integer|nil new line, nil when the line was deleted or edited
local function line_carry(file, line)
  local delta = 0
  for _, hunk in ipairs(file.hunks) do
    local first = hunk.old_count == 0 and hunk.old_start + 1 or hunk.old_start
    local last = hunk.old_start + hunk.old_count - 1
    if line < first then
      return line + delta
    end
    if line <= last then
      for _, diff_line in ipairs(hunk.lines) do
        if diff_line.old == line then
          return diff_line.kind == " " and diff_line.new or nil
        end
      end
      return nil
    end
    delta = delta + hunk.new_count - hunk.old_count
  end
  return line + delta
end

---Carry an anchor through one diff: follow its file's rename and, for a
---line anchor, its lines. `carried` is the anchor with its new commit.
---@param files fathom.DiffFile[]
---@param anchor fathom.Anchor
---@param carried fathom.Anchor
---@return fathom.Anchor|nil
---@return string|nil reason
local function carry_through(files, anchor, carried)
  local file = nil
  for _, candidate in ipairs(files) do
    if candidate.old_path == anchor.path and candidate.status ~= "copied" then
      file = candidate
      break
    end
  end
  if not file then
    return carried
  end
  if file.status == "deleted" or file.new_path == nil then
    return nil, anchor.path .. " was deleted"
  end
  carried.path = file.new_path

  if not M.anchor_is_line(anchor) then
    return carried
  end

  if file.binary then
    -- "Binary files differ" (also for a text file marked -diff): no hunks to
    -- tell where the lines went.
    return nil, anchor.path .. " changed, and git shows no lines for it"
  end

  local first = anchor.line
  local last = anchor.line_end or anchor.line
  if last < first then
    return nil, "line_end is before line"
  end
  local first_new = line_carry(file, first)
  if not first_new then
    return nil, string.format("%s:%d changed", anchor.path, first)
  end
  for line = first + 1, last do
    if not line_carry(file, line) then
      return nil, string.format("%s:%d changed", anchor.path, line)
    end
  end
  local last_new = line_carry(file, last)
  if last_new - first_new ~= last - first then
    return nil, string.format("%s:%d-%d had lines added inside", anchor.path, first, last)
  end
  carried.line = first_new
  if anchor.line_end then
    carried.line_end = last_new
  end
  return carried
end

---Carry an anchor from commit A to commit B, given `git diff A B`.
---Returns the anchor at B, or nil and a reason when it cannot be carried
---(the draft is then outdated). RIGHT-side lines follow insertions and
---deletions above them and renamed files; a deleted or edited line, a line
---added inside the range, or a deleted file cannot be carried. LEFT-side
---lines are on the PR's base, which A..B does not describe: they are carried
---the same way through `base_diff` (`git diff old_base new_base`, the merge
---bases with the base branch), and only change commit without it (the base
---did not move).
---@param diff string|fathom.DiffFile[] `git diff A B` text or its parse
---@param anchor fathom.Anchor anchored at A
---@param commit_to string B
---@param base_diff string|fathom.DiffFile[]|nil `git diff old_base new_base`, when the base moved
---@return fathom.Anchor|nil
---@return string|nil reason
function M.anchor_carry(diff, anchor, commit_to, base_diff)
  if type(anchor) ~= "table" or type(anchor.path) ~= "string" or anchor.path == "" then
    return nil, "anchor has no path"
  end
  if type(commit_to) ~= "string" or commit_to == "" then
    return nil, "no commit to carry to"
  end
  local carried = vim.deepcopy(anchor)
  carried.commit = commit_to

  if M.anchor_is_line(anchor) and anchor.side == "LEFT" then
    if base_diff == nil then
      return carried
    end
    return carry_through(diff_files(base_diff), anchor, carried)
  end
  return carry_through(diff_files(diff), anchor, carried)
end

return M
