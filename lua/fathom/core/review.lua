-- Reviews and their drafts: the local source of truth.
--
-- Plain functions over plain tables, plus load/save/archive through
-- core/storage. The rules this module keeps:
--   2. Only you change your drafts. Nothing here takes a pull or a cache;
--      drafts change only through the functions below.
--   4. A review is pinned to a commit. Every draft is anchored to it; moving
--      the review to a new commit carries each draft or marks it outdated.
--   5. A submit happens at most once. The submission record is set to
--      "submitting" (and saved) before any request; drafts are frozen while
--      it is set (the body and decision until it is done).

local anchor = require("fathom.core.anchor")
local merge = require("fathom.core.merge")
local storage = require("fathom.core.storage")

local M = {}

M.VERSION = 1

M.DRAFT_TYPES = { note = true, suggestion = true, issue = true, praise = true, question = true }
M.DECISIONS = { comment = true, changes = true, approve = true }
M.SIDES = { LEFT = true, RIGHT = true }

---@class fathom.Draft
---@field id string stable within its review, never reused
---@field type "note"|"suggestion"|"issue"|"praise"|"question"
---@field anchor fathom.Anchor|nil nil only for a reply
---@field reply_to string|nil GitHub thread id this draft replies to
---@field body string
---@field created integer
---@field updated integer
---@field outdated boolean|nil true when moving the review could not carry it

---@class fathom.Submission
---@field state "submitting"|"done"
---@field review_id string|nil GitHub review id, once known
---@field create_sent boolean|nil the request creating the review was sent; until then no pending review on GitHub can be fathom's
---@field commit string
---@field at integer

---@class fathom.Review
---@field kind "pr"|"local"
---@field repo string owner/name
---@field pr integer|nil
---@field branch string|nil for local reviews
---@field commit string pinned commit
---@field base string|nil
---@field old_commit string|nil for local reviews: the commit `base` was when old-side lines were last placed
---@field head string|nil head branch
---@field body string
---@field decision "comment"|"changes"|"approve"
---@field drafts fathom.Draft[]
---@field draft_id_next integer
---@field submission fathom.Submission|nil
---@field created integer
---@field updated integer
---@field uid string|nil made on the first save; tells this review from a later one of the same PR or branch
---@field revision integer|nil counts the saves

---@param value any
---@return boolean
local function string_nonempty(value)
  return type(value) == "string" and value ~= ""
end

---@param value any
---@return boolean
local function integer_positive(value)
  return type(value) == "number" and value >= 1 and value == math.floor(value)
end

---@param now integer|nil
---@return integer
local function time_now(now)
  return now or os.time()
end

---Validate an anchor's shape. Line anchors need side and line; line_end, when
---given, is not before line.
---@param value any
---@return boolean|nil ok
---@return string|nil err
function M.anchor_validate(value)
  if type(value) ~= "table" then
    return nil, "anchor must be a table"
  end
  if not string_nonempty(value.commit) then
    return nil, "anchor needs a commit"
  end
  if not string_nonempty(value.path) then
    return nil, "anchor needs a path"
  end
  if value.line == nil and value.line_end == nil and value.side == nil then
    return true
  end
  if not M.SIDES[value.side] then
    return nil, "anchor side must be LEFT or RIGHT"
  end
  if not integer_positive(value.line) then
    return nil, "anchor line must be a positive integer"
  end
  if value.line_end ~= nil and (not integer_positive(value.line_end) or value.line_end < value.line) then
    return nil, "anchor line_end must be an integer not before line"
  end
  return true
end

---@param value any
---@return fathom.Anchor
local function anchor_copy(value)
  return {
    commit = value.commit,
    path = value.path,
    side = value.side,
    line = value.line,
    line_end = value.line_end,
  }
end

---New review pinned to `fields.commit`. A PR review needs `pr`; a local
---review needs `branch`.
---@param fields { repo: string, commit: string, pr?: integer, branch?: string, base?: string, old_commit?: string, head?: string }
---@param now integer|nil
---@return fathom.Review|nil
---@return string|nil err
function M.review_new(fields, now)
  if type(fields) ~= "table" then
    return nil, "fields must be a table"
  end
  if not storage.repo_slug(fields.repo) then
    return nil, "repo must look like owner/name"
  end
  if not string_nonempty(fields.commit) then
    return nil, "a review needs a commit to pin to"
  end
  local kind
  if fields.pr ~= nil then
    if not integer_positive(fields.pr) then
      return nil, "pr must be a positive integer"
    end
    kind = "pr"
  elseif string_nonempty(fields.branch) then
    kind = "local"
  else
    return nil, "a review needs a pr number or a branch"
  end
  local time = time_now(now)
  return {
    kind = kind,
    repo = fields.repo,
    pr = fields.pr,
    branch = kind == "local" and fields.branch or nil,
    commit = fields.commit,
    base = fields.base,
    old_commit = fields.old_commit,
    head = fields.head,
    body = "",
    decision = "comment",
    drafts = {},
    draft_id_next = 1,
    submission = nil,
    created = time,
    updated = time,
  }
end

---@param review fathom.Review
---@return boolean|nil ok
---@return string|nil err
local function review_mutable(review)
  if review.submission then
    return nil, "the review is being submitted; drafts are frozen"
  end
  return true
end

---@param review fathom.Review
---@param id string
---@return fathom.Draft|nil
---@return integer|nil index
function M.review_draft_find(review, id)
  for index, draft in ipairs(review.drafts) do
    if draft.id == id then
      return draft, index
    end
  end
  return nil
end

---Add a draft. Its anchor is pinned to the review's commit: an anchor that
---names another commit is refused. A reply (`reply_to`) may omit the anchor.
---@param review fathom.Review
---@param fields { type?: string, anchor?: table, reply_to?: string, body: string }
---@param now integer|nil
---@return fathom.Draft|nil
---@return string|nil err
function M.review_draft_add(review, fields, now)
  local mutable, mutable_err = review_mutable(review)
  if not mutable then
    return nil, mutable_err
  end
  if type(fields) ~= "table" then
    return nil, "fields must be a table"
  end
  local draft_type = fields.type or "note"
  if not M.DRAFT_TYPES[draft_type] then
    return nil, "unknown draft type: " .. tostring(draft_type)
  end
  if type(fields.body) ~= "string" or vim.trim(fields.body) == "" then
    return nil, "a draft needs a body"
  end
  if fields.reply_to ~= nil and not string_nonempty(fields.reply_to) then
    return nil, "reply_to must be a thread id"
  end

  local draft_anchor = nil
  if fields.anchor ~= nil or fields.reply_to == nil then
    if type(fields.anchor) ~= "table" then
      return nil, "a draft needs an anchor"
    end
    local candidate = anchor_copy(fields.anchor)
    candidate.commit = candidate.commit or review.commit
    if candidate.commit ~= review.commit then
      return nil, string.format("anchor is on %s but the review is pinned to %s", candidate.commit, review.commit)
    end
    local ok, err = M.anchor_validate(candidate)
    if not ok then
      return nil, err
    end
    draft_anchor = candidate
  end

  local time = time_now(now)
  ---@type fathom.Draft
  local draft = {
    id = "d" .. review.draft_id_next,
    type = draft_type,
    anchor = draft_anchor,
    reply_to = fields.reply_to,
    body = fields.body,
    created = time,
    updated = time,
  }
  review.draft_id_next = review.draft_id_next + 1
  table.insert(review.drafts, draft)
  review.updated = time
  return draft
end

---Change a draft's body and/or type.
---@param review fathom.Review
---@param id string
---@param changes { body?: string, type?: string }
---@param now integer|nil
---@return fathom.Draft|nil
---@return string|nil err
function M.review_draft_edit(review, id, changes, now)
  local mutable, mutable_err = review_mutable(review)
  if not mutable then
    return nil, mutable_err
  end
  local draft = M.review_draft_find(review, id)
  if not draft then
    return nil, "no draft " .. tostring(id)
  end
  if type(changes) ~= "table" then
    return nil, "changes must be a table"
  end
  if changes.type ~= nil and not M.DRAFT_TYPES[changes.type] then
    return nil, "unknown draft type: " .. tostring(changes.type)
  end
  if changes.body ~= nil and (type(changes.body) ~= "string" or vim.trim(changes.body) == "") then
    return nil, "a draft needs a body; delete it instead"
  end
  draft.type = changes.type or draft.type
  draft.body = changes.body or draft.body
  local time = time_now(now)
  draft.updated = time
  review.updated = time
  return draft
end

---@param review fathom.Review
---@param id string
---@param now integer|nil
---@return boolean|nil ok
---@return string|nil err
function M.review_draft_delete(review, id, now)
  local mutable, mutable_err = review_mutable(review)
  if not mutable then
    return nil, mutable_err
  end
  local _, index = M.review_draft_find(review, id)
  if not index then
    return nil, "no draft " .. tostring(id)
  end
  table.remove(review.drafts, index)
  review.updated = time_now(now)
  return true
end

---Put back a draft that was taken out of this review, as it was: same id,
---same anchor (undoing a delete).
---@param review fathom.Review
---@param draft fathom.Draft
---@param now integer|nil
---@return boolean|nil ok
---@return string|nil err
function M.review_draft_put_back(review, draft, now)
  local mutable, mutable_err = review_mutable(review)
  if not mutable then
    return nil, mutable_err
  end
  if M.review_draft_find(review, draft.id) then
    return nil, "draft " .. draft.id .. " is still in the review"
  end
  table.insert(review.drafts, draft)
  review.updated = time_now(now)
  return true
end

---Re-anchor a draft on the review's commit. This is how an outdated draft is
---fixed, so it clears `outdated`.
---@param review fathom.Review
---@param id string
---@param new_anchor table
---@param now integer|nil
---@return fathom.Draft|nil
---@return string|nil err
function M.review_draft_move(review, id, new_anchor, now)
  local mutable, mutable_err = review_mutable(review)
  if not mutable then
    return nil, mutable_err
  end
  local draft = M.review_draft_find(review, id)
  if not draft then
    return nil, "no draft " .. tostring(id)
  end
  if type(new_anchor) ~= "table" then
    return nil, "anchor must be a table"
  end
  local candidate = anchor_copy(new_anchor)
  candidate.commit = candidate.commit or review.commit
  if candidate.commit ~= review.commit then
    return nil, string.format("anchor is on %s but the review is pinned to %s", candidate.commit, review.commit)
  end
  local ok, err = M.anchor_validate(candidate)
  if not ok then
    return nil, err
  end
  draft.anchor = candidate
  draft.outdated = nil
  local time = time_now(now)
  draft.updated = time
  review.updated = time
  return draft
end

-- The body and decision go out only with the last request of a submit, so
-- they may change while a submit is interrupted (an approve GitHub refused can
-- become a comment); once it is done they are frozen like the drafts.
---@param review fathom.Review
---@return boolean|nil ok
---@return string|nil err
local function review_verdict_mutable(review)
  if review.submission and review.submission.state == "done" then
    return nil, "the review was submitted; it is frozen"
  end
  return true
end

---@param review fathom.Review
---@param body string
---@param now integer|nil
---@return boolean|nil ok
---@return string|nil err
function M.review_body_set(review, body, now)
  local mutable, mutable_err = review_verdict_mutable(review)
  if not mutable then
    return nil, mutable_err
  end
  if type(body) ~= "string" then
    return nil, "body must be a string"
  end
  review.body = body
  review.updated = time_now(now)
  return true
end

---@param review fathom.Review
---@param decision string
---@param now integer|nil
---@return boolean|nil ok
---@return string|nil err
function M.review_decision_set(review, decision, now)
  local mutable, mutable_err = review_verdict_mutable(review)
  if not mutable then
    return nil, mutable_err
  end
  if not M.DECISIONS[decision] then
    return nil, "decision must be comment, changes or approve"
  end
  review.decision = decision
  review.updated = time_now(now)
  return true
end

---Move the review to `commit_to`, carrying every draft with `git diff A B`
---where A is the pinned commit, and old-side (LEFT) lines with
---`opts.base_diff` when the base moved. Drafts that cannot be carried keep
---their old anchor and are marked outdated; replies have no anchor and stay.
---@param review fathom.Review
---@param commit_to string
---@param diff string|fathom.DiffFile[]
---@param now integer|nil
---@param opts { base_diff: string|fathom.DiffFile[]|nil }|nil
---@return { carried: string[], outdated: string[] }|nil
---@return string|nil err
function M.review_carry(review, commit_to, diff, now, opts)
  local mutable, mutable_err = review_mutable(review)
  if not mutable then
    return nil, mutable_err
  end
  if not string_nonempty(commit_to) then
    return nil, "no commit to move to"
  end
  local files = type(diff) == "table" and diff or anchor.diff_parse(diff)
  local base_diff = opts and opts.base_diff
  local base_files = nil
  if base_diff ~= nil then
    base_files = type(base_diff) == "table" and base_diff or anchor.diff_parse(base_diff)
  end
  local result = { carried = {}, outdated = {} }
  local time = time_now(now)
  for _, draft in ipairs(review.drafts) do
    if draft.anchor and not draft.outdated then
      -- The diff starts at the pinned commit, so it says nothing about lines
      -- of another one.
      local pinned = draft.anchor.commit == review.commit
      local carried = pinned and anchor.anchor_carry(files, draft.anchor, commit_to, base_files)
      if carried then
        draft.anchor = carried
        table.insert(result.carried, draft.id)
      else
        draft.outdated = true
        draft.updated = time
        table.insert(result.outdated, draft.id)
      end
    elseif draft.outdated then
      table.insert(result.outdated, draft.id)
    end
  end
  review.commit = commit_to
  review.updated = time
  return result
end

---@class fathom.UnpushedPlacement
---@field id string draft id
---@field kind "carried"|"body"
---@field anchor fathom.Anchor|nil the anchor on the PR head when carried; nil for a reply
---@field reason string|nil why it goes into the review body

---@class fathom.UnpushedPlan
---@field commit string the PR head the review is submitted against
---@field placements fathom.UnpushedPlacement[] one per draft, in draft order
---@field by_id table<string, fathom.UnpushedPlacement>
---@field body_count integer drafts that move to the review body

---Where each draft goes when the review's commit is not on GitHub (submit
---step 0): carried to the PR head with `git diff review_commit pr_head`, or
---into the review body when its lines exist only in the unpushed commits (a
---line added or edited there, a range touched there, or a file only there).
---Does not change the review; the agent prompt and clipboard keep the
---original anchors. With no unpushed commits the diff is empty and every
---draft is carried as is.
---@param review fathom.Review
---@param diff string|fathom.DiffFile[] `git diff review.commit pr_head` text or its parse
---@param pr_head string
---@return fathom.UnpushedPlan|nil
---@return string|nil err
function M.review_unpushed_plan(review, diff, pr_head)
  if type(review) ~= "table" or type(review.drafts) ~= "table" then
    return nil, "no review"
  end
  if not string_nonempty(pr_head) then
    return nil, "no PR head to submit against"
  end
  local files = type(diff) == "table" and diff or anchor.diff_parse(diff)
  ---@type fathom.UnpushedPlan
  local plan = { commit = pr_head, placements = {}, by_id = {}, body_count = 0 }
  for _, draft in ipairs(review.drafts) do
    local placement
    if not draft.anchor then
      placement = { id = draft.id, kind = "carried" }
    else
      local carried, reason = anchor.anchor_carry(files, draft.anchor, pr_head)
      if carried then
        placement = { id = draft.id, kind = "carried", anchor = carried }
      else
        placement = { id = draft.id, kind = "body", reason = reason }
        plan.body_count = plan.body_count + 1
      end
    end
    table.insert(plan.placements, placement)
    plan.by_id[draft.id] = placement
  end
  return plan
end

---Where each draft goes when the review compares against another commit than
---GitHub does (a merged PR, read since one of its commits): old-side lines
---are carried to GitHub's old side with `git diff base_shown base_pr`, or go
---into the review body when the PR's diff does not have them. The other drafts
---go where `unpushed` puts them, else where they are. Does not change the
---review.
---@param review fathom.Review
---@param base_diff string|fathom.DiffFile[] `git diff base_shown base_pr` text or its parse
---@param commit string the commit submitted against
---@param unpushed fathom.UnpushedPlan|nil
---@return fathom.UnpushedPlan
function M.review_base_plan(review, base_diff, commit, unpushed)
  local base_files = type(base_diff) == "table" and base_diff or anchor.diff_parse(base_diff)
  ---@type fathom.UnpushedPlan
  local plan = { commit = commit, placements = {}, by_id = {}, body_count = 0 }
  for _, draft in ipairs(review.drafts) do
    local placement = unpushed and unpushed.by_id[draft.id] or { id = draft.id, kind = "carried", anchor = draft.anchor }
    local placed = placement.anchor
    if placement.kind == "carried" and placed and placed.side == "LEFT" and anchor.anchor_is_line(placed) then
      local carried, reason = anchor.anchor_carry({}, placed, commit, base_files)
      placement = { id = draft.id, kind = carried and "carried" or "body", anchor = carried, reason = reason }
    end
    if placement.kind == "body" then
      plan.body_count = plan.body_count + 1
    end
    table.insert(plan.placements, placement)
    plan.by_id[draft.id] = placement
  end
  return plan
end

-- GitHub's review events, by decision.
M.EVENTS = { comment = "COMMENT", changes = "REQUEST_CHANGES", approve = "APPROVE" }

-- Each decision as a sentence: what a review with no text of its own says,
-- so that a decision alone can always be sent.
M.DECISION_TEXT = {
  comment = "I have reviewed these changes and have no comments.",
  changes = "I am requesting changes.",
  approve = "I approve these changes.",
}

---@class fathom.SubmitThread
---@field key string the draft id
---@field path string
---@field line integer|nil last line; nil for a file-level thread
---@field side "LEFT"|"RIGHT"|nil
---@field start_line integer|nil first line, for a multi-line thread
---@field start_side "LEFT"|"RIGHT"|nil
---@field body string

---@class fathom.SubmitReply
---@field key string the draft id
---@field thread_id string
---@field body string

---@class fathom.SubmitPlan
---@field commit string the commit GitHub gets as commitOID
---@field event "COMMENT"|"REQUEST_CHANGES"|"APPROVE"
---@field body string the review body, with the drafts GitHub cannot place appended
---@field threads fathom.SubmitThread[] line threads, created with the review
---@field files fathom.SubmitThread[] file-level threads (subjectType FILE)
---@field replies fathom.SubmitReply[] replies to existing threads
---@field in_body string[] ids of the drafts appended to the body
---@field body_entries string|nil the text appended to the body for them

---"a.lua:12", "a.lua:~3-5" (~ is the old side), or the path alone.
---@param anchor fathom.Anchor
---@return string
local function anchor_location(anchor)
  if not anchor.line then
    return anchor.path
  end
  local old = anchor.side == "LEFT" and "~" or ""
  if anchor.line_end and anchor.line_end ~= anchor.line then
    return string.format("%s:%s%d-%s%d", anchor.path, old, anchor.line, old, anchor.line_end)
  end
  return string.format("%s:%s%d", anchor.path, old, anchor.line)
end

---A draft's text as GitHub shows it: a note as written, other types behind
---their label, e.g. "**[ISSUE]** text".
---@param draft fathom.Draft
---@return string
local function draft_text(draft)
  local text = vim.trim(draft.body or "")
  if draft.type == "note" then
    return text
  end
  return string.format("**[%s]** %s", draft.type:upper(), text)
end

---A draft appended to the review body: "- **[ISSUE]** `a.lua:4` - text",
---later lines indented under it; "- **[ISSUE]** text" without an anchor.
---@param draft fathom.Draft
---@param anchor fathom.Anchor|nil
---@param commit string|nil named after the location, for lines on another commit
---@return string
local function body_entry(draft, anchor, commit)
  local lines = vim.split(vim.trim(draft.body or ""), "\n", { plain = true })
  local label = string.format("**[%s]** ", draft.type:upper())
  local location = ""
  if anchor then
    location = string.format("`%s`%s - ", anchor_location(anchor), commit and (" at " .. commit:sub(1, 7)) or "")
  end
  local out = { string.format("- %s%s%s", label, location, lines[1] or "") }
  for i = 2, #lines do
    local line = lines[i]:gsub("%s+$", "")
    table.insert(out, line == "" and "" or ("  " .. line))
  end
  return table.concat(out, "\n")
end

---Move a draft into the review body as a note, "- **[ISSUE]** `a.lua:4` -
---text", and drop it from the drafts. An outdated draft's note names the
---commit its lines are on. While a submit is recorded as interrupted only a
---draft GitHub refused may move (`opts.refused`): it was never posted, and
---the body goes out only with the last request.
---@param review fathom.Review
---@param id string
---@param opts { refused: boolean|nil }|nil
---@param now integer|nil
---@return string|nil entry the text added to the body
---@return string|nil err
function M.review_draft_to_body(review, id, opts, now)
  local submission = review.submission
  if submission and submission.state == "done" then
    return nil, "the review was submitted; it is frozen"
  end
  if submission and not (opts and opts.refused) then
    return nil, "the review is being submitted; drafts are frozen"
  end
  local draft, index = M.review_draft_find(review, id)
  if not draft then
    return nil, "no draft " .. tostring(id)
  end
  local stale = draft.outdated or (draft.anchor and draft.anchor.commit ~= review.commit)
  local entry = body_entry(draft, draft.anchor, stale and draft.anchor and draft.anchor.commit or nil)
  local body = vim.trim(review.body or "")
  if body == "" then
    review.body = entry
  else
    local last = body:match("([^\n]*)$") or ""
    review.body = body .. (last:match("^%- ") and "\n" or "\n\n") .. entry
  end
  table.remove(review.drafts, index)
  review.updated = time_now(now)
  return entry
end

---Where every draft goes on GitHub (submit step 1), checked locally against
---the PR's diff at the commit submitted against: a line inside a hunk becomes
---a line thread; a line outside the diff, or a file-level draft, a FILE
---thread on its file; a file outside the diff an entry in the review body as
---`path:line`. With `unpushed` (step 0), drafts are first carried to the PR
---head, and those whose lines exist only in unpushed commits go to the body.
---Replies go to their thread. Does not change the review.
---@param review fathom.Review
---@param pr_diff string|fathom.DiffFile[] `git diff base...commit` for the commit submitted against
---@param unpushed fathom.UnpushedPlan|nil
---@return fathom.SubmitPlan|nil
---@return string|nil err
function M.review_submit_plan(review, pr_diff, unpushed)
  if type(review) ~= "table" or type(review.drafts) ~= "table" then
    return nil, "no review"
  end
  local event = M.EVENTS[review.decision]
  if not event then
    return nil, "decision must be comment, changes or approve"
  end
  local commit = unpushed and unpushed.commit or review.commit
  if not string_nonempty(commit) then
    return nil, "no commit to submit against"
  end
  local files = type(pr_diff) == "table" and pr_diff or anchor.diff_parse(pr_diff)
  ---@type fathom.SubmitPlan
  local plan = { commit = commit, event = event, body = "", threads = {}, files = {}, replies = {}, in_body = {} }
  local entries = {}
  for _, draft in ipairs(review.drafts) do
    local placement = unpushed and unpushed.by_id[draft.id] or nil
    local draft_anchor = placement and placement.anchor or draft.anchor
    if string_nonempty(draft.reply_to) then
      table.insert(plan.replies, { key = draft.id, thread_id = draft.reply_to, body = draft_text(draft) })
    elseif not draft.anchor then
      -- Neither a reply nor anchored: a damaged draft; keep its words.
      table.insert(entries, "- " .. draft_text(draft))
      table.insert(plan.in_body, draft.id)
    elseif placement and placement.kind == "body" then
      table.insert(entries, body_entry(draft, draft.anchor))
      table.insert(plan.in_body, draft.id)
    else
      local kind = anchor.anchor_classify(files, draft_anchor)
      if kind == "line" then
        local first, last = draft_anchor.line, draft_anchor.line_end or draft_anchor.line
        table.insert(plan.threads, {
          key = draft.id,
          path = anchor.path_listed(files, draft_anchor),
          line = last,
          side = draft_anchor.side or "RIGHT",
          start_line = last ~= first and first or nil,
          start_side = last ~= first and (draft_anchor.side or "RIGHT") or nil,
          body = draft_text(draft),
        })
      elseif kind == "file" then
        local text = draft_text(draft)
        if draft_anchor.line then
          -- The line is outside the diff; say which it was.
          text = string.format("`%s` %s", anchor_location(draft_anchor), text)
        end
        table.insert(plan.files, { key = draft.id, path = anchor.path_listed(files, draft_anchor), body = text })
      else
        table.insert(entries, body_entry(draft, draft_anchor))
        table.insert(plan.in_body, draft.id)
      end
    end
  end
  plan.body_entries = table.concat(entries, "\n")
  plan.body = M.review_submit_body(review, plan)
  return plan
end

---The body GitHub gets: the review's own and the entries of the drafts it
---cannot place. With neither, the decision's sentence where GitHub refuses an
---empty body: a request for changes, or a comment with nothing in it.
---@param review fathom.Review
---@param plan fathom.SubmitPlan its body is not read
---@return string
function M.review_submit_body(review, plan)
  local parts = vim.tbl_filter(function(part)
    return part ~= ""
  end, { vim.trim(review.body or ""), plan.body_entries or "" })
  if #parts > 0 then
    return table.concat(parts, "\n\n")
  end
  local has_comments = #plan.threads + #plan.files + #plan.replies > 0
  if review.decision == "changes" or (review.decision == "comment" and not has_comments) then
    return M.DECISION_TEXT[review.decision]
  end
  return ""
end

---Can the review be submitted? Not while a draft is outdated, a draft is
---anchored off the pinned commit, or a submission is already recorded.
---@param review fathom.Review
---@return boolean|nil ok
---@return string|nil err
function M.review_submittable(review)
  if review.submission then
    return nil, "already " .. review.submission.state
  end
  local outdated = {}
  for _, draft in ipairs(review.drafts) do
    if draft.outdated or (draft.anchor and draft.anchor.commit ~= review.commit) then
      table.insert(outdated, draft.id)
    end
  end
  if #outdated > 0 then
    return nil, "fix or drop outdated drafts first: " .. table.concat(outdated, ", ")
  end
  return true
end

---Record that a submit is starting. Save the review after this and before
---the first request.
---@param review fathom.Review
---@param now integer|nil
---@return fathom.Submission|nil
---@return string|nil err
function M.review_submission_begin(review, now)
  local ok, err = M.review_submittable(review)
  if not ok then
    return nil, err
  end
  review.submission = { state = "submitting", commit = review.commit, at = time_now(now) }
  return review.submission
end

---Remember the GitHub review id once the review exists, so a retry looks for
---it instead of creating another.
---@param review fathom.Review
---@param review_id string
---@return boolean|nil ok
---@return string|nil err
function M.review_submission_review_id_set(review, review_id)
  if not review.submission or review.submission.state ~= "submitting" then
    return nil, "no submit in progress"
  end
  if not string_nonempty(review_id) then
    return nil, "review id must be a non-empty string"
  end
  review.submission.review_id = review_id
  return true
end

---Remember that the request creating the review is about to be sent. Save
---the review after this and before that request: only a submit marked here
---may take over a pending review whose id it never recorded.
---@param review fathom.Review
---@return boolean|nil ok
---@return string|nil err
function M.review_submission_create_sent_set(review)
  if not review.submission or review.submission.state ~= "submitting" then
    return nil, "no submit in progress"
  end
  review.submission.create_sent = true
  return true
end

---@param review fathom.Review
---@param review_id string|nil
---@param now integer|nil
---@return boolean|nil ok
---@return string|nil err
function M.review_submission_finish(review, review_id, now)
  if not review.submission or review.submission.state ~= "submitting" then
    return nil, "no submit in progress"
  end
  if review_id ~= nil and not string_nonempty(review_id) then
    return nil, "review id must be a non-empty string"
  end
  review.submission.state = "done"
  review.submission.review_id = review_id or review.submission.review_id
  review.submission.at = time_now(now)
  return true
end

---Forget an interrupted submit, after checking GitHub found no review from
---it. Drafts become editable again. A finished submit cannot be cleared.
---@param review fathom.Review
---@return boolean|nil ok
---@return string|nil err
function M.review_submission_clear(review)
  if not review.submission then
    return true
  end
  if review.submission.state == "done" then
    return nil, "the review was submitted; archive it instead"
  end
  review.submission = nil
  return true
end

---Is this table shaped like a review? Used on load so a damaged file is
---reported, not half-used.
---@param data any
---@return boolean|nil ok
---@return string|nil err
function M.review_validate(data)
  if type(data) ~= "table" then
    return nil, "review must be a table"
  end
  if data.kind ~= "pr" and data.kind ~= "local" then
    return nil, "review kind must be pr or local"
  end
  if not storage.repo_slug(data.repo) then
    return nil, "review repo must look like owner/name"
  end
  if data.kind == "pr" and not integer_positive(data.pr) then
    return nil, "pr review needs a pr number"
  end
  if data.kind == "local" and not string_nonempty(data.branch) then
    return nil, "local review needs a branch"
  end
  if not string_nonempty(data.commit) then
    return nil, "review needs a commit"
  end
  if type(data.body) ~= "string" then
    return nil, "review body must be a string"
  end
  if not M.DECISIONS[data.decision] then
    return nil, "review decision is invalid"
  end
  if type(data.drafts) ~= "table" then
    return nil, "review drafts must be a list"
  end
  if not integer_positive(data.draft_id_next) then
    return nil, "review draft_id_next must be a positive integer"
  end
  local ids = {}
  for index, draft in ipairs(data.drafts) do
    if type(draft) ~= "table" or not string_nonempty(draft.id) then
      return nil, string.format("draft %d has no id", index)
    end
    if ids[draft.id] then
      return nil, "duplicate draft id " .. draft.id
    end
    ids[draft.id] = true
    if not M.DRAFT_TYPES[draft.type] then
      return nil, string.format("draft %s has an unknown type", draft.id)
    end
    if type(draft.body) ~= "string" then
      return nil, string.format("draft %s has no body", draft.id)
    end
    if draft.anchor == nil and draft.reply_to == nil then
      return nil, string.format("draft %s has no anchor", draft.id)
    end
    if draft.anchor ~= nil then
      local ok, err = M.anchor_validate(draft.anchor)
      if not ok then
        return nil, string.format("draft %s: %s", draft.id, err)
      end
    end
  end
  if data.submission ~= nil then
    local submission = data.submission
    if type(submission) ~= "table" or (submission.state ~= "submitting" and submission.state ~= "done") then
      return nil, "review submission is invalid"
    end
  end
  return true
end

---@param review fathom.Review
---@return string|nil
---@return string|nil err
function M.review_path(review)
  if review.kind == "pr" then
    return storage.review_pr_path(review.repo, review.pr)
  end
  return storage.review_local_path(review.repo, review.branch)
end

---@param path string
---@return fathom.Review|nil
---@return string|nil err
local function review_read(path)
  local data, err = storage.json_read(path, M.VERSION)
  if not data then
    return nil, err
  end
  local ok, invalid = M.review_validate(data)
  if not ok then
    return nil, string.format("%s: %s", path, invalid)
  end
  data.version = nil
  -- An older fathom could leave this behind the ids in use.
  data.draft_id_next = merge.draft_id_next(data.drafts, data.draft_id_next)
  return data
end

-- Each review table as it was last read from or written to its live file:
-- what review_save compares both the table and the file with.
---@type table<fathom.Review, fathom.Review>
local base_by_review = setmetatable({}, { __mode = "k" })

---@param path string
---@return fathom.Review|nil
---@return string|nil err
local function review_live_read(path)
  local review, err = review_read(path)
  if review then
    base_by_review[review] = vim.deepcopy(review)
  end
  return review, err
end

---Write a review over its live file. The caller holds the file's lock and has
---merged what the file held.
---@param path string
---@param review fathom.Review
---@param revision_disk integer|nil
---@return boolean|nil ok
---@return string|nil err
local function review_live_write(path, review, revision_disk)
  local uid, revision = review.uid, review.revision
  review.uid = uid or vim.fn.sha256(table.concat({ path, vim.uv.os_getpid(), vim.uv.hrtime() }, " ")):sub(1, 16)
  review.revision = math.max(revision or 0, revision_disk or 0) + 1
  local ok, err = storage.json_write(path, review, M.VERSION)
  if not ok then
    review.uid, review.revision = uid, revision
    return nil, err
  end
  base_by_review[review] = vim.deepcopy(review)
  return true
end

---What a review that was never read from disk or saved started as.
---@param review fathom.Review
---@return fathom.Review
local function review_base_new(review)
  local base = vim.deepcopy(review)
  base.body, base.decision, base.drafts, base.submission = "", "comment", {}, nil
  return base
end

---@param review fathom.Review
---@param other fathom.Review
---@return boolean the same review, not a later one of the same PR or branch
local function review_is_same(review, other)
  if review.uid and other.uid then
    return review.uid == other.uid
  end
  return review.created == other.created
end

local GONE = "this review was archived in another Neovim; :Fathom restore brings it back"

---Bring what another Neovim saved into `review`, in place. The caller holds
---the lock of its live file and writes the result.
---@param path string
---@param review fathom.Review
---@return { changed: boolean, revision: integer|nil, disk: fathom.Review|nil }|nil
---@return string|nil err `review` is untouched then
local function review_disk_merge(path, review)
  local disk, err = review_read(path)
  if err then
    return nil, err
  end
  local base = base_by_review[review]
  if not disk then
    if base or review.revision then
      return nil, GONE
    end
    return { changed = false }
  end
  if not base and review.revision then
    -- A copy of a review that was read: good while the file is still that one.
    if review.uid ~= disk.uid or review.revision ~= disk.revision then
      return nil, "the review changed on disk since it was read"
    end
    base = disk
  end
  if base and not review_is_same(base, disk) then
    return nil, GONE
  end
  if base and vim.deep_equal(base, disk) then
    return { changed = false, revision = disk.revision, disk = disk }
  end
  base = base or review_base_new(review)
  for _, draft in ipairs(merge.drafts_overwritten(base, review, disk)) do
    local archived, archive_err = M.review_draft_archive(disk, draft)
    if not archived then
      return nil, archive_err
    end
  end
  local merged, merge_err = merge.review_merge(base, review, disk)
  if not merged then
    return nil, merge_err
  end
  -- The disk's changes are in, so what differs from it now is ours: a write
  -- that fails can be tried again.
  base_by_review[review] = disk
  return { changed = merged.changed, revision = disk.revision, disk = disk }
end

---Load a PR's review. nil, nil when there is none; nil and an error when the
---file cannot be read (it is left as it is).
---@param repo string
---@param pr_number integer
---@return fathom.Review|nil
---@return string|nil err
function M.review_load_pr(repo, pr_number)
  local path, err = storage.review_pr_path(repo, pr_number)
  if not path then
    return nil, err
  end
  return review_live_read(path)
end

---@param repo string
---@param branch string
---@return fathom.Review|nil
---@return string|nil err
function M.review_load_local(repo, branch)
  local path, err = storage.review_local_path(repo, branch)
  if not path then
    return nil, err
  end
  return review_live_read(path)
end

---Save a review. When another Neovim saved it since `review` was read, its
---changes are merged into `review` first, in place (core/merge): its new
---drafts join, drafts it deleted go unless they were edited here, and a new
---draft here whose id it used gets another. Refused, with nothing written,
---when it archived the review or recorded a submit that rules this out.
---Recording the start of a submit (review_submission_begin) needs a review
---that is as it was: when the merge changed it, the merge is saved without
---the submission, and that is an error too.
---@param review fathom.Review
---@return boolean|nil ok
---@return string|nil err
---@return boolean merged `review` changed: draw it again. Can be true with an error
function M.review_save(review)
  local ok, invalid = M.review_validate(review)
  if not ok then
    return nil, invalid, false
  end
  local path, path_err = M.review_path(review)
  if not path then
    return nil, path_err, false
  end
  local merged = false
  local saved, err = storage.lock_with(path, function()
    local base = base_by_review[review]
    local begins = review.submission ~= nil and not (base and base.submission)
    local disk, disk_err = review_disk_merge(path, review)
    if not disk then
      return nil, disk_err
    end
    merged = disk.changed
    local begin_refused = begins and merged
    if begin_refused then
      review.submission = nil
    end
    local written, write_err = review_live_write(path, review, disk.revision)
    if not written then
      return nil, write_err
    end
    if begin_refused then
      return nil, "the review changed in another Neovim; look it over, then send again"
    end
    return true
  end)
  return saved, err, merged
end

---Write a review file under archive/, as "<stem>-<stamp>.json", with a counter
---when one was written in the same second.
---@param stem string
---@param review table
---@param now integer|nil
---@return string|nil path
---@return string|nil err
local function archive_write(stem, review, now)
  local dir = storage.archive_dir(review.repo)
  local stamp = os.date("%Y%m%d-%H%M%S", time_now(now))
  -- Locked, so no other Neovim takes the free name in between.
  return storage.lock_with(dir, function()
    local target = string.format("%s/%s-%s.json", dir, stem, stamp)
    local suffix = 1
    while storage.file_exists(target) do
      target = string.format("%s/%s-%s-%d.json", dir, stem, stamp, suffix)
      suffix = suffix + 1
    end
    local written, write_err = storage.json_write(target, review, M.VERSION)
    if not written then
      return nil, write_err
    end
    return target
  end)
end

---Move a review into the archive (x on the finish screen, or after a
---submit): written under archive/ with a timestamp, then the live file is
---removed. Drafts another Neovim added since `review` was read go along.
---Refused when another Neovim archived it already or is submitting it.
---@param review fathom.Review
---@param now integer|nil
---@return string|nil archived path
---@return string|nil err
---@return boolean merged another Neovim's changes went along, and are in `review`
function M.review_archive(review, now)
  local ok, invalid = M.review_validate(review)
  if not ok then
    return nil, invalid, false
  end
  local live_path, path_err = M.review_path(review)
  if not live_path then
    return nil, path_err, false
  end
  local merged = false
  local archived, err = storage.lock_with(live_path, function()
    local submission_before = review.submission
    local disk, disk_err = review_disk_merge(live_path, review)
    if not disk then
      return nil, disk_err
    end
    merged = disk.changed
    if merged and not submission_before and review.submission and review.submission.state == "submitting" then
      return nil, "another Neovim is submitting this review"
    end
    local target, write_err = archive_write(vim.fn.fnamemodify(live_path, ":t:r"), review, now)
    if not target then
      return nil, write_err
    end
    local deleted, delete_err = storage.file_delete(live_path)
    if not deleted then
      return nil, delete_err
    end
    -- Saving this table again would bring the review back.
    base_by_review[review] = base_by_review[review] or vim.deepcopy(review)
    return target
  end)
  return archived, err, merged
end

---Put one draft deleted from a review (D on the finish screen) in the
---archive, so :Fathom restore can bring it back: a review file under
---archive/, "<stem>-draft-<stamp>.json", that holds only this draft and is
---marked `archived_draft`. The copy drops any link to the comment store.
---@param review fathom.Review the review the draft is deleted from
---@param draft fathom.Draft
---@param now integer|nil
---@return string|nil archived path
---@return string|nil err
function M.review_draft_archive(review, draft, now)
  if type(review) ~= "table" then
    return nil, "no review"
  end
  if type(draft) ~= "table" then
    return nil, "no draft"
  end
  local copy = vim.deepcopy(draft)
  copy.source, copy.store_id = nil, nil
  local time = time_now(now)
  local archived = {
    kind = review.kind,
    repo = review.repo,
    pr = review.pr,
    branch = review.branch,
    commit = review.commit,
    base = review.base,
    old_commit = review.old_commit,
    head = review.head,
    body = "",
    decision = "comment",
    drafts = { copy },
    draft_id_next = 1,
    created = time,
    updated = time,
    archived_draft = true,
  }
  local ok, invalid = M.review_validate(archived)
  if not ok then
    return nil, invalid
  end
  local live_path, path_err = M.review_path(archived)
  if not live_path then
    return nil, path_err
  end
  return archive_write(vim.fn.fnamemodify(live_path, ":t:r") .. "-draft", archived, time)
end

---Read an archived review file (whole, or one deleted draft when
---`archived_draft` is set) without restoring it.
---@param archived_path string
---@return (fathom.Review|{ archived_draft: boolean|nil })|nil
---@return string|nil err
function M.review_archive_read(archived_path)
  local archived, err = review_read(archived_path)
  if not archived then
    return nil, err or ("no archived review at " .. tostring(archived_path))
  end
  return archived
end

---Archived review files for a repo, newest first.
---@param repo string
---@return string[]
function M.review_archive_list(repo)
  local dir = storage.archive_dir(repo)
  if not dir then
    return {}
  end
  local paths = vim.fn.glob(dir .. "/*.json", false, true)
  local function sort_key(path)
    local name = vim.fs.basename(path)
    local stamp, suffix = name:match("%-(%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d)%-?(%d*)%.json$")
    return (stamp or "") .. string.format("%06d", tonumber(suffix) or 0) .. name
  end
  table.sort(paths, function(a, b)
    return sort_key(a) > sort_key(b)
  end)
  return paths
end

---Add a draft that was deleted back to a review, under a new id (the old one
---may be taken), marked updated now, and outdated when its lines are on
---another commit than the review's. Refused while the drafts are frozen.
---@param review fathom.Review
---@param draft fathom.Draft
---@param now integer|nil
---@return fathom.Draft|nil the draft as added
---@return string|nil err
function M.review_draft_restore(review, draft, now)
  local mutable, mutable_err = review_mutable(review)
  if not mutable then
    return nil, mutable_err
  end
  if type(draft) ~= "table" or not M.DRAFT_TYPES[draft.type] or type(draft.body) ~= "string" then
    return nil, "not a draft"
  end
  if draft.anchor == nil and not string_nonempty(draft.reply_to) then
    return nil, "the draft has no anchor"
  end
  if draft.anchor ~= nil then
    local ok, err = M.anchor_validate(draft.anchor)
    if not ok then
      return nil, err
    end
  end
  local copy = vim.deepcopy(draft)
  copy.source, copy.store_id = nil, nil
  copy.id = "d" .. review.draft_id_next
  if copy.anchor and copy.anchor.commit ~= review.commit then
    copy.outdated = true
  end
  local time = time_now(now)
  copy.updated = time
  review.draft_id_next = review.draft_id_next + 1
  table.insert(review.drafts, copy)
  review.updated = time
  return copy
end

---Bring an archived review back as the live one (:Fathom restore). Refused
---when a live review already exists for the same PR or branch, so restoring
---never overwrites drafts. The submission record comes back with it (rule 5):
---a submitted review stays frozen and cannot be sent again, and an
---interrupted one is still checked against GitHub before it is resent.
---A deleted draft (`archived_draft`) instead joins the live review, keeping
---its body and decision, or starts a new one when there is none; it is
---refused while the live review's drafts are frozen. A draft anchored to
---a commit the review has moved past comes back outdated.
---@param archived_path string
---@param now integer|nil
---@return fathom.Review|nil the live review
---@return string|nil err
function M.review_restore(archived_path, now)
  local review, err = review_read(archived_path)
  if not review then
    return nil, err or ("no archived review at " .. tostring(archived_path))
  end
  local live_path, path_err = M.review_path(review)
  if not live_path then
    return nil, path_err
  end
  return storage.lock_with(live_path, function()
    local live, live_err = review_live_read(live_path)
    if live_err then
      return nil, live_err
    end
    if review.archived_draft then
      local archived = review
      local joined, new_err = live, nil
      if not joined then
        joined, new_err = M.review_new(archived, now)
      end
      if not joined then
        return nil, new_err
      end
      for _, draft in ipairs(archived.drafts) do
        local restored, restore_err = M.review_draft_restore(joined, draft, now)
        if not restored then
          return nil, restore_err
        end
        -- Old-side lines count from the base, which may have moved since.
        local base_moved = archived.base ~= joined.base or archived.old_commit ~= joined.old_commit
        if base_moved and draft.anchor and draft.anchor.side == "LEFT" then
          restored.outdated = true
        end
      end
      review = joined
    elseif live then
      return nil, "a review is already open for this; finish or archive it first"
    end
    local written, write_err = review_live_write(live_path, review, live and live.revision)
    if not written then
      return nil, write_err
    end
    storage.file_delete(archived_path)
    return review
  end)
end

return M
