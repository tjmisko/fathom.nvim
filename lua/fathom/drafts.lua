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
---@field old_commit string|nil for a local review: the commit `base` names
---@field root string|nil for a local review: the checkout git runs in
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
    base = session.base_shown or session.base,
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
    old_commit = target.old_commit,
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

---Why lines read here cannot go on the review: another Neovim moved it to a
---commit that is not the one on screen.
---@param review fathom.Review
---@param target fathom.ReviewTarget
---@return string|nil
local function commit_moved(review, target)
  if not target.commit or review.commit == target.commit then
    return nil
  end
  return string.format("the review moved to %s in another Neovim; pause it here and open it again", review.commit:sub(1, 7))
end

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
    local moved = commit_moved(review, target)
    if moved then
      return nil, moved
    end
    require("fathom.review_local").old_side_follow(review, target)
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
    local moved = commit_moved(review, target)
    if moved then
      return nil, moved
    end
    require("fathom.review_local").old_side_follow(review, target)
    return core_review.review_draft_move(review, id, anchor)
  end)
end

---Move drafts on the working tree to the lines they ended up on after an
---edit (notes on a written file). Only a working-tree review moves this way.
---@param moves table<string, { line: integer, line_end: integer|nil }> by draft id
---@param target fathom.ReviewTarget|nil
---Outdated drafts stay: only the user says which lines they are about now.
---@return integer moved
---@return string|nil err
function M.drafts_relocate(moves, target)
  target = target or M.target_current()
  if not target or target.commit ~= require("fathom.review_local").WORKTREE or next(moves) == nil then
    return 0
  end
  local moved, err = review_change(target, function(review)
    if review.commit ~= target.commit then
      return 0
    end
    local count = 0
    for id, lines in pairs(moves) do
      local draft = core_review.review_draft_find(review, id)
      -- An outdated one is on lines nobody checked: moving with the file does not
      -- fix it, and review_draft_move would call it fixed.
      if draft and draft.anchor and draft.anchor.line and not draft.outdated and draft.anchor.commit == review.commit then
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
  return moved or 0, err
end

---How many drafts the current review has.
---@return integer
function M.count()
  local review = M.review_current()
  return review and #review.drafts or 0
end

-- Buffer lines and stored lines (line_map.lua) ----------------------------------------------

---The lines of `buf` as an anchor on the review's commit, or why they are
---not lines of it: a line that exists only in an edit cannot take a comment,
---because the comment would be about another line there.
---@param path string
---@param side string|nil "old"/"new" or "LEFT"/"RIGHT"
---@param first integer buffer line
---@param last integer|nil
---@param target fathom.ReviewTarget
---@param buf integer|nil the buffer showing `path`; the current one when nil
---@return table|nil anchor
---@return string|nil message for the user
function M.anchor_at_lines(path, side, first, last, target, buf)
  local line_map = require("fathom.line_map")
  buf = buf or vim.api.nvim_get_current_buf()
  last = last or first
  if last < first then
    first, last = last, first
  end
  local root = line_map.root_current()
  local place = root and line_map.place_of(buf, root, path, M.side_of(side), target.commit) or nil
  local stored_first, stored_last = line_map.stored(buf, place, first, last)
  if stored_first then
    return M.anchor_of(path, side, stored_first, stored_last --[[@as integer]])
  end
  local lines = last > first and string.format("Lines %d-%d", first, last) or "Line " .. first
  local config = require("fathom.config")
  local file_key = config.keys(config.get().keymaps.add_file_comment)[1]
  file_key = file_key and " (" .. file_key .. ")" or ""
  if place.rev == line_map.WORKTREE then
    if stored_last == "edited" then
      return nil, lines .. " changed since the file was written: :w it, then comment"
    end
    return nil, "Could not read " .. path .. " to find the line in it"
  end
  local commit = place.rev:sub(1, 7)
  if stored_last == "edited" then
    return nil, string.format("%s: edited here, not in %s, the commit under review. Comment on a line of that commit, or on the file%s", lines, commit, file_key)
  end
  if stored_last == "missing" then
    return nil, string.format("%s is not in %s, the commit under review, so its lines cannot take comments; the file can%s", path, commit, file_key)
  end
  return nil, string.format("Could not read %s at %s to find the line in it", path, commit)
end

---The review with its drafts on `path`'s `side` anchored on the lines of
---the current buffer they are on now, for looking drafts up by buffer line.
---Find a draft of it again by id before changing it.
---@param review fathom.Review|nil
---@param path string
---@param side string|nil
---@return fathom.Review|nil
local function review_as_shown(review, path, side)
  if not review then
    return nil
  end
  local line_map = require("fathom.line_map")
  local buf = vim.api.nvim_get_current_buf()
  local root = line_map.root_current()
  local side_wanted = M.side_of(side)
  local drafts_shown = {}
  for _, draft in ipairs(review.drafts) do
    local anchor = draft.anchor
    if root and anchor and anchor.path == path and anchor.line and (anchor.side or "RIGHT") == side_wanted then
      local place = line_map.place_of(buf, root, path, side_wanted, anchor.commit)
      local first, last = line_map.draft_shown(buf, place, draft)
      anchor = vim.tbl_extend("force", {}, anchor, { line = first, line_end = last })
      draft = vim.tbl_extend("force", {}, draft, { anchor = anchor })
    end
    table.insert(drafts_shown, draft)
  end
  return vim.tbl_extend("force", {}, review, { drafts = drafts_shown })
end

-- Comment entry at the cursor ---------------------------------------------------------

---Messages of comment entry, as the user sees them.
local SAY = {
  no_position = "No file line under the cursor to comment on",
  no_file = "No file under the cursor to comment on",
  no_selection = "No file lines selected to comment on",
  line_taken = "A draft is on this line already: edit it instead",
  range_taken = "A draft is on these lines already: edit it instead",
  no_draft = "No draft on this line",
  deleted = "Comment deleted; :Fathom restore brings it back",
  frozen = "A submit of this review has not finished, so its drafts cannot change; finish it on the finish screen first",
}

---Draw the signs again once the change has landed: in the review's panes
---and on ordinary file buffers.
local function signs_redraw()
  vim.schedule(function()
    pcall(function()
      require("fathom.ui.signs").refresh()
    end)
  end)
end

---Say so when the review's drafts cannot change now, before the user writes
---text that could not be saved.
---@param review fathom.Review|nil
---@return boolean frozen
function M.frozen_say(review)
  if not review or not review.submission then
    return false
  end
  notify(SAY.frozen, vim.log.levels.WARN)
  return true
end

---The target a comment at the cursor goes to, and its review; nil after
---saying why there is none.
---@return fathom.ReviewTarget|nil
---@return fathom.Review|nil
local function entry_review()
  local target, target_err = M.target_current()
  if not target then
    notify(tostring(target_err or "No review to add to"), vim.log.levels.WARN)
    return nil
  end
  local review, read_err = M.review_load(target)
  if read_err then
    notify("Could not read the review: " .. read_err, vim.log.levels.ERROR)
    return nil
  end
  if M.frozen_say(review) then
    return nil
  end
  return target, review
end

---Open the compose float; each write there goes to `save`, which returns the
---stored draft or why it could not be stored (the float then stays open).
---@param spot string what the comment is on; unsaved text comes back there
---@param type_initial string|nil
---@param text_initial string|nil
---@param save fun(comment_type: string, text: string): fathom.Draft|nil, string|nil
---@param saved_message fun(comment_type: string): string
---@param on_saved fun()|nil once the float closed, when something was saved
local function compose_then_save(spot, type_initial, text_initial, save, saved_message, on_saved)
  require("fathom.ui.compose").open(type_initial, text_initial, function(comment_type)
    if not comment_type then
      return
    end
    notify(saved_message(comment_type))
    if on_saved then
      on_saved()
    end
  end, {
    spot = spot,
    save = function(comment_type, text)
      local draft, save_err = save(comment_type, text)
      if not draft then
        return nil, "Could not save the draft: " .. tostring(save_err)
      end
      signs_redraw()
      return true
    end,
  })
end

---@param target fathom.ReviewTarget
---@param ... any what tells the spot from the review's others
---@return string
local function spot_of(target, ...)
  local parts = { target.kind, target.repo, tostring(target.pr or target.key) }
  for _, part in ipairs({ ... }) do
    table.insert(parts, tostring(part))
  end
  return table.concat(parts, "\0")
end

---The anchor for a comment being written on lines `first`..`last`. A
---commit's lines stay what they are; the working tree's may move while the
---float is open (:wqa writes the file first), so they are followed.
---@param anchor table as it is now
---@param target fathom.ReviewTarget
---@param first integer buffer line
---@param last integer
---@return fun(): table
local function anchor_follow(anchor, target, first, last)
  if target.commit ~= require("fathom.review_local").WORKTREE or anchor.side ~= "RIGHT" then
    return function()
      return anchor
    end
  end
  local buf = vim.api.nvim_get_current_buf()
  local lines_now = require("fathom.line_map").follow(buf, first, last)
  return function()
    local first_now, last_now = lines_now()
    return first_now and M.anchor_at_lines(anchor.path, anchor.side, first_now, last_now, target, buf) or anchor
  end
end

---Compose a new draft. The first write adds it, later ones change it.
---@param type_initial string|nil
---@param anchor table
---@param anchor_now fun(): table the anchor when it is saved
---@param target fathom.ReviewTarget
---@param noun string "comment" or "file comment"
local function compose_new(type_initial, anchor, anchor_now, target, noun)
  local id = nil
  local spot = spot_of(target, anchor.path, anchor.side or "", anchor.line or "", anchor.line_end or "")
  compose_then_save(spot, type_initial, nil, function(comment_type, text)
    if id then
      return M.draft_edit(id, { type = comment_type, body = text }, target)
    end
    local fields = vim.tbl_extend("force", {}, anchor_now(), { type = comment_type, body = text })
    local draft, err = M.draft_add(fields, target)
    id = draft and draft.id
    return draft, err
  end, function(comment_type)
    return "Added " .. comment_type .. " " .. noun
  end)
end

---Edit a draft's type and text in the compose float.
---@param draft fathom.Draft
---@param target fathom.ReviewTarget
---@param on_saved fun()|nil
---@param saved_text string|nil the message once saved
function M.draft_edit_open(draft, target, on_saved, saved_text)
  compose_then_save(spot_of(target, "draft", draft.id, draft.created), draft.type, draft.body, function(comment_type, text)
    return M.draft_edit(draft.id, { type = comment_type, body = text }, target)
  end, function()
    return saved_text or "Draft updated"
  end, on_saved)
end

---Comment on the cursor line, unless a draft is on it already.
---@param type_initial string|nil nil: the compose float's first type
function M.add_at_cursor(type_initial)
  local diff_tab = require("fathom.diff_tab")
  local path, line, side = diff_tab.cursor_position()
  if not path or not line then
    notify(SAY.no_position, vim.log.levels.WARN)
    return
  end
  local target, review = entry_review()
  if not target then
    return
  end
  if M.draft_at_line(review_as_shown(review, path, side), path, side, line) then
    notify(SAY.line_taken, vim.log.levels.WARN)
    return
  end
  local anchor, refusal = M.anchor_at_lines(path, side, line, line, target)
  if not anchor then
    notify(tostring(refusal), vim.log.levels.WARN)
    return
  end
  compose_new(type_initial, anchor, anchor_follow(anchor, target, line, line), target, "comment")
end

---Comment on the whole file the cursor is in; with a file draft there
---already, edit that one.
---@param type_initial string|nil
function M.file_comment(type_initial)
  local path = require("fathom.diff_tab").cursor_position()
  if not path then
    notify(SAY.no_file, vim.log.levels.WARN)
    return
  end
  local target, review = entry_review()
  if not target then
    return
  end
  local draft_existing = M.draft_file(review, path)
  if draft_existing then
    M.draft_edit_open(draft_existing, target, nil, "File draft updated")
    return
  end
  local anchor = M.anchor_of(path)
  compose_new(type_initial, anchor, function()
    return anchor
  end, target, "file comment")
end

---Comment on lines `line_first`..`line_last` of the cursor's file; without
---them, on the last visual selection. Refused when a draft shares a line.
---@param type_initial string|nil
---@param line_first integer|nil
---@param line_last integer|nil
function M.add_for_range(type_initial, line_first, line_last)
  local diff_tab = require("fathom.diff_tab")
  local path, side
  if line_first and line_last then
    path, _, side = diff_tab.cursor_position()
  else
    path, line_first, line_last, side = diff_tab.visual_range()
  end
  if not path or not line_first or not line_last then
    notify(SAY.no_selection, vim.log.levels.WARN)
    return
  end
  line_first, line_last = math.min(line_first, line_last), math.max(line_first, line_last)
  local target, review = entry_review()
  if not target then
    return
  end
  if M.draft_overlapping(review_as_shown(review, path, side), path, side, line_first, line_last) then
    notify(SAY.range_taken, vim.log.levels.WARN)
    return
  end
  local anchor, refusal = M.anchor_at_lines(path, side, line_first, line_last, target)
  if not anchor then
    notify(tostring(refusal), vim.log.levels.WARN)
    return
  end
  compose_new(type_initial, anchor, anchor_follow(anchor, target, line_first, line_last), target, "comment")
end

---The draft the cursor is on, with its target; nil when there is none.
---@return fathom.Draft|nil
---@return fathom.ReviewTarget|nil
function M.draft_under_cursor()
  local path, line, side = require("fathom.diff_tab").cursor_position()
  if not path or not line then
    return nil
  end
  local target = M.target_current()
  if not target then
    return nil
  end
  local review = M.review_load(target)
  local shown = M.draft_at_cursor(review_as_shown(review, path, side), path, side, line)
  if not review or not shown then
    return nil, target
  end
  return core_review.review_draft_find(review, shown.id), target
end

---The draft at the cursor for an edit or delete, nil after saying why not.
---@return fathom.Draft|nil
---@return fathom.ReviewTarget|nil
local function draft_for_change()
  local path, line = require("fathom.diff_tab").cursor_position()
  if not path or not line then
    notify(SAY.no_position, vim.log.levels.WARN)
    return nil
  end
  local draft, target = M.draft_under_cursor()
  if not draft or not target then
    notify(SAY.no_draft, vim.log.levels.WARN)
    return nil
  end
  if M.frozen_say(M.review_load(target)) then
    return nil
  end
  return draft, target
end

---Edit the draft at the cursor.
function M.edit_at_cursor()
  local draft, target = draft_for_change()
  if not draft or not target then
    return
  end
  M.draft_edit_open(draft, target)
end

---Delete the draft at the cursor, after asking; it goes to the archive.
function M.delete_at_cursor()
  local draft, target = draft_for_change()
  if not draft or not target then
    return
  end
  vim.ui.select({ "Yes", "No" }, { prompt = "Delete this draft?" }, function(answer)
    if answer ~= "Yes" then
      return
    end
    local deleted, delete_err = M.draft_delete(draft.id, target)
    if not deleted then
      notify("Could not delete the draft: " .. tostring(delete_err), vim.log.levels.WARN)
      return
    end
    signs_redraw()
    notify(SAY.deleted)
  end)
end

---Move the cursor to the nearest draft line after (`delta` 1) or before
---(-1) it, in this file and on the cursor's side.
---@param delta integer
local function draft_line_step(delta)
  local path, line, side = require("fathom.diff_tab").cursor_position()
  if not path or not line then
    return
  end
  local side_wanted = M.side_of(side)
  local line_best = nil
  for _, draft in ipairs(M.drafts_sorted(review_as_shown(M.review_current(), path, side))) do
    local anchor = draft.anchor
    local on_side = anchor.path == path and anchor.line and (anchor.side or "RIGHT") == side_wanted
    if on_side and (anchor.line - line) * delta > 0 then
      if not line_best or (anchor.line - line_best) * delta < 0 then
        line_best = anchor.line
      end
    end
  end
  if not line_best then
    notify(delta > 0 and "No draft below in this file" or "No draft above in this file")
    return
  end
  vim.api.nvim_win_set_cursor(0, { line_best, 0 })
end

---The next draft line in this file.
function M.goto_next()
  draft_line_step(1)
end

---The previous draft line in this file.
function M.goto_prev()
  draft_line_step(-1)
end

---Put the cursor on a draft's line in the current window.
---@param draft fathom.Draft
function M.cursor_to_draft(draft)
  local anchor = draft.anchor
  if not anchor.line then
    pcall(vim.api.nvim_win_set_cursor, 0, { 1, 0 })
    return
  end
  local shown = review_as_shown({ drafts = { draft } }, anchor.path, anchor.side)
  pcall(vim.api.nvim_win_set_cursor, 0, { shown.drafts[1].anchor.line, 0 })
end

---Show a draft: through the review's file panel when one is open, else by
---editing its file; then the cursor goes to its line, in the pane of its side.
---@param draft fathom.Draft
function M.draft_show(draft)
  local anchor = draft.anchor
  if not anchor then
    return
  end
  local diff_tab = require("fathom.diff_tab")
  local tabpage = vim.api.nvim_get_current_tabpage()
  local explorer = diff_tab.explorer(tabpage)
  if not explorer then
    local root = require("fathom.repo").root()
    if not root then
      notify("Not in a git repository", vim.log.levels.WARN)
      return
    end
    vim.cmd.edit(vim.fn.fnameescape(root .. "/" .. anchor.path))
    vim.defer_fn(function()
      M.cursor_to_draft(draft)
    end, 100)
    return
  end

  local file_in_panel = nil
  for _, file in ipairs(require("fathom.reviewed").files_visible(explorer)) do
    if file.path == anchor.path then
      file_in_panel = file
      break
    end
  end
  if not file_in_panel then
    notify("Not among this review's files: " .. anchor.path, vim.log.levels.WARN)
    return
  end
  explorer.on_file_select(file_in_panel)
  -- Once codediff shows the file.
  vim.defer_fn(function()
    local win_old, win_new = diff_tab.windows(vim.api.nvim_get_current_tabpage())
    local win = anchor.side == "LEFT" and win_old or win_new
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_set_current_win(win)
    end
    M.cursor_to_draft(draft)
  end, 100)
end

---Pick one of the review's drafts and show it.
function M.list()
  local comment_types = require("fathom.config").get().comment_types
  local drafts = M.drafts_sorted(M.review_current())
  if #drafts == 0 then
    notify("No drafts in this review yet")
    return
  end
  local function label(draft)
    local info = comment_types[draft.type]
    local first_line = vim.trim(draft.body):match("^[^\n]*") or ""
    return table.concat({ info and info.icon or "●", M.draft_location(draft), "[" .. (info and info.name or draft.type) .. "]", first_line }, " ")
  end
  vim.ui.select(drafts, { prompt = "Drafts:", format_item = label }, function(draft)
    if draft then
      M.draft_show(draft)
    end
  end)
end

-- Export ------------------------------------------------------------------------------

---The review open now as markdown for an agent or the clipboard; nil when
---it says nothing (no drafts, no body).
---@return string|nil markdown
---@return fathom.Review|nil review
function M.export_markdown()
  local review = M.review_current()
  if not review then
    return nil
  end
  if #review.drafts == 0 and vim.trim(review.body or "") == "" then
    return nil
  end
  local agent = require("fathom.agent")
  return agent.agent_export(agent.review_on_disk(review, M.session_active())), review
end

---Where an export goes, by export options: "clipboard", "on_export", both,
---or neither.
---@param export_options FathomExportConfig
---@return string[]
local function export_destinations(export_options)
  local destinations = {}
  if export_options.clipboard ~= false then
    table.insert(destinations, "clipboard")
  end
  if type(export_options.on_export) == "function" then
    table.insert(destinations, "on_export")
  end
  return destinations
end

---Hand the export to its destinations: the + and * registers
---(export.clipboard) and export.on_export.
---@return string|nil markdown nil when the review has nothing to say
---@return integer count how many drafts went
function M.export_deliver()
  local markdown, review = M.export_markdown()
  if not markdown or not review then
    return nil, 0
  end
  local export_options = require("fathom.config").get().export or {}
  for _, destination in ipairs(export_destinations(export_options)) do
    if destination == "clipboard" then
      for _, register in ipairs({ "+", "*" }) do
        vim.fn.setreg(register, markdown)
      end
    else
      local ok, callback_err = pcall(export_options.on_export, markdown, review.drafts)
      if not ok then
        notify("export.on_export failed: " .. tostring(callback_err), vim.log.levels.ERROR)
      end
    end
  end
  return markdown, #review.drafts
end

---Show `markdown` read-only in a new window made by `split_cmd`.
---@param markdown string
---@param split_cmd string
---@return integer buf_export
---@return integer win_export
local function export_show(markdown, split_cmd)
  local buf_export = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf_export, 0, -1, false, vim.split(markdown, "\n", { plain = true }))
  vim.bo[buf_export].filetype = "markdown"
  vim.bo[buf_export].modifiable = false
  vim.bo[buf_export].bufhidden = "wipe"
  vim.cmd(split_cmd)
  local win_export = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win_export, buf_export)
  return buf_export, win_export
end

---Export the drafts (clipboard, on_export) and show the export in a split;
---q closes it. The drafts stay.
function M.export_clipboard()
  local markdown, count = M.export_deliver()
  if not markdown then
    notify("Nothing to export: no drafts and no review body", vim.log.levels.WARN)
    return
  end
  local win_back = vim.api.nvim_get_current_win()
  local rows = math.min(#vim.split(markdown, "\n") + 1, 15)
  local buf_export, win_export = export_show(markdown, "botright " .. rows .. "split")
  local function export_close()
    if vim.api.nvim_win_is_valid(win_export) then
      vim.api.nvim_win_close(win_export, true)
    end
    if vim.api.nvim_win_is_valid(win_back) then
      vim.api.nvim_set_current_win(win_back)
    end
  end
  vim.keymap.set("n", "q", export_close, { buffer = buf_export, nowait = true })
  local destinations = export_destinations(require("fathom.config").get().export or {})
  local where = #destinations > 0 and (" to " .. table.concat(destinations, " and ")) or ""
  notify(string.format("Exported %d draft(s)%s", count, where))
end

---Show the export without sending it anywhere.
function M.preview()
  export_show(M.export_markdown() or "No drafts yet.", "vsplit")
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
    return nil, "A submit to GitHub was interrupted: resume it (<leader>Enter on the finish screen) or finish it on GitHub before archiving"
  end
  return core_review.review_archive(review)
end

---Finish the review open now on its finish screen (:Fathom close).
function M.review_finish()
  if not M.session_active() then
    notify("Not in a review", vim.log.levels.WARN)
    return
  end
  require("fathom.pr").exit(false)
end

---Archive the review open now and drop its reviewed marks (:Fathom clear);
---:Fathom restore brings the drafts back.
function M.review_clear()
  local reviewed = require("fathom.reviewed")
  local had_marks = reviewed.count() > 0
  local archived, archive_err = M.review_archive_current()
  if archive_err then
    notify("Could not archive the review: " .. archive_err, vim.log.levels.WARN)
    return
  end
  reviewed.clear()
  signs_redraw()
  if archived then
    notify("Drafts archived; :Fathom restore brings them back")
  elseif had_marks then
    notify("Reviewed marks dropped")
  else
    notify("Nothing to clear: no drafts and no reviewed marks")
  end
end

return M
