-- Drafts of the review in progress, in core review files only (core/storage):
-- a PR review's pr-<n>.json or a local review's local-<key>.json. Every change
-- reads the file, changes it through core/review and writes it back, so the
-- file is the one copy and nothing else has to be kept in step with it.
--
-- Which review: the PR review when one is open, else the local review, else
-- the working tree of the branch checked out (notes on any file go there).
--
-- Comment entry (add, file comment, range, edit, delete), the list of drafts
-- and the clipboard export work on that review and live here too.
local core_review = require("fathom.core.review")

local M = {}

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "fathom.nvim" })
end

---@class fathom.ReviewTarget
---@field kind "pr"|"local"
---@field repo string owner/name
---@field pr integer|nil for a PR review
---@field key string|nil for a local review: its branch, or its commit range
---@field commit string what a new review pins to; "WORKTREE" for the working tree
---@field base string|nil
---@field head string|nil

-- Sessions and targets ---------------------------------------------------------

---The open review: the PR review's session, else the local review's.
---@return table|nil
function M.session_active()
  local pr = require("fathom.pr")
  if pr.session then
    return pr.session
  end
  return require("fathom.review_local").session
end

---@param session table|nil
---@return boolean
function M.session_is_pr(session)
  return type(session) == "table" and session.kind ~= "local"
end

---The review file a session reads and writes.
---@param session table|nil a PR session, or a local one (kind "local")
---@return fathom.ReviewTarget|nil
function M.target_of(session)
  if type(session) ~= "table" then
    return nil
  end
  if session.kind == "local" then
    return session.target
  end
  if type(session.repo) ~= "table" then
    return nil
  end
  return {
    kind = "pr",
    repo = session.repo.slug,
    pr = session.number,
    commit = session.pr_oid,
    base = session.base,
    head = session.head,
  }
end

---The review drafts go to now: the open session's, else the working tree of
---the cwd's branch.
---@return fathom.ReviewTarget|nil
---@return string|nil err
function M.target_current()
  local session = M.session_active()
  if session then
    return M.target_of(session)
  end
  local worktree, err = require("fathom.review_local").target_worktree_cached()
  if not worktree then
    return nil, err
  end
  return worktree.target
end

---Load a target's review. nil, nil when there is none yet; nil and an error
---when the file cannot be read (it is left as it is).
---@param target fathom.ReviewTarget|nil
---@return fathom.Review|nil
---@return string|nil err
function M.review_load(target)
  if type(target) ~= "table" then
    return nil, "no review to read"
  end
  if target.kind == "pr" then
    return core_review.review_load_pr(target.repo, target.pr)
  end
  return core_review.review_load_local(target.repo, target.key)
end

---Load a target's review, or start one pinned to the target's commit (not
---saved until it changes).
---@param target fathom.ReviewTarget|nil
---@return fathom.Review|nil
---@return string|nil err
function M.review_load_or_new(target)
  local review, err = M.review_load(target)
  if err then
    return nil, err
  end
  if review then
    return review
  end
  ---@cast target fathom.ReviewTarget
  return core_review.review_new({
    repo = target.repo,
    pr = target.kind == "pr" and target.pr or nil,
    branch = target.kind == "local" and target.key or nil,
    commit = target.commit,
    base = target.base,
    head = target.head,
  })
end

---The current review, or nil when there is none (or it cannot be read).
---@return fathom.Review|nil
---@return string|nil err
function M.review_current()
  local target, err = M.target_current()
  if not target then
    return nil, err
  end
  return M.review_load(target)
end

---Load (or start) the target's review, let `change(review)` change it, and
---save it. `change` returns what to give back, or nil and an error, in which
---case nothing is saved.
---@generic T
---@param target fathom.ReviewTarget|nil
---@param change fun(review: fathom.Review): T|nil, string|nil
---@return T|nil
---@return string|nil err
local function review_change(target, change)
  local review, err = M.review_load_or_new(target)
  if not review then
    return nil, err
  end
  local result, change_err = change(review)
  if result == nil then
    return nil, change_err
  end
  local ok, save_err = core_review.review_save(review)
  if not ok then
    return nil, save_err
  end
  return result
end

-- Lookups on a review: plain data in, data out ------------------------------------

---"old"/"new" (hooks) to GitHub's LEFT/RIGHT; LEFT and RIGHT pass through.
---@param side string|nil
---@return "LEFT"|"RIGHT"
function M.side_of(side)
  if side == "old" or side == "LEFT" then
    return "LEFT"
  end
  return "RIGHT"
end

---The anchor for lines of `path`: `first`..`last` on `side`, or the file
---when `first` is nil.
---@param path string
---@param side string|nil "old"/"new" or "LEFT"/"RIGHT"
---@param first integer|nil
---@param last integer|nil
---@return table
function M.anchor_of(path, side, first, last)
  if not first then
    return { path = path }
  end
  if last and last < first then
    first, last = last, first
  end
  return {
    path = path,
    side = M.side_of(side),
    line = first,
    line_end = (last and last > first) and last or nil,
  }
end

---The line draft covering `line` of `path` on `side`; replies and file
---drafts are not on a line.
---@param review fathom.Review|nil
---@param path string
---@param side string|nil
---@param line integer
---@return fathom.Draft|nil
function M.draft_at_line(review, path, side, line)
  local want = M.side_of(side)
  for _, draft in ipairs(review and review.drafts or {}) do
    local anchor = draft.anchor
    if anchor and anchor.path == path and anchor.line and (anchor.side or "RIGHT") == want then
      if line >= anchor.line and line <= (anchor.line_end or anchor.line) then
        return draft
      end
    end
  end
  return nil
end

---The first line draft on `side` of `path` that shares a line with
---`first`..`last`.
---@param review fathom.Review|nil
---@param path string
---@param side string|nil
---@param first integer
---@param last integer
---@return fathom.Draft|nil
function M.draft_overlapping(review, path, side, first, last)
  if last < first then
    first, last = last, first
  end
  local want = M.side_of(side)
  for _, draft in ipairs(review and review.drafts or {}) do
    local anchor = draft.anchor
    if anchor and anchor.path == path and anchor.line and (anchor.side or "RIGHT") == want then
      if anchor.line <= last and (anchor.line_end or anchor.line) >= first then
        return draft
      end
    end
  end
  return nil
end

---The file-level draft on `path`.
---@param review fathom.Review|nil
---@param path string
---@return fathom.Draft|nil
function M.draft_file(review, path)
  for _, draft in ipairs(review and review.drafts or {}) do
    if draft.anchor and draft.anchor.path == path and not draft.anchor.line then
      return draft
    end
  end
  return nil
end

---The draft the cursor is on: a line draft, or on line 1 the file draft.
---@param review fathom.Review|nil
---@param path string
---@param side string|nil
---@param line integer
---@return fathom.Draft|nil
function M.draft_at_cursor(review, path, side, line)
  local draft = M.draft_at_line(review, path, side, line)
  if draft or line ~= 1 then
    return draft
  end
  return M.draft_file(review, path)
end

---Anchored drafts by path, then line (file drafts first in their file).
---@param review fathom.Review|nil
---@return fathom.Draft[]
function M.drafts_sorted(review)
  local out = {}
  for _, draft in ipairs(review and review.drafts or {}) do
    if draft.anchor then
      table.insert(out, draft)
    end
  end
  table.sort(out, function(a, b)
    if a.anchor.path ~= b.anchor.path then
      return a.anchor.path < b.anchor.path
    end
    return (a.anchor.line or 0) < (b.anchor.line or 0)
  end)
  return out
end

---"a.lua:4", "a.lua:~4-6" (~ is the old side), or the path of a file draft.
---@param draft fathom.Draft
---@return string
function M.draft_location(draft)
  local anchor = draft.anchor
  if not anchor then
    return "reply"
  end
  if not anchor.line then
    return anchor.path
  end
  local old = anchor.side == "LEFT" and "~" or ""
  if anchor.line_end and anchor.line_end ~= anchor.line then
    return string.format("%s:%s%d-%s%d", anchor.path, old, anchor.line, old, anchor.line_end)
  end
  return string.format("%s:%s%d", anchor.path, old, anchor.line)
end

-- Changing drafts -------------------------------------------------------------------

---Add a draft to a review (the current one when `target` is nil) and save
---it. `fields.line` nil makes a file draft; `fields.side` is "LEFT"/"RIGHT"
---(or "old"/"new"), RIGHT by default.
---@param fields { path: string, line: integer|nil, line_end: integer|nil, side: string|nil, type: string|nil, body: string }
---@param target fathom.ReviewTarget|nil
---@return fathom.Draft|nil
---@return string|nil err
function M.draft_add(fields, target)
  if type(fields) ~= "table" or type(fields.path) ~= "string" or fields.path == "" then
    return nil, "a draft needs a file"
  end
  if not target then
    local err
    target, err = M.target_current()
    if not target then
      return nil, err
    end
  end
  return review_change(target, function(review)
    return core_review.review_draft_add(review, {
      type = fields.type,
      body = fields.body,
      anchor = M.anchor_of(fields.path, fields.side, fields.line, fields.line_end),
    })
  end)
end

---Change a draft's body and/or type.
---@param id string
---@param changes { body: string|nil, type: string|nil }
---@param target fathom.ReviewTarget|nil
---@return fathom.Draft|nil
---@return string|nil err
function M.draft_edit(id, changes, target)
  target = target or M.target_current()
  return review_change(target, function(review)
    return core_review.review_draft_edit(review, id, changes)
  end)
end

---Delete a draft, into the archive first (:Fathom restore brings it back):
---a delete never loses text.
---@param id string
---@param target fathom.ReviewTarget|nil
---@return fathom.Draft|nil the draft deleted
---@return string|nil err
function M.draft_delete(id, target)
  target = target or M.target_current()
  return review_change(target, function(review)
    local draft = core_review.review_draft_find(review, id)
    if not draft then
      return nil, "no draft " .. tostring(id)
    end
    if review.submission then
      return nil, "the review is being submitted; drafts are frozen"
    end
    local archived, archive_err = core_review.review_draft_archive(review, draft)
    if not archived then
      return nil, archive_err
    end
    local ok, err = core_review.review_draft_delete(review, id)
    if not ok then
      vim.fn.delete(archived)
      return nil, err
    end
    return draft
  end)
end

---Put a draft on new lines of the review's commit (and clear outdated).
---@param id string
---@param anchor table { path, side, line, line_end } or { path }
---@param target fathom.ReviewTarget|nil
---@return fathom.Draft|nil
---@return string|nil err
function M.draft_move(id, anchor, target)
  target = target or M.target_current()
  return review_change(target, function(review)
    return core_review.review_draft_move(review, id, anchor)
  end)
end

---Move drafts on the working tree to the lines they ended up on after an
---edit (notes on a written file). Only a working-tree review moves this way.
---@param moves table<string, { line: integer, line_end: integer|nil }> by draft id
---@param target fathom.ReviewTarget|nil
---@return integer moved
function M.drafts_relocate(moves, target)
  target = target or M.target_current()
  if not target or target.commit ~= require("fathom.review_local").WORKTREE or next(moves) == nil then
    return 0
  end
  local moved = review_change(target, function(review)
    if review.commit ~= target.commit then
      return 0
    end
    local count = 0
    for id, lines in pairs(moves) do
      local draft = core_review.review_draft_find(review, id)
      if draft and draft.anchor and draft.anchor.line then
        local anchor = vim.deepcopy(draft.anchor)
        anchor.line = lines.line
        anchor.line_end = (lines.line_end and lines.line_end > lines.line) and lines.line_end or nil
        if core_review.review_draft_move(review, id, anchor) then
          count = count + 1
        end
      end
    end
    return count
  end)
  return moved or 0
end

---How many drafts the current review has.
---@return integer
function M.count()
  local review = M.review_current()
  return review and #review.drafts or 0
end

-- Comment entry at the cursor ---------------------------------------------------------

---Redraw signs after a change: the review's panes and ordinary buffers.
local function refresh()
  vim.schedule(function()
    pcall(function()
      require("fathom.ui.signs").refresh()
    end)
  end)
end

---The target and its review for an action at the cursor, or nil after
---saying why not.
---@return fathom.ReviewTarget|nil
---@return fathom.Review|nil
local function target_and_review()
  local target, err = M.target_current()
  if not target then
    notify(tostring(err or "No review to add to"), vim.log.levels.WARN)
    return nil
  end
  local review, load_err = M.review_load(target)
  if load_err then
    notify("Could not read the review: " .. load_err, vim.log.levels.ERROR)
    return nil
  end
  return target, review
end

---@param initial_type string|nil
---@param anchor_fields { path: string, line: integer|nil, line_end: integer|nil, side: string|nil }
---@param target fathom.ReviewTarget
---@param what string "comment" or "file comment"
local function popup_add(initial_type, anchor_fields, target, what)
  require("fathom.popup").open(initial_type, nil, function(comment_type, text)
    if not (comment_type and text) then
      return
    end
    local fields = vim.tbl_extend("force", anchor_fields, { type = comment_type, body = text })
    local draft, err = M.draft_add(fields, target)
    if not draft then
      notify("Could not save the comment: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    refresh()
    notify(string.format("Added %s %s", comment_type, what))
  end)
end

---Add a comment on the cursor line.
---@param initial_type string|nil
function M.add_at_cursor(initial_type)
  local file, line, side = require("fathom.hooks").get_cursor_position()
  if not file or not line then
    notify("Could not determine cursor position", vim.log.levels.WARN)
    return
  end
  local target, review = target_and_review()
  if not target then
    return
  end
  if M.draft_at_line(review, file, side, line) then
    notify("Comment already exists at this line. Use edit instead.", vim.log.levels.WARN)
    return
  end
  popup_add(initial_type, { path = file, line = line, side = side }, target, "comment")
end

-- The add key without a type: the popup picks one.
function M.add_with_menu()
  M.add_at_cursor()
end

---A comment on the whole file; edits the file's comment when there is one.
---@param initial_type string|nil
function M.file_comment(initial_type)
  local file = require("fathom.hooks").get_cursor_position()
  if not file then
    notify("Could not determine file", vim.log.levels.WARN)
    return
  end
  local target, review = target_and_review()
  if not target then
    return
  end
  local existing = M.draft_file(review, file)
  if not existing then
    popup_add(initial_type, { path = file }, target, "file comment")
    return
  end
  require("fathom.popup").open(existing.type, existing.body, function(new_type, text)
    if not (new_type and text) then
      return
    end
    local edited, err = M.draft_edit(existing.id, { type = new_type, body = text }, target)
    if not edited then
      notify("Could not save the comment: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    refresh()
    notify("File comment updated")
  end)
end

---A comment on lines `first`..`last`, by default the visual selection.
---@param initial_type string|nil
---@param first integer|nil
---@param last integer|nil
function M.add_for_range(initial_type, first, last)
  local hooks = require("fathom.hooks")
  local file, side
  if first and last then
    file, _, side = hooks.get_cursor_position()
  else
    file, first, last, side = hooks.get_visual_range()
  end
  if not file or not first or not last then
    notify("Could not determine visual selection", vim.log.levels.WARN)
    return
  end
  if first > last then
    first, last = last, first
  end
  local target, review = target_and_review()
  if not target then
    return
  end
  if M.draft_overlapping(review, file, side, first, last) then
    notify("Comment already exists in this range. Use edit instead.", vim.log.levels.WARN)
    return
  end
  popup_add(initial_type, { path = file, line = first, line_end = last, side = side }, target, "comment")
end

---Edit a draft's type and text in the comment popup.
---@param draft fathom.Draft
---@param target fathom.ReviewTarget
---@param on_saved fun()|nil
function M.draft_edit_open(draft, target, on_saved)
  require("fathom.popup").open(draft.type, draft.body, function(new_type, text)
    if not (new_type and text) then
      return
    end
    local edited, err = M.draft_edit(draft.id, { type = new_type, body = text }, target)
    if not edited then
      notify("Could not save the comment: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    refresh()
    notify("Comment updated")
    if on_saved then
      on_saved()
    end
  end)
end

---The draft under the cursor, its target, and why there is none.
---@return fathom.Draft|nil
---@return fathom.ReviewTarget|nil
function M.draft_under_cursor()
  local file, line, side = require("fathom.hooks").get_cursor_position()
  if not file or not line then
    return nil
  end
  local target = M.target_current()
  if not target then
    return nil
  end
  local review = M.review_load(target)
  return M.draft_at_cursor(review, file, side, line), target
end

function M.edit_at_cursor()
  local file, line = require("fathom.hooks").get_cursor_position()
  if not file or not line then
    notify("Could not determine cursor position", vim.log.levels.WARN)
    return
  end
  local draft, target = M.draft_under_cursor()
  if not draft or not target then
    notify("No comment at cursor position", vim.log.levels.WARN)
    return
  end
  M.draft_edit_open(draft, target)
end

function M.delete_at_cursor()
  local file, line = require("fathom.hooks").get_cursor_position()
  if not file or not line then
    notify("Could not determine cursor position", vim.log.levels.WARN)
    return
  end
  local draft, target = M.draft_under_cursor()
  if not draft or not target then
    notify("No comment at cursor position", vim.log.levels.WARN)
    return
  end
  vim.ui.select({ "Yes", "No" }, { prompt = "Delete this comment?" }, function(choice)
    if choice ~= "Yes" then
      return
    end
    local deleted, err = M.draft_delete(draft.id, target)
    if not deleted then
      notify("Could not delete the comment: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    refresh()
    notify("Comment deleted; :Fathom restore brings it back")
  end)
end

---The next (delta 1) or previous (-1) draft in this file, on the cursor's side.
---@param delta integer
local function goto_draft(delta)
  local file, line, side = require("fathom.hooks").get_cursor_position()
  if not file or not line then
    return
  end
  local review = M.review_current()
  local want = M.side_of(side)
  local lines = {}
  for _, draft in ipairs(M.drafts_sorted(review)) do
    if draft.anchor.path == file and draft.anchor.line and (draft.anchor.side or "RIGHT") == want then
      table.insert(lines, draft.anchor.line)
    end
  end
  local first, last, step = 1, #lines, 1
  if delta < 0 then
    first, last, step = #lines, 1, -1
  end
  for index = first, last, step do
    local target = lines[index]
    if (delta > 0 and target > line) or (delta < 0 and target < line) then
      vim.api.nvim_win_set_cursor(0, { target, 0 })
      return
    end
  end
  notify(delta > 0 and "No more comments in this file" or "No previous comments in this file")
end

function M.goto_next()
  goto_draft(1)
end

function M.goto_prev()
  goto_draft(-1)
end

---Show a draft: through the review's file panel when one is open, else by
---editing its file.
---@param draft fathom.Draft
function M.draft_show(draft)
  local anchor = draft.anchor
  if not anchor then
    return
  end
  local hooks = require("fathom.hooks")
  local explorer = hooks.get_explorer(vim.api.nvim_get_current_tabpage())
  if explorer then
    local file_data
    for _, node in ipairs(require("codediff.ui.explorer.tree").get_all_files(explorer.tree)) do
      if node.data.path == anchor.path then
        file_data = node.data
        break
      end
    end
    if not file_data then
      notify("Not in this review's file list: " .. anchor.path, vim.log.levels.WARN)
      return
    end
    explorer.on_file_select(file_data)
  else
    local root = require("fathom.utils").git_root()
    if not root then
      notify("Not in a git repository", vim.log.levels.WARN)
      return
    end
    vim.cmd.edit(vim.fn.fnameescape(root .. "/" .. anchor.path))
  end
  -- In a review, the pane of the draft's side once codediff shows the file.
  vim.defer_fn(function()
    if explorer then
      local original_win, modified_win = require("codediff.ui.lifecycle").get_windows(vim.api.nvim_get_current_tabpage())
      local win = anchor.side == "LEFT" and original_win or modified_win
      if win and vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_set_current_win(win)
      end
    end
    pcall(vim.api.nvim_win_set_cursor, 0, { anchor.line or 1, 0 })
  end, 100)
end

---Pick a draft of the current review and show it.
function M.list()
  local config = require("fathom.config").get()
  local all = M.drafts_sorted(M.review_current())
  if #all == 0 then
    notify("No comments yet")
    return
  end
  local items = {}
  for _, draft in ipairs(all) do
    local type_info = config.comment_types[draft.type]
    local icon = type_info and type_info.icon or "●"
    local name = type_info and type_info.name or draft.type
    local first = vim.trim(draft.body):match("^[^\n]*") or ""
    table.insert(items, { display = string.format("%s %s [%s] %s", icon, M.draft_location(draft), name, first), draft = draft })
  end
  vim.ui.select(items, {
    prompt = "Comments:",
    format_item = function(item)
      return item.display
    end,
  }, function(choice)
    if choice then
      M.draft_show(choice.draft)
    end
  end)
end

-- Export ------------------------------------------------------------------------------

---The current review as markdown for an agent or the clipboard; nil when it
---has nothing to say.
---@return string|nil markdown
---@return fathom.Review|nil review
function M.export_markdown()
  local review = M.review_current()
  if not review or (#review.drafts == 0 and vim.trim(review.body or "") == "") then
    return nil
  end
  return require("fathom.agent").agent_export(review), review
end

---Copy the export (export.clipboard) and hand it to export.on_export.
---@return string|nil markdown nil when there is nothing to export
---@return integer count drafts exported
function M.export_deliver()
  local markdown, review = M.export_markdown()
  if not markdown or not review then
    return nil, 0
  end
  local cfg = require("fathom.config").get().export or {}
  if cfg.clipboard ~= false then
    vim.fn.setreg("+", markdown)
    vim.fn.setreg("*", markdown)
  end
  if type(cfg.on_export) == "function" then
    local ok, err = pcall(cfg.on_export, markdown, review.drafts)
    if not ok then
      notify("export.on_export failed: " .. tostring(err), vim.log.levels.ERROR)
    end
  end
  return markdown, #review.drafts
end

---@param markdown string
---@param split string the split command
---@return integer buf
local function preview_open(markdown, split)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(markdown, "\n"))
  vim.api.nvim_set_option_value("filetype", "markdown", { buf = buf })
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.cmd(split)
  vim.api.nvim_win_set_buf(0, buf)
  return buf
end

---Copy the export to the clipboard and show it in a split (C); the drafts stay.
function M.export_clipboard()
  local markdown, count = M.export_deliver()
  if not markdown then
    notify("No comments to export", vim.log.levels.WARN)
    return
  end
  local cfg = require("fathom.config").get().export or {}
  local previous = vim.api.nvim_get_current_win()
  local height = math.min(#vim.split(markdown, "\n") + 1, 15)
  local buf = preview_open(markdown, "botright " .. height .. "split")
  vim.keymap.set("n", "q", function()
    vim.api.nvim_win_close(0, true)
    if vim.api.nvim_win_is_valid(previous) then
      vim.api.nvim_set_current_win(previous)
    end
  end, { buffer = buf, nowait = true })
  local targets = {}
  if cfg.clipboard ~= false then
    table.insert(targets, "clipboard")
  end
  if type(cfg.on_export) == "function" then
    table.insert(targets, "on_export")
  end
  local where = #targets > 0 and (" to " .. table.concat(targets, " and ")) or ""
  notify(string.format("Exported %d comment(s)%s", count, where))
end

---Show the export without copying it.
function M.preview()
  local markdown = M.export_markdown() or "No comments yet."
  preview_open(markdown, "vsplit")
end

function M.to_sidekick()
  local ok, sidekick_cli = pcall(require, "sidekick.cli")
  if not ok then
    notify("sidekick.nvim not installed", vim.log.levels.ERROR)
    return
  end
  local markdown, review = M.export_markdown()
  if not markdown or not review then
    notify("No comments to send", vim.log.levels.WARN)
    return
  end
  sidekick_cli.send({ msg = markdown })
  notify(string.format("Sent %d comment(s) to sidekick", #review.drafts))
end

---Archive the current review whole (:Fathom clear): nothing is deleted for
---good; :Fathom restore brings it back.
---@return string|nil archived path; nil when there was nothing to archive
---@return string|nil err
function M.review_archive_current()
  local target, err = M.target_current()
  if not target then
    return nil, err
  end
  local review, load_err = M.review_load(target)
  if load_err then
    return nil, load_err
  end
  if not review then
    return nil
  end
  if review.submission and review.submission.state == "submitting" then
    return nil, "A submit to GitHub was interrupted: resume it (Enter) or finish it on GitHub before archiving"
  end
  return core_review.review_archive(review)
end

return M
