-- Three-way merge of a review two Neovims changed: `base` is the review as
-- this one last read or wrote it, `ours` the table it has now, `disk` what
-- the file holds. Plain data in, data out; core/review saves the result.
--
-- What only one side changed is kept, whichever side it was. Where both
-- changed the same thing ours stays; an edited draft wins over a deleted one.
-- A draft whose lines were made against another commit than the merged review
-- is on comes back outdated, never on a guessed line.

local M = {}

local eq = vim.deep_equal

-- Merged by their own rules below, not key by key.
local KEYS_OWN = { drafts = true, draft_id_next = true, submission = true, revision = true, updated = true, version = true }
local DRAFT_KEYS_OWN = { anchor = true, outdated = true, updated = true }

---@param value any
---@param other any
---@return any the later of two times or counts, either of which may be missing
local function larger(value, other)
  return math.max(value or 0, other or 0)
end

---@param drafts fathom.Draft[]
---@return table<string, fathom.Draft>
local function by_id(drafts)
  local out = {}
  for _, draft in ipairs(drafts) do
    out[draft.id] = draft
  end
  return out
end

---The number the next draft gets: past every draft there is.
---@param drafts fathom.Draft[]
---@param saved integer
---@return integer
function M.draft_id_next(drafts, saved)
  local next_id = saved
  for _, draft in ipairs(drafts) do
    local number = tonumber(draft.id:match("^d(%d+)$"))
    if number and number >= next_id then
      next_id = number + 1
    end
  end
  return next_id
end

---Copy into `target`, for every key not in `skip`, what `disk` has where only
---the disk changed it.
---@param base table
---@param target table ours
---@param disk table
---@param skip table<string, boolean>
local function keys_merge(base, target, disk, skip)
  for _, side in ipairs({ base, disk }) do
    for key in pairs(side) do
      if not skip[key] and eq(target[key], base[key]) then
        target[key] = vim.deepcopy(disk[key])
      end
    end
  end
end

---@param base fathom.Review
---@param review fathom.Review
---@return boolean the old side starts from another commit than in `base`
local function old_side_moved(base, review)
  return review.base ~= base.base or review.old_commit ~= base.old_commit
end

---@param base fathom.Review
---@param review fathom.Review
---@return boolean every anchor was carried to other commits
local function review_moved(base, review)
  return review.commit ~= base.commit or old_side_moved(base, review)
end

---@param before fathom.Draft
---@param draft fathom.Draft
---@return boolean
local function anchor_changed(before, draft)
  return not eq(before.anchor, draft.anchor) or before.outdated ~= draft.outdated
end

---Did someone change this draft? Being carried along when the whole review
---moved to another commit is not a change to it.
---@param before fathom.Draft
---@param draft fathom.Draft
---@param moved boolean
---@return boolean
local function draft_edited(before, draft, moved)
  if before.body ~= draft.body or before.type ~= draft.type or before.reply_to ~= draft.reply_to then
    return true
  end
  return not moved and anchor_changed(before, draft)
end

---The drafts on disk whose text a merge drops: both sides rewrote it. The
---caller archives them first, so no text is lost.
---@param base fathom.Review
---@param ours fathom.Review
---@param disk fathom.Review
---@return fathom.Draft[]
function M.drafts_overwritten(base, ours, disk)
  local before, mine = by_id(base.drafts), by_id(ours.drafts)
  return vim.tbl_filter(function(draft)
    local old, own = before[draft.id], mine[draft.id]
    return old ~= nil and own ~= nil and own.body ~= draft.body and own.body ~= old.body and draft.body ~= old.body
  end, disk.drafts)
end

---Whether a submit recorded by another Neovim rules out what this one did.
---@param base fathom.Review
---@param ours fathom.Review
---@param disk fathom.Review
---@return string|nil err
local function submission_conflict(base, ours, disk)
  if eq(disk.submission, base.submission) then
    return nil
  end
  if not eq(ours.submission, base.submission) then
    -- Even when both records read the same: only one of them may send.
    return "another Neovim is submitting this review, or did; close it and open it again"
  end
  if not disk.submission then
    return nil
  end
  if disk.submission.state == "done" and (ours.body ~= base.body or ours.decision ~= base.decision) then
    return "another Neovim submitted this review; it is frozen"
  end
  if not eq(ours.drafts, base.drafts) or review_moved(base, ours) then
    return "another Neovim is submitting this review; drafts are frozen"
  end
  return nil
end

---Merge one draft both sides have into ours.
---@param before fathom.Draft
---@param draft fathom.Draft ours, changed in place
---@param other fathom.Draft the disk's
---@param ours_moved boolean
---@param disk_moved boolean
---@return "ours"|"disk"|nil whose anchor it has now; nil when neither changed it
local function draft_merge(before, draft, other, ours_moved, disk_moved)
  keys_merge(before, draft, other, DRAFT_KEYS_OWN)
  draft.updated = larger(draft.updated, other.updated)
  local ours_changed, disk_changed = anchor_changed(before, draft), anchor_changed(before, other)
  -- Put on other lines by hand there, only carried along here.
  local disk_by_hand = disk_changed and not disk_moved and ours_moved
  if ours_changed and not disk_by_hand then
    return "ours"
  end
  if not disk_changed then
    return nil
  end
  draft.anchor, draft.outdated = vim.deepcopy(other.anchor), other.outdated
  return "disk"
end

---Merge `disk` into `ours`, in place: draft tables and the drafts list stay
---the same tables. A new draft of ours whose id the disk used for another
---gets a new id. nil and an error, with `ours` untouched, when the disk has a
---submit recorded that rules out what ours changed.
---@param base fathom.Review
---@param ours fathom.Review
---@param disk fathom.Review
---@return { changed: boolean }|nil changed: ours is not what it was
---@return string|nil err
function M.review_merge(base, ours, disk)
  local conflict = submission_conflict(base, ours, disk)
  if conflict then
    return nil, conflict
  end
  local ours_before = vim.deepcopy(ours)
  local ours_moved, disk_moved = review_moved(base, ours), review_moved(base, disk)
  ---@type "ours"|"disk"|nil whose old side the merged review has, when it moved
  local old_side_from = old_side_moved(base, ours) and "ours" or old_side_moved(base, disk) and "disk" or nil

  if eq(ours.submission, base.submission) then
    ours.submission = vim.deepcopy(disk.submission)
  end
  keys_merge(base, ours, disk, KEYS_OWN)
  ours.updated = larger(ours.updated, disk.updated)

  local in_base, on_disk = by_id(base.drafts), by_id(disk.drafts)
  local merged, renumber = {}, {}
  ---@type table<fathom.Draft, "ours"|"disk"|nil>
  local anchor_from = {}
  local settled = {}
  for _, draft in ipairs(ours.drafts) do
    local before, other = in_base[draft.id], on_disk[draft.id]
    if before and other then
      anchor_from[draft] = draft_merge(before, draft, other, ours_moved, disk_moved)
      settled[draft.id] = true
      table.insert(merged, draft)
    elseif before then
      if draft_edited(before, draft, ours_moved) then
        anchor_from[draft] = "ours"
        table.insert(merged, draft)
      end
    else
      anchor_from[draft] = "ours"
      if other and eq(other, draft) then
        settled[draft.id] = true
      elseif other then
        table.insert(renumber, draft)
      end
      table.insert(merged, draft)
    end
  end
  for _, other in ipairs(disk.drafts) do
    local before = in_base[other.id]
    if not settled[other.id] and (not before or draft_edited(before, other, disk_moved)) then
      local added = vim.deepcopy(other)
      anchor_from[added] = "disk"
      table.insert(merged, added)
    end
  end

  local next_id = M.draft_id_next(merged, larger(ours.draft_id_next, disk.draft_id_next))
  for _, draft in ipairs(renumber) do
    draft.id = "d" .. next_id
    next_id = next_id + 1
  end
  ours.draft_id_next = next_id

  for index = 1, math.max(#merged, #ours.drafts) do
    ours.drafts[index] = merged[index]
  end
  for _, draft in ipairs(merged) do
    local anchor = draft.anchor
    if anchor then
      local from = anchor_from[draft]
      local old_side_other = anchor.side == "LEFT" and old_side_from ~= nil and from ~= nil and from ~= old_side_from
      if anchor.commit ~= ours.commit or old_side_other then
        draft.outdated = true
      end
    end
  end

  for _, key in ipairs({ "draft_id_next", "updated", "revision", "uid" }) do
    ours_before[key] = ours[key]
  end
  return { changed = not eq(ours_before, ours) }
end

return M
