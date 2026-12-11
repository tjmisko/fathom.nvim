-- Files marked as reviewed. A mark is keyed by the path and the blobs on both
-- sides of the diff, so it stops matching as soon as either side changes.
local M = {}

local core_storage = require("fathom.core.storage")
local hooks = require("fathom.hooks")
local focus = require("fathom.focus")

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "fathom.nvim" })
end

M.VERSION = 1

---Where the current review keeps its marks: next to its review file, as
---"pr-<n>.reviewed.json" or "local-<key>.reviewed.json". nil outside a
---repository. Asked on every explorer render, so it must stay cheap.
---@return string|nil
function M.marks_path()
  local target = require("fathom.drafts").target_current()
  if not target then
    return nil
  end
  local path
  if target.kind == "pr" then
    path = core_storage.review_pr_path(target.repo, target.pr)
  else
    path = core_storage.review_local_path(target.repo, target.key)
  end
  return path and (path:gsub("%.json$", ".reviewed.json")) or nil
end

---The marks saved at `path`; empty when there are none or the file cannot
---be read (it is left as it is).
---@param path string|nil
---@return table<string, number> reviewed_at by mark key
function M.marks_load(path)
  if not path then
    return {}
  end
  local data = core_storage.json_read(path, M.VERSION)
  if type(data) ~= "table" or type(data.marks) ~= "table" then
    return {}
  end
  return data.marks
end

---@param path string|nil
---@param all table<string, number>
local function marks_save(path, all)
  if not path then
    return
  end
  core_storage.json_write(path, { marks = next(all) and all or vim.empty_dict() }, M.VERSION)
end

---@type table<string, number>|nil reviewed_at by mark key
local marks, marks_path = nil, nil

-- Reload when the review (and so the marks file) changes, e.g. after :cd
local function get_marks()
  local path = M.marks_path()
  if not marks or path ~= marks_path then
    marks, marks_path = M.marks_load(path), path
  end
  return marks
end

---How many files of the current review are marked.
---@return integer
function M.count()
  return vim.tbl_count(M.marks_load(M.marks_path()))
end

---The two sides codediff compares for a file (codediff/ui/refresh/panel.lua),
---as `git cat-file` specs. nil means the working tree.
---@param data table explorer data
---@param file { path: string, old_path?: string, group: string }
---@return string old, string|nil new
function M.sides(data, file)
  local old_path = file.old_path or file.path
  if file.group == "conflicts" then
    return ":2:" .. file.path, ":3:" .. file.path
  elseif data.base_revision then
    local target = data.target_revision
    local new = (target and target ~= "WORKING") and (target .. ":" .. file.path) or nil
    return data.base_revision .. ":" .. old_path, new
  elseif file.group == "staged" then
    return "HEAD:" .. old_path, ":0:" .. file.path
  end
  return ":0:" .. file.path, nil
end

---@param git_root string
---@param specs string[]
---@return table<string, string> blob (or "missing") by spec
local function blobs_for_specs(git_root, specs)
  local blobs = {}
  if #specs == 0 then
    return blobs
  end
  local out = vim.fn.systemlist({ "git", "-C", git_root, "cat-file", "--batch-check=%(objectname)" }, specs)
  for i, spec in ipairs(specs) do
    blobs[spec] = (out[i] or ""):match("^%x+$") or "missing"
  end
  return blobs
end

-- Blob of each worktree file by absolute path, kept while mtime and size stay
-- the same, so a render only hashes the files that changed.
local worktree_cache = {}

---@param git_root string
---@param paths string[]
---@return table<string, string> blob (or "missing") by path
local function blobs_for_worktree(git_root, paths)
  local blobs, to_hash, stamps = {}, {}, {}
  for _, path in ipairs(paths) do
    local abs = git_root .. "/" .. path
    local stat = vim.uv.fs_lstat(abs)
    if not stat then
      blobs[path] = "missing"
    elseif stat.type == "link" then
      -- git stores the link text, so the target path is what can change
      blobs[path] = "link:" .. (vim.uv.fs_readlink(abs) or "")
    elseif stat.type == "directory" then
      -- A submodule: the new side is the commit it has checked out
      local head = vim.fn.systemlist({ "git", "-C", abs, "rev-parse", "HEAD" })[1]
      blobs[path] = vim.v.shell_error == 0 and head or "missing"
    else
      local stamp = string.format("%d.%d:%d", stat.mtime.sec, stat.mtime.nsec, stat.size)
      local cached = worktree_cache[abs]
      if cached and cached.stamp == stamp then
        blobs[path] = cached.blob
      else
        table.insert(to_hash, path)
        stamps[path] = stamp
      end
    end
  end
  if #to_hash > 0 then
    local out = vim.fn.systemlist({ "git", "-C", git_root, "hash-object", "--stdin-paths" }, to_hash)
    for i, path in ipairs(to_hash) do
      blobs[path] = (out[i] or ""):match("^%x+$") or "missing"
      worktree_cache[git_root .. "/" .. path] = { stamp = stamps[path], blob = blobs[path] }
    end
  end
  return blobs
end

-- Mark keys for every file in the explorer, computed once per event-loop
-- tick: an explorer render asks for each row in the same tick.
local memo = nil

---@param explorer table
---@return table<string, string> mark key by group and path
local function keys_for(explorer)
  if memo and memo.explorer == explorer then
    return memo.keys
  end
  local data = explorer.data
  local files = {}
  for _, group in ipairs({ "unstaged", "staged", "conflicts" }) do
    for _, file in ipairs((data.status_result or {})[group] or {}) do
      table.insert(files, { path = file.path, old_path = file.old_path, group = group })
    end
  end

  local specs, worktree, sides = {}, {}, {}
  for i, file in ipairs(files) do
    local old, new = M.sides(data, file)
    sides[i] = { old, new }
    table.insert(specs, old)
    if new then
      table.insert(specs, new)
    else
      table.insert(worktree, file.path)
    end
  end
  local spec_blobs = blobs_for_specs(data.git_root, specs)
  local worktree_blobs = blobs_for_worktree(data.git_root, worktree)

  local keys = {}
  for i, file in ipairs(files) do
    local old, new = sides[i][1], sides[i][2]
    local new_blob = new and spec_blobs[new] or worktree_blobs[file.path]
    keys[file.group .. "\0" .. file.path] = string.format("%s %s %s", spec_blobs[old], new_blob, file.path)
  end

  memo = { explorer = explorer, keys = keys }
  vim.schedule(function()
    memo = nil
  end)
  return keys
end

---@param explorer table
---@param file { path: string, group: string }
---@return boolean
function M.is_reviewed(explorer, file)
  if not explorer.data.git_root or next(get_marks()) == nil then
    return false
  end
  local key = keys_for(explorer)[file.group .. "\0" .. file.path]
  return key ~= nil and get_marks()[key] ~= nil
end

---Save the marks, dropping the ones for files in this review whose content
---changed since: they can never match again.
local function save(explorer, all)
  local current, in_review = {}, {}
  for _, key in pairs(keys_for(explorer)) do
    current[key] = true
    in_review[key:match("^%S+ %S+ (.*)$")] = true
  end
  for key in pairs(all) do
    local path = key:match("^%S+ %S+ (.*)$")
    if path and in_review[path] and not current[key] then
      all[key] = nil
    end
  end
  marks_save(marks_path or M.marks_path(), all)
end

local function redraw(explorer)
  if explorer.bufnr and vim.api.nvim_buf_is_valid(explorer.bufnr) and not explorer.is_hidden then
    explorer.tree:render()
  end
end

---Files in the order the explorer shows them (what <Tab> walks).
local function visible_files(explorer)
  local files = {}
  for _, entry in ipairs(require("codediff.ui.explorer.tree").get_all_files(explorer.tree)) do
    table.insert(files, entry.data)
  end
  return files
end

---Open a file and put the explorer cursor on its row, as codediff's own
---navigation does (codediff/ui/explorer/actions.lua find_node_line).
local function select(explorer, file)
  explorer.on_file_select(file)
  if not (explorer.winid and vim.api.nvim_win_is_valid(explorer.winid)) then
    return
  end
  for line = 1, vim.api.nvim_buf_line_count(explorer.bufnr) do
    local node = explorer.tree:get_node(line)
    if node and node.data and node.data.path == file.path and node.data.group == file.group then
      pcall(vim.api.nvim_win_set_cursor, explorer.winid, { line, 0 })
      return
    end
  end
end

local function index_of(files, path, group)
  for i, file in ipairs(files) do
    if file.path == path and file.group == group then
      return i
    end
  end
  return nil
end

local function current_index(explorer, files)
  return index_of(files, explorer.data.current_file_path, explorer.data.current_file_group)
end

---Go to the next (or previous) file that is not reviewed. Returns false when
---no file in the review is marked, so the caller can use codediff's own
---navigation.
---@param explorer table
---@param direction "next"|"prev"
---@param from? { path: string, group: string } start here instead of the open file
---@return boolean handled, boolean moved
function M.skip_to_unreviewed(explorer, direction, from)
  if not explorer.data.git_root then
    return false, false
  end
  local files = visible_files(explorer)
  local any = false
  for _, file in ipairs(files) do
    if M.is_reviewed(explorer, file) then
      any = true
      break
    end
  end
  if not any then
    return false, false
  end

  local n = #files
  local step = direction == "prev" and -1 or 1
  local cur = from and index_of(files, from.path, from.group) or current_index(explorer, files)
  local start = cur or (step == 1 and 0 or n + 1)
  for k = 1, cur and n - 1 or n do
    local i = (start - 1 + step * k) % n + 1
    if not M.is_reviewed(explorer, files[i]) then
      select(explorer, files[i])
      return true, true
    end
  end

  if cur and not M.is_reviewed(explorer, files[cur]) then
    notify("No other unreviewed files")
  else
    notify(string.format("All files reviewed (%d/%d)", n, n))
  end
  return true, false
end

---Mark the current file as reviewed and go to the next unreviewed one, or
---unmark it when it is already reviewed.
---@param explorer table
---@param opts? { file?: table, stay?: boolean, mark_only?: boolean }
---@return boolean moved
function M.toggle_current(explorer, opts)
  opts = opts or {}
  if not explorer.data.git_root then
    notify("Marking files as reviewed needs a git repository", vim.log.levels.WARN)
    return false
  end
  local files = visible_files(explorer)
  local cur = current_index(explorer, files)
  local file = opts.file or (cur and files[cur]) or explorer.data.current_selection
  if not file then
    return false
  end
  local key = keys_for(explorer)[file.group .. "\0" .. file.path]
  if not key then
    notify("Could not mark " .. file.path .. ": it is not in this review's file list", vim.log.levels.WARN)
    return false
  end

  local function advance()
    if opts.stay then
      return false
    end
    local _, moved = M.skip_to_unreviewed(explorer, "next", file)
    return moved
  end

  local all = get_marks()
  if all[key] and opts.mark_only then
    return advance()
  end
  if all[key] then
    all[key] = nil
    save(explorer, all)
    redraw(explorer)
    return false
  end

  all[key] = os.time()
  save(explorer, all)
  redraw(explorer)
  return advance()
end

---Remove the current review's marks for good: the round ended (x on the
---finish screen, or :Fathom clear).
---@return boolean had_marks
function M.clear()
  local path = M.marks_path()
  local had = path ~= nil and next(M.marks_load(path)) ~= nil
  if path then
    core_storage.file_delete(path)
  end
  M.reset()
  return had
end

---Forget the marks in memory; they are read again from the review's file.
function M.reset()
  marks = nil
  local explorer = hooks.get_explorer(vim.api.nvim_get_current_tabpage())
  if explorer then
    redraw(explorer)
  end
end

local file_wrapper, group_wrapper = nil, nil

local function current_explorer()
  local tabpage = hooks.get_current_tabpage()
  return tabpage and hooks.get_explorer(tabpage)
end

---`+1 ~2 -1` hunk counts, colored like gitsigns.
local function hunk_segments(counts)
  local segments = {}
  for _, part in ipairs({ { "added", "+", "Added" }, { "changed", "~", "Changed" }, { "removed", "-", "Removed" } }) do
    local n = counts[part[1]]
    if n > 0 then
      table.insert(segments, { text = part[2] .. n .. " ", hl = part[3] })
    end
  end
  return segments
end

---@param text string
local function winbar_escape(text)
  return (text:gsub("%%", "%%%%"))
end

---`text` cut to `width` display cells with an ellipsis, or "" when under 8.
---@param text string
---@param width integer
local function fit(text, width)
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  if width < 8 then
    return ""
  end
  local chars = vim.fn.strchars(text)
  while chars > 0 and vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, chars)) > width - 1 do
    chars = chars - 1
  end
  return vim.trim(vim.fn.strcharpart(text, 0, chars)) .. "…"
end

-- Group rows of the render in progress, pinned together once it ends.
local pending_groups = nil

---Keep the first group row scrolled out of view: the winbar shows it.
---@param explorer table
local function hide_group_row(explorer)
  local win = explorer.winid
  if not (win and vim.api.nvim_win_is_valid(win)) or vim.wo[win].winbar == "" then
    return
  end
  local node = explorer.tree and explorer.tree:get_node(1)
  if not (node and node.data and node.data.type == "group") or vim.api.nvim_buf_line_count(explorer.bufnr) < 2 then
    return
  end
  vim.wo[win].scrolloff = 0
  vim.api.nvim_win_call(win, function()
    local view = vim.fn.winsaveview()
    if view.topline > 1 and view.lnum > 1 then
      return
    end
    view.topline, view.lnum = math.max(view.topline, 2), math.max(view.lnum, 2)
    vim.fn.winrestview(view)
  end)
end

---Pin the group headers in the panel's winbar, with reviewed / total on the
---right above the check marks.
local function set_winbar(explorer, groups)
  if not (explorer.winid and vim.api.nvim_win_is_valid(explorer.winid)) then
    return
  end
  local parts, checked, total, width = {}, 0, 0, 0
  for _, group in ipairs(groups) do
    if #group.files > 0 or #groups == 1 then
      for _, region in ipairs(group.layout.left or {}) do
        for _, segment in ipairs(region.segments or {}) do
          table.insert(parts, "%#" .. (segment.hl or "WinBar") .. "#" .. winbar_escape(segment.text))
          width = width + vim.fn.strdisplaywidth(segment.text)
        end
      end
    end
    for _, file in ipairs(group.files) do
      total = total + 1
      if M.is_reviewed(explorer, file) then
        checked = checked + 1
      end
    end
  end
  -- After the check mark come a space, the status letter and its margin
  local ok, cfg = pcall(require, "codediff.config")
  local margin = ok and cfg.options.explorer.status_right_margin or 1
  local count = checked .. "/" .. total
  -- The open file's intent, in the room between the header and the count
  local entry = focus.entry(explorer, explorer.data.current_file_path)
  if entry and entry.intent then
    local label = entry.core and "Core" or "Peripheral"
    local room = vim.api.nvim_win_get_width(explorer.winid) - width - #count - 2 - margin - #label - 5
    local intent = fit(entry.intent, room)
    if intent ~= "" then
      table.insert(parts, "%#WinBar# │ %#FathomFocusCore#" .. label .. "%#WinBar# " .. winbar_escape(intent))
    end
  end
  table.insert(parts, "%=%#FathomReviewed#" .. count .. "%#WinBar#" .. string.rep(" ", 2 + margin))
  local winbar = table.concat(parts)
  -- Setting it re-renders the panel, which comes back here
  if vim.wo[explorer.winid].winbar ~= winbar then
    vim.wo[explorer.winid].winbar = winbar
  end
  hide_group_row(explorer)
end

local header_group = vim.api.nvim_create_augroup("fathom_panel_header", { clear = true })

---@param explorer table
local function keep_group_row_hidden(explorer)
  vim.api.nvim_clear_autocmds({ group = header_group })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = header_group,
    buffer = explorer.bufnr,
    callback = function()
      hide_group_row(explorer)
    end,
  })
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = header_group,
    callback = function()
      hide_group_row(explorer)
    end,
  })
end

---@param explorer table
---@param name string the group's name
---@param layout table the group row's layout
---@param files table[]
local function pin_group(explorer, name, layout, files)
  if not pending_groups then
    pending_groups = {}
    vim.schedule(function()
      local groups = pending_groups
      pending_groups = nil
      set_winbar(explorer, groups)
    end)
  end
  -- Several renders can run before the winbar is set; keep each group once
  for _, group in ipairs(pending_groups) do
    if group.name == name then
      group.layout, group.files = layout, files
      return
    end
  end
  table.insert(pending_groups, { name = name, layout = layout, files = files })
end

---Show hunk counts and a check mark on reviewed rows of codediff's file panel,
---and pin the group header above it. codediff reads the formatters on every
---render, and its setup replaces the options table, so this runs again on
---each review session.
local function install_formatter()
  local ok_cfg, cfg = pcall(require, "codediff.config")
  local ok_defaults, defaults = pcall(require, "codediff.ui.explorer.formatters")
  if not (ok_cfg and ok_defaults) or not (cfg.options and cfg.options.explorer) then
    return
  end
  local formatters = cfg.options.explorer.formatters or {}
  cfg.options.explorer.formatters = formatters
  if not file_wrapper or formatters.file ~= file_wrapper then
    local inner = formatters.file or defaults.file
    file_wrapper = function(ctx)
      local layout = inner(ctx)
      local explorer = current_explorer()
      if not explorer then
        return layout
      end
      layout = vim.tbl_extend("force", {}, layout)
      local mark = M.is_reviewed(explorer, ctx) and "✓ " or "  "
      local right = { { segments = { { text = mark, hl = "FathomReviewed" } } } }
      local counts = require("fathom.hunks").for_file(explorer, ctx)
      if counts then
        table.insert(right, 1, { segments = hunk_segments(counts), truncate_priority = 3 })
      end
      layout.right = vim.list_extend(right, layout.right or {})
      if focus.active(explorer) then
        local entry = focus.entry(explorer, ctx.path)
        local marker = { segments = { { text = entry and entry.core and "▎" or " ", hl = "FathomFocusCore" } } }
        layout.left = vim.list_extend({ marker }, layout.left or {})
        if entry and entry.intent then
          -- Lowest priority: the intent gives way before the name and directory
          local intent = { segments = { { text = "  " .. entry.intent, hl = "FathomFocusIntent" } }, truncate_priority = 0 }
          table.insert(layout.left, intent)
        end
      end
      return layout
    end
    formatters.file = file_wrapper
  end
  if not group_wrapper or formatters.group ~= group_wrapper then
    local inner = formatters.group or defaults.group
    group_wrapper = function(ctx)
      local layout = inner(ctx)
      local explorer = current_explorer()
      if explorer then
        pin_group(explorer, ctx.name, layout, ctx.files or {})
      end
      return layout
    end
    formatters.group = group_wrapper
  end
end

---The review's file for a buffer on disk, or nil.
local function file_for_buffer(explorer, bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  for _, file in ipairs(visible_files(explorer)) do
    if name == explorer.data.git_root .. "/" .. file.path then
      return file
    end
  end
  return nil
end

local writes_group = vim.api.nvim_create_augroup("fathom_reviewed_writes", { clear = true })

---Your own edits keep a file's mark: writing a reviewed file marks its new
---contents. Changes from anywhere else still drop the mark.
---@param tabpage number
local function carry_marks_on_write(tabpage)
  vim.api.nvim_clear_autocmds({ group = writes_group })
  local carried = {}
  vim.api.nvim_create_autocmd("BufWritePre", {
    group = writes_group,
    callback = function(args)
      local explorer = hooks.get_explorer(tabpage)
      if not (explorer and explorer.data.git_root) then
        return
      end
      local file = file_for_buffer(explorer, args.buf)
      if file and M.is_reviewed(explorer, file) then
        carried[args.buf] = file
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = writes_group,
    callback = function(args)
      local file = carried[args.buf]
      carried[args.buf] = nil
      local explorer = hooks.get_explorer(tabpage)
      if not (file and explorer) then
        return
      end
      memo = nil -- the keys from before the write are stale
      local key = keys_for(explorer)[file.group .. "\0" .. file.path]
      if not key then
        return
      end
      local all = get_marks()
      all[key] = os.time()
      save(explorer, all)
      redraw(explorer)
    end,
  })
end

---A resumed review opens on the first file not yet reviewed.
local function open_first_unreviewed(explorer, reordered)
  -- Files just put in focus order open on the first of them as well
  if not explorer.data.git_root or (next(get_marks()) == nil and not reordered) then
    return
  end
  local files = visible_files(explorer)
  local cur = current_index(explorer, files)
  if cur and not M.is_reviewed(explorer, files[cur]) and not reordered then
    return
  end
  for i, file in ipairs(files) do
    if not M.is_reviewed(explorer, file) then
      if i == cur then
        return
      end
      select(explorer, file)
      vim.defer_fn(require("fathom.keymaps").jump_to_first_hunk, 100)
      return
    end
  end
end

---Hook into a review session. The explorer has already rendered once without
---the formatters, so redraw it.
---@param tabpage number
function M.attach(tabpage)
  install_formatter()
  carry_marks_on_write(tabpage)
  local explorer = hooks.get_explorer(tabpage)
  if not explorer then
    return
  end
  local reordered = focus.attach(explorer)
  redraw(explorer)
  keep_group_row_hidden(explorer)
  open_first_unreviewed(explorer, reordered)
end

return M
