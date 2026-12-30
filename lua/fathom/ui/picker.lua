-- The pickers of local reviews, a branch (:Fathom branch) and a range of
-- commits (:Fathom commits), and the one a merged PR opens with, the commit
-- to compare against. Floats of fathom's own, so their keys are plain
-- ones: <CR> picks, q and <Esc> cancel.
local M = {}

local frame = require("fathom.ui.frame")
local repo = require("fathom.repo")

local namespace = vim.api.nvim_create_namespace("fathom_picker")

-- The widest a picker gets, and how many rows it shows before scrolling.
M.WIDTH_MAX = 120
M.ROWS_MAX = 18
M.COMMITS_LIMIT = 50

---@param message string
---@param level integer
local function notify(message, level)
  vim.notify(message, level, { title = "fathom.nvim" })
end

---@class fathom.PickerRow
---@field text string
---@field spans { [1]: integer, [2]: integer, [3]: string }[] byte start, byte end, group

---@class fathom.PickerList
---@field buf integer
---@field win integer
---@field close fun()

---Open a centered list float with `title` above and `footer` below; the
---cursor is in it, on whole rows.
---@param title string
---@param footer string
---@param row_count integer
---@return fathom.PickerList
local function list_open(title, footer, row_count)
  local width = math.min(M.WIDTH_MAX, vim.o.columns - 10)
  local height = math.max(1, math.min(M.ROWS_MAX, row_count, vim.o.lines - 12))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " " .. title .. " ",
    title_pos = "center",
    footer = " " .. footer .. " ",
    footer_pos = "center",
  })
  vim.wo[win].cursorline = true
  local list = { buf = buf, win = win }
  function list.close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  return list
end

---Show `rows` in the list, each cut to the window's width.
---@param list fathom.PickerList
---@param rows fathom.PickerRow[]
local function list_paint(list, rows)
  local width = vim.api.nvim_win_get_width(list.win)
  local lines = {}
  for index, row in ipairs(rows) do
    lines[index] = frame.text_truncate(row.text, width)
  end
  vim.bo[list.buf].modifiable = true
  vim.api.nvim_buf_set_lines(list.buf, 0, -1, false, lines)
  vim.bo[list.buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(list.buf, namespace, 0, -1)
  for index, row in ipairs(rows) do
    local line_length = #lines[index]
    for _, span in ipairs(row.spans) do
      local col_start, col_end = math.min(span[1], line_length), math.min(span[2], line_length)
      if col_end > col_start then
        vim.api.nvim_buf_set_extmark(list.buf, namespace, index - 1, col_start, { end_col = col_end, hl_group = span[3] })
      end
    end
  end
end

---@param list fathom.PickerList
---@param lhs string[]
---@param fn fun()
local function list_map(list, lhs, fn)
  for _, key in ipairs(lhs) do
    vim.keymap.set("n", key, fn, { buffer = list.buf, nowait = true })
  end
end

---@param list fathom.PickerList
---@return integer
local function list_row(list)
  return vim.api.nvim_win_get_cursor(list.win)[1]
end

-- Branches -------------------------------------------------------------------------------

---@param branch fathom.RepoBranch
---@return fathom.PickerRow
function M.branch_row(branch)
  local name = branch.current and (branch.name .. " (current)") or branch.name
  local meta = "(" .. branch.date .. ")"
  local text = name .. "  " .. branch.subject .. " " .. meta
  return {
    text = text,
    spans = {
      { 0, #name, "FathomPickerHash" },
      { #text - #meta, #text, "FathomPickerMeta" },
    },
  }
end

---@class fathom.BranchPickOpts
---@field title string|nil
---@field exclude string|nil a branch to leave out
---@field preferred string|nil the branch the cursor starts on

---Pick a branch of the cwd's repository; `on_pick` gets its name, or nil
---when the picker is cancelled.
---@param on_pick fun(branch: string|nil)
---@param opts fathom.BranchPickOpts|nil
function M.branch_pick(on_pick, opts)
  opts = opts or {}
  local root = repo.root()
  if not root then
    notify("Not in a git repository", vim.log.levels.ERROR)
    return
  end
  local branches = vim.tbl_filter(function(branch)
    return branch.name ~= opts.exclude
  end, repo.branches_list(root))
  if #branches == 0 then
    notify(opts.exclude and "No branches available to use as a base" or "No branches found", vim.log.levels.WARN)
    return
  end

  local list = list_open(opts.title or "Select branch to review", "<CR> select | q quit", #branches)
  list_paint(list, vim.tbl_map(M.branch_row, branches))
  for index, branch in ipairs(branches) do
    if branch.name == opts.preferred then
      vim.api.nvim_win_set_cursor(list.win, { index, 0 })
      break
    end
  end

  local function finish(branch)
    list.close()
    on_pick(branch)
  end
  list_map(list, { "<CR>" }, function()
    local branch = branches[list_row(list)]
    finish(branch and branch.name or nil)
  end)
  list_map(list, { "q", "<Esc>" }, function()
    finish(nil)
  end)
end

-- Commits --------------------------------------------------------------------------------

---@param commit fathom.RepoCommit
---@param selected boolean
---@return fathom.PickerRow
function M.commit_row(commit, selected)
  local box = selected and "[x]" or "[ ]"
  local meta = "(" .. commit.author .. ", " .. commit.date .. ")"
  local text = table.concat({ box, commit.hash_short, commit.subject, meta }, " ")
  local hash_start = #box + 1
  local spans = {
    { hash_start, hash_start + #commit.hash_short, "FathomPickerHash" },
    { #text - #meta, #text, "FathomPickerMeta" },
  }
  if selected then
    table.insert(spans, 1, { 0, #box, "FathomPickerSelected" })
  end
  return { text = text, spans = spans }
end

---What a commit's changes are compared against: its parent, or for the
---first commit of a history the empty tree.
---@param root string
---@param rev string
---@return string
function M.revision_before(root, rev)
  if repo.ref_exists(rev .. "^", root) or not repo.ref_exists(rev, root) then
    return rev .. "^"
  end
  local result = vim.system({ "git", "-C", root, "hash-object", "-t", "tree", "--stdin" }, { text = true, stdin = "" }):wait()
  return result.code == 0 and vim.trim(result.stdout) or rev .. "^"
end

---The revisions a picked range of rows diffs: what comes before the oldest
---commit, and the newest commit. Rows are newest first.
---@param commits fathom.RepoCommit[]
---@param row_first integer
---@param row_last integer
---@param root string|nil the repository, to tell a first commit
---@return string rev_old
---@return string rev_new
function M.commit_range_revisions(commits, row_first, row_last, root)
  local row_newest, row_oldest = math.min(row_first, row_last), math.max(row_first, row_last)
  local oldest = commits[row_oldest].hash
  return root and M.revision_before(root, oldest) or oldest .. "^", commits[row_newest].hash
end

---Pick a range of the last commits: <Space> marks its ends, r clears them,
---<CR> takes the range (or the commit under the cursor). `on_pick` gets the
---two revisions to diff; nothing when the picker is cancelled.
---@param on_pick fun(rev_old: string, rev_new: string)
function M.commits_pick(on_pick)
  local root = repo.root()
  if not root then
    notify("Not in a git repository", vim.log.levels.ERROR)
    return
  end
  local commits = repo.commits_list(root, M.COMMITS_LIMIT)
  if #commits == 0 then
    notify("No commits found", vim.log.levels.WARN)
    return
  end

  local list = list_open("Select commits to review", "<Space> select range | r reset | <CR> confirm | q quit", #commits)
  ---@type { first: integer, last: integer }|nil
  local range = nil

  local function paint()
    local rows = {}
    for index, commit in ipairs(commits) do
      local selected = range ~= nil and index >= math.min(range.first, range.last) and index <= math.max(range.first, range.last)
      rows[index] = M.commit_row(commit, selected)
    end
    list_paint(list, rows)
  end
  paint()
  -- The cursor sits inside the box, whatever moves it.
  vim.api.nvim_win_set_cursor(list.win, { 1, 1 })
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = list.buf,
    callback = function()
      pcall(vim.api.nvim_win_set_cursor, list.win, { list_row(list), 1 })
    end,
  })

  list_map(list, { "<Space>" }, function()
    local row = list_row(list)
    if not range then
      range = { first = row, last = row }
    elseif range.first == row and range.last == row then
      range = nil
    else
      range.last = row
    end
    paint()
  end)
  list_map(list, { "r" }, function()
    range = nil
    paint()
  end)
  list_map(list, { "<CR>" }, function()
    local row_first, row_last = list_row(list), list_row(list)
    if range then
      row_first, row_last = range.first, range.last
    end
    list.close()
    on_pick(M.commit_range_revisions(commits, row_first, row_last, root))
  end)
  list_map(list, { "q", "<Esc>" }, list.close)
end

-- Base commits ---------------------------------------------------------------------------

---@param commit fathom.RepoCommit
---@param whole boolean the commit the whole PR starts from
---@return fathom.PickerRow
function M.base_row(commit, whole)
  local label = whole and "whole PR" or "since"
  local meta = "(" .. commit.author .. ", " .. commit.date .. ")"
  label = label .. string.rep(" ", #"whole PR" - #label)
  local text = table.concat({ label, " " .. commit.hash_short, commit.subject, meta }, " ")
  local hash_start = #label + 2
  return {
    text = text,
    spans = {
      { 0, #label, whole and "FathomPickerSelected" or "FathomPickerMeta" },
      { hash_start, hash_start + #commit.hash_short, "FathomPickerHash" },
      { #text - #meta, #text, "FathomPickerMeta" },
    },
  }
end

---@class fathom.BasePickOpts
---@field title string
---@field whole fathom.RepoCommit|nil where the PR began; listed first when known
---@field commits fathom.RepoCommit[] the PR's commits, newest first
---@field preferred string|nil the commit the cursor starts on

---Pick the commit to compare a PR against. `on_pick` runs once, with the
---commit's hash, or nil when the picker is closed without a choice.
---@param opts fathom.BasePickOpts
---@param on_pick fun(commit: string|nil)
function M.base_pick(opts, on_pick)
  local commits = vim.list_extend({ opts.whole }, opts.commits)
  if #commits == 0 then
    on_pick(nil)
    return
  end
  local list = list_open(opts.title, "<CR> show the changes after this commit | q quit", #commits)
  local rows, row_start = {}, 1
  for index, commit in ipairs(commits) do
    rows[index] = M.base_row(commit, opts.whole ~= nil and index == 1)
    if commit.hash == opts.preferred then
      row_start = index
    end
  end
  list_paint(list, rows)
  vim.api.nvim_win_set_cursor(list.win, { row_start, 0 })

  local picked = nil
  -- However the window closes, so whoever asked always hears back.
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(list.win),
    once = true,
    callback = function()
      vim.schedule(function()
        on_pick(picked)
      end)
    end,
  })
  list_map(list, { "<CR>" }, function()
    local commit = commits[list_row(list)]
    picked = commit and commit.hash or nil
    list.close()
  end)
  list_map(list, { "q", "<Esc>" }, list.close)
end

return M
