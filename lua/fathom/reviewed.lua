-- Reviewed marks on the files of a review, and moving between the files not
-- yet reviewed. A mark is keyed by the blobs on both sides of the file's diff
-- and its path ("<old blob> <new blob> <path>"), so it stops matching as soon
-- as either side changes. The file panel draws them (ui/panel.lua).
local M = {}

local core_storage = require("fathom.core.storage")
local diff_tab = require("fathom.diff_tab")

M.VERSION = 1

---@param message string
---@param level integer|nil
local function say(message, level)
  vim.notify(message, level or vim.log.levels.INFO, { title = "fathom.nvim" })
end

-- Storage ------------------------------------------------------------------------------

---Where the review shown now keeps its marks, beside its review file:
---pr-<n>.reviewed.json or local-<key>.reviewed.json. nil outside a
---repository. Asked on every panel render, so it stays cheap.
---@return string|nil
function M.marks_path()
  local target = require("fathom.drafts").target_current()
  if not target then
    return nil
  end
  local review_path
  if target.kind == "pr" then
    review_path = core_storage.review_pr_path(target.repo, target.pr)
  else
    review_path = core_storage.review_local_path(target.repo, target.key)
  end
  return review_path and (review_path:gsub("%.json$", ".reviewed.json")) or nil
end

---The marks saved at `path`: reviewed-at time by mark key. Empty when there
---is no file or it cannot be read; an unreadable file is left alone.
---@param path string|nil
---@return table<string, number>
function M.marks_load(path)
  local saved = path and core_storage.json_read(path, M.VERSION)
  local marks = type(saved) == "table" and saved.marks
  return type(marks) == "table" and marks or {}
end

---@type { path: string|nil, marks: table<string, number> }|nil the marks in memory
local marks_held = nil

---The marks of the review shown now, read again when that review changes
---(another PR, a :cd into another repository).
---@return table<string, number>
local function marks_now()
  local path = M.marks_path()
  if marks_held == nil or marks_held.path ~= path then
    marks_held = { path = path, marks = M.marks_load(path) }
  end
  return marks_held.marks
end

---How many files of the review shown now are marked.
---@return integer
function M.count()
  return vim.tbl_count(M.marks_load(M.marks_path()))
end

-- Mark keys ------------------------------------------------------------------------------

---The two sides codediff compares for a file, as `git cat-file` object
---specs; the new side is nil when it is the file on disk. Follows how
---codediff picks them (codediff/ui/refresh/panel.lua): ours and theirs for a
---conflict; base and target revisions when comparing revisions; else HEAD
---and the index for staged files, the index and the disk for the rest.
---@param panel_data table the file panel's data
---@param file { path: string, old_path: string|nil, group: string }
---@return string side_old
---@return string|nil side_new
function M.file_sides(panel_data, file)
  local path_new = file.path
  local path_old = file.old_path or path_new
  local group = file.group
  if group == "conflicts" then
    return string.format(":2:%s", path_new), string.format(":3:%s", path_new)
  end
  local revision_base, revision_target = panel_data.base_revision, panel_data.target_revision
  if revision_base then
    local target_on_disk = revision_target == nil or revision_target == "WORKING"
    return string.format("%s:%s", revision_base, path_old), (not target_on_disk) and string.format("%s:%s", revision_target, path_new) or nil
  end
  if group == "staged" then
    return string.format("HEAD:%s", path_old), string.format(":0:%s", path_new)
  end
  return string.format(":0:%s", path_new), nil
end

---Run git in `root` with one line of input per item; one line of output
---comes back per item, in order.
---@param root string
---@param args string[]
---@param items string[]
---@return string[]
local function git_line_per_item(root, args, items)
  local result = vim.system(vim.list_extend({ "git", "-C", root }, args), { stdin = table.concat(items, "\n") .. "\n", text = true }):wait()
  return vim.split(result.stdout or "", "\n")
end

---What identifies the content of each file on disk: its blob id, or for a
---file git cannot filter (its clean filter is not installed) "raw:" and the id
---of its bytes as they are. A file that cannot be read has none.
---@param root string
---@param paths string[]
---@return table<string, string> by path
local function disk_blobs_hash(root, paths)
  local blob_by_path = {}
  local index = 1
  while index <= #paths do
    local lines = git_line_per_item(root, { "hash-object", "--stdin-paths" }, vim.list_slice(paths, index))
    -- git stops at the first file it cannot hash: the lines are those before.
    local hashed = 0
    while index <= #paths and (lines[hashed + 1] or ""):match("^%x+$") do
      hashed = hashed + 1
      blob_by_path[paths[index]] = lines[hashed]
      index = index + 1
    end
    if index <= #paths then
      local raw = git_line_per_item(root, { "hash-object", "--no-filters", "--stdin-paths" }, { paths[index] })[1]:match("^%x+$")
      blob_by_path[paths[index]] = raw and "raw:" .. raw or nil
      index = index + 1
    end
  end
  return blob_by_path
end

---An object id from a line of git's output; "missing" when the line has none.
---@param line string|nil
---@return string
local function object_id(line)
  return (line or ""):match("^%x+$") or "missing"
end

---@type table<string, { stamp: string, blob: string }> blob of a file on disk, by absolute path
local disk_blob_by_path = {}

---The blob of a file on disk when it can be told without hashing: a missing
---file, a link (git stores its target), a submodule (the commit it has
---checked out), or a file whose mtime and size are as when last hashed.
---@param absolute string
---@return string|nil blob nil: hash it
---@return string|nil stamp what to remember the hash by
local function disk_blob_cheap(absolute)
  local stat = vim.uv.fs_lstat(absolute)
  if stat == nil then
    return "missing"
  end
  if stat.type == "link" then
    return "link:" .. (vim.uv.fs_readlink(absolute) or "")
  end
  if stat.type == "directory" then
    local head = vim.system({ "git", "-C", absolute, "rev-parse", "HEAD" }, { text = true }):wait()
    return head.code == 0 and vim.trim(head.stdout or "") or "missing"
  end
  local stamp = table.concat({ stat.mtime.sec, stat.mtime.nsec, stat.size }, ":")
  local remembered = disk_blob_by_path[absolute]
  if remembered and remembered.stamp == stamp then
    return remembered.blob
  end
  return nil, stamp
end

---Object ids for `specs` and for the files on disk at `paths_on_disk`.
---@param root string
---@param specs string[] object specs, rev:path or :stage:path
---@param paths_on_disk string[]
---@return table<string, string> blob_by_spec
---@return table<string, string> blob_by_path without the files that cannot be read
local function blobs_lookup(root, specs, paths_on_disk)
  local blob_by_spec, blob_by_path = {}, {}
  if #specs > 0 then
    local lines = git_line_per_item(root, { "cat-file", "--batch-check=%(objectname)" }, specs)
    for index, spec in ipairs(specs) do
      blob_by_spec[spec] = object_id(lines[index])
    end
  end
  local paths_to_hash, stamp_by_path = {}, {}
  for _, path in ipairs(paths_on_disk) do
    local blob, stamp = disk_blob_cheap(root .. "/" .. path)
    blob_by_path[path] = blob
    if not blob then
      table.insert(paths_to_hash, path)
      stamp_by_path[path] = stamp
    end
  end
  if #paths_to_hash > 0 then
    for path, blob in pairs(disk_blobs_hash(root, paths_to_hash)) do
      blob_by_path[path] = blob
      disk_blob_by_path[root .. "/" .. path] = { stamp = stamp_by_path[path], blob = blob }
    end
  end
  return blob_by_spec, blob_by_path
end

---@param file { path: string, group: string } a row of the panel
---@return string
local function file_id(file)
  return file.group .. "\0" .. file.path
end

-- The groups of codediff's status, in the panel's order.
local STATUS_GROUPS = { "unstaged", "staged", "conflicts" }

---@type { explorer: table, key_by_file: table<string, string> }|nil
local keys_this_tick = nil

---The mark key of every file in the panel, by file id; none for a file that
---cannot be read, which cannot be marked. Worked out once per
---event-loop tick: a panel render asks about each row within one tick.
---@param explorer table the file panel
---@return table<string, string>
local function mark_keys(explorer)
  if keys_this_tick and keys_this_tick.explorer == explorer then
    return keys_this_tick.key_by_file
  end
  local panel_data = explorer.data
  local status = panel_data.status_result or {}
  local files, specs, paths_on_disk = {}, {}, {}
  for _, group in ipairs(STATUS_GROUPS) do
    for _, status_file in ipairs(status[group] or {}) do
      local file = { path = status_file.path, old_path = status_file.old_path, group = group }
      file.side_old, file.side_new = M.file_sides(panel_data, file)
      table.insert(files, file)
      table.insert(specs, file.side_old)
      table.insert(file.side_new and specs or paths_on_disk, file.side_new or file.path)
    end
  end
  local blob_by_spec, blob_by_path = blobs_lookup(panel_data.git_root, specs, paths_on_disk)

  local key_by_file = {}
  for _, file in ipairs(files) do
    local blob_old = blob_by_spec[file.side_old]
    local blob_new = file.side_new and blob_by_spec[file.side_new] or blob_by_path[file.path]
    key_by_file[file_id(file)] = blob_new and string.format("%s %s %s", blob_old, blob_new, file.path) or nil
  end
  keys_this_tick = { explorer = explorer, key_by_file = key_by_file }
  vim.schedule(function()
    keys_this_tick = nil
  end)
  return key_by_file
end

---The old blob and the path of a mark key.
---@param key string
---@return string
local function key_old_side(key)
  return (key:gsub("^(%S+) %S+ ", "%1 "))
end

---Whether `file` of the panel is marked reviewed as it is now.
---@param explorer table the file panel
---@param file { path: string, group: string } a row of the panel
---@return boolean reviewed
function M.file_is_reviewed(explorer, file)
  local marks = marks_now()
  if not explorer.data.git_root or next(marks) == nil then
    return false
  end
  local key = mark_keys(explorer)[file_id(file)]
  return key ~= nil and marks[key] ~= nil
end

---Write the marks, first dropping those of files in this review whose
---content changed since. A mark made against another old side (the PR compared
---from another commit) stays: it matches when that comparison is shown again.
---@param explorer table the file panel
---@param marks table<string, number>
local function marks_save(explorer, marks)
  local key_current, old_side_in_review = {}, {}
  for _, key in pairs(mark_keys(explorer)) do
    key_current[key] = true
    old_side_in_review[key_old_side(key)] = true
  end
  for key in pairs(marks) do
    if old_side_in_review[key_old_side(key)] and not key_current[key] then
      marks[key] = nil
    end
  end
  local path_saved = marks_held and marks_held.path or M.marks_path()
  if path_saved then
    local ok, err = core_storage.json_write(path_saved, { marks = next(marks) and marks or vim.empty_dict() }, M.VERSION)
    if not ok then
      say("Could not save the reviewed marks: " .. tostring(err), vim.log.levels.WARN)
    end
  end
end

---@param explorer table the file panel
local function panel_redraw(explorer)
  require("fathom.ui.panel").redraw(explorer)
end

-- Moving between files -------------------------------------------------------------------

---The panel's files in the order it shows them, the order <Tab> walks.
---@param explorer table the file panel
---@return table[]
function M.files_visible(explorer)
  return vim.tbl_map(function(entry)
    return entry.data
  end, require("codediff.ui.explorer.tree").get_all_files(explorer.tree))
end

---@param files table[]
---@param wanted { path: string, group: string }|nil
---@return integer|nil
local function file_index(files, wanted)
  for index, file in ipairs(wanted and files or {}) do
    if file.path == wanted.path and file.group == wanted.group then
      return index
    end
  end
  return nil
end

---The file the panel has open.
---@param explorer table the file panel
---@return { path: string, group: string }|nil
local function file_open(explorer)
  local panel_data = explorer.data
  if not panel_data.current_file_path then
    return nil
  end
  return { path = panel_data.current_file_path, group = panel_data.current_file_group }
end

---The index of the first file not reviewed after `index_from` going `step`
---(1 or -1), wrapping around and never landing on `index_from` itself.
---From nil, the search starts before the first file (after the last, going
---back). nil when every other file is reviewed.
---@param file_count integer
---@param index_from integer|nil
---@param step integer
---@param reviewed fun(index: integer): boolean
---@return integer|nil
function M.unreviewed_neighbor(file_count, index_from, step, reviewed)
  if file_count == 0 then
    return nil
  end
  local index_before = index_from or (step > 0 and 0 or file_count + 1)
  local tries = index_from and file_count - 1 or file_count
  for offset = 1, tries do
    local index = (index_before - 1 + step * offset) % file_count + 1
    if not reviewed(index) then
      return index
    end
  end
  return nil
end

---Open `file` and put the panel's cursor on its row, as codediff's own
---navigation does.
---@param explorer table the file panel
---@param file table
function M.file_select(explorer, file)
  explorer.on_file_select(file)
  local win_panel = explorer.winid
  if not win_panel or not vim.api.nvim_win_is_valid(win_panel) then
    return
  end
  local row_count = vim.api.nvim_buf_line_count(explorer.bufnr)
  for row = 1, row_count do
    local node = explorer.tree:get_node(row)
    local row_file = node and node.data
    if row_file and file_index({ row_file }, file) then
      pcall(vim.api.nvim_win_set_cursor, win_panel, { row, 0 })
      return
    end
  end
end

---Open the next (or previous) file not reviewed, wrapping around. Not
---handled when no file of the review is marked, so the caller can use
---codediff's own step.
---@param explorer table the file panel
---@param direction "next"|"prev" down or up the panel
---@param from { path: string, group: string }|nil start from here, not from the open file
---@return boolean handled
---@return boolean moved whether another file was opened
function M.unreviewed_step(explorer, direction, from)
  if not explorer.data.git_root then
    return false, false
  end
  local files = M.files_visible(explorer)
  local reviewed_by_index = {}
  local reviewed_count = 0
  for index, file in ipairs(files) do
    reviewed_by_index[index] = M.file_is_reviewed(explorer, file)
    reviewed_count = reviewed_count + (reviewed_by_index[index] and 1 or 0)
  end
  if reviewed_count == 0 then
    return false, false
  end

  local index_from = file_index(files, from or file_open(explorer))
  local index_to = M.unreviewed_neighbor(#files, index_from, direction == "prev" and -1 or 1, function(index)
    return reviewed_by_index[index]
  end)
  if index_to then
    M.file_select(explorer, files[index_to])
    return true, true
  end
  if index_from and not reviewed_by_index[index_from] then
    say("Every other file is reviewed")
  else
    say(string.format("Reviewed every file (%d/%d)", #files, #files))
  end
  return true, false
end

---Mark the open file (or `opts.file`) reviewed and open the next file not
---reviewed; on a reviewed file, unmark it. `opts.stay` keeps the file open;
---`opts.mark_only` never unmarks, it only moves on.
---@param explorer table the file panel
---@param opts { file: table|nil, stay: boolean|nil, mark_only: boolean|nil }|nil
---@return boolean moved whether another file was opened
function M.mark_toggle(explorer, opts)
  opts = opts or {}
  if not explorer.data.git_root then
    say("Reviewed marks need a git repository", vim.log.levels.WARN)
    return false
  end
  local file = opts.file
  if not file then
    local files = M.files_visible(explorer)
    local index_open = file_index(files, file_open(explorer))
    file = index_open and files[index_open] or explorer.data.current_selection
  end
  if not file then
    return false
  end
  local key = mark_keys(explorer)[file_id(file)]
  if not key then
    say(string.format("Cannot mark %s reviewed: it cannot be read, or is not among this review's files", file.path), vim.log.levels.WARN)
    return false
  end

  local marks = marks_now()
  local unmark = marks[key] ~= nil and not opts.mark_only
  local mark = marks[key] == nil
  if unmark or mark then
    marks[key] = mark and os.time() or nil
    marks_save(explorer, marks)
    panel_redraw(explorer)
  end
  if unmark or opts.stay then
    return false
  end
  local _, moved = M.unreviewed_step(explorer, "next", file)
  return moved
end

---Open the first file not reviewed when a review with marks comes back, or
---when the files were just put in focus order.
---@param explorer table the file panel
---@param reordered boolean
function M.resume(explorer, reordered)
  local has_marks = next(marks_now()) ~= nil
  if not explorer.data.git_root or not (has_marks or reordered) then
    return
  end
  local files = M.files_visible(explorer)
  local index_open = file_index(files, file_open(explorer))
  local open_is_unreviewed = index_open ~= nil and not M.file_is_reviewed(explorer, files[index_open])
  if open_is_unreviewed and not reordered then
    return
  end
  local index_first = M.unreviewed_neighbor(#files, nil, 1, function(index)
    return M.file_is_reviewed(explorer, files[index])
  end)
  if not index_first or index_first == index_open then
    return
  end
  M.file_select(explorer, files[index_first])
  vim.defer_fn(diff_tab.hunk_first_jump, 100)
end

-- Own edits ------------------------------------------------------------------------------

local augroup_writes = vim.api.nvim_create_augroup("fathom_reviewed_writes", { clear = true })

---The review's file a buffer on disk shows; nil for any other buffer.
---@param explorer table the file panel
---@param buf integer
---@return table|nil
local function file_of_buffer(explorer, buf)
  local prefix = explorer.data.git_root .. "/"
  local name = vim.api.nvim_buf_get_name(buf)
  if not vim.startswith(name, prefix) then
    return nil
  end
  local path = name:sub(#prefix + 1)
  return vim.iter(M.files_visible(explorer)):find(function(file)
    return file.path == path
  end)
end

---Your own edits keep a mark: writing a reviewed file of the review on
---`tabpage` marks what was written. A change from anywhere else still drops it.
---@param tabpage integer
function M.writes_follow(tabpage)
  vim.api.nvim_clear_autocmds({ group = augroup_writes })
  ---@type table<integer, table> the reviewed file each buffer being written shows
  local file_by_buf = {}
  vim.api.nvim_create_autocmd("BufWritePre", {
    group = augroup_writes,
    callback = function(event)
      local explorer = diff_tab.explorer(tabpage)
      if not explorer or not explorer.data.git_root then
        return
      end
      local file = file_of_buffer(explorer, event.buf)
      if file and M.file_is_reviewed(explorer, file) then
        file_by_buf[event.buf] = file
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = augroup_writes,
    callback = function(event)
      local file = file_by_buf[event.buf]
      file_by_buf[event.buf] = nil
      local explorer = diff_tab.explorer(tabpage)
      if not file or not explorer then
        return
      end
      keys_this_tick = nil -- the keys from before the write name the old blob
      local key = mark_keys(explorer)[file_id(file)]
      if not key then
        return
      end
      local marks = marks_now()
      marks[key] = os.time()
      marks_save(explorer, marks)
      panel_redraw(explorer)
    end,
  })
end

-- The round ends -------------------------------------------------------------------------

---Delete the marks of the review shown now (x on the finish screen,
---:Fathom clear).
---@return boolean had_marks
function M.clear()
  local path = M.marks_path()
  if not path then
    M.reset()
    return false
  end
  local had_marks = next(M.marks_load(path)) ~= nil
  core_storage.file_delete(path)
  M.reset()
  return had_marks
end

---Forget the marks held in memory; the next look reads the review's file.
function M.reset()
  marks_held = nil
  local explorer = diff_tab.explorer(vim.api.nvim_get_current_tabpage())
  if explorer then
    panel_redraw(explorer)
  end
end

return M
