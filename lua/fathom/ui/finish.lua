-- The finish screen (:wq in a review): one box of two windows, a pinned
-- header and a list. The header says what is reviewed, the decision, where
-- it goes, and the send line that turns into the status while sending. The
-- list is a normal editable buffer: the review body, then each draft's text
-- under a heading (ui/finish_list.lua). Vim's keys keep their meaning there,
-- so every action of the screen is behind <leader>.
--
-- The state functions (state_*) are plain data in, data out, and tested
-- directly; the rest draws them and runs the destinations. Nothing here
-- waits on the network: GitHub reports through a callback.
local M = {}

local frame = require("fathom.ui.frame")
local finish_list = require("fathom.ui.finish_list")
local agent = require("fathom.agent")
local git = require("fathom.git")
local github = require("fathom.github")
local core_review = require("fathom.core.review")

M.WIDTH = 96
M.LIST_HEIGHT_MIN = 8
M.CLOSE_DELAY_MS = 600
M.SNIPPET_LINES_MAX = 20
M.ISSUE_TITLE_MAX = 120

local PAD = 2
local PATH_WIDTH_MAX = 60
local GAP = 4 -- between choices in the header
local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local BODY_MARK = "unpushed → body"

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "fathom.nvim" })
end

-- Model -------------------------------------------------------------------------

---@class fathom.FinishDecision
---@field id "comment"|"changes"|"approve"
---@field key string
---@field label string
---@field pill string
---@field verb string
---@field done string

---@type fathom.FinishDecision[]
M.DECISIONS = {
  { id = "comment", key = "c", label = "Comment", pill = "FathomPillComment", verb = "comment on GitHub", done = "commented on GitHub" },
  { id = "changes", key = "r", label = "Request Changes", pill = "FathomPillChanges", verb = "request changes on GitHub", done = "requested changes on GitHub" },
  { id = "approve", key = "a", label = "Approve", pill = "FathomPillApprove", verb = "approve on GitHub", done = "approved on GitHub" },
}

---@class fathom.FinishDestination
---@field id "prompt"|"github"|"clipboard"
---@field key string
---@field label string

---@type fathom.FinishDestination[]
M.DESTINATIONS = {
  { id = "prompt", key = "p", label = "Agent prompt" },
  { id = "github", key = "g", label = "GitHub" },
  { id = "clipboard", key = "y", label = "Clipboard" },
}

---@class fathom.FinishSending
---@field id "prompt"|"github"|"clipboard"
---@field status "busy"|"ok"|"error"
---@field error string|nil

---@class fathom.FinishState
---@field review fathom.Review body, decision and drafts
---@field has_prompt boolean :Fathom was called from a buffer detected as an agent's prompt
---@field has_github boolean a PR review: GitHub is offered (a local review hides it)
---@field agent string|nil the detected agent; nil when unknown
---@field send table<string, boolean> destinations switched on
---@field cursor integer what the cursor is in: 0 is the review body; 1.. the drafts
---@field empty table<string, boolean> drafts whose text is deleted in the list, by id; the review keeps their last text
---@field taken table<string, { draft: fathom.Draft, archived: string|nil, moved: boolean|nil }> drafts taken out here, by id, for undo; `moved` when their text is in the body
---@field text_before table<string, string> each draft's text when insert mode was entered: what an emptied one keeps
---@field unpushed_late fathom.FinishUnpushed|false|nil what the unpushed check found while sending
---@field sending fathom.FinishSending[]|nil while sending, and after a success
---@field failed { verbs: string[], errors: string[] }|nil after a failed send
---@field prompt_written boolean the export is in the prompt; quit after the round
---@field github_auto boolean|nil GitHub is on because the decision is to approve, not by its key
---@field github_done boolean|nil the review is on GitHub: an approval goes on to the merge question
---@field own_pr boolean|nil the PR is yours; GitHub takes no approval of it, so it gets a comment that says so
---@field unpushed fathom.FinishUnpushed|nil the review's commit has commits the PR head on GitHub does not
---@field refused table<string, string>|nil drafts GitHub refused on the last try, by id, with its reason
---@field issues table<string, fathom.FinishIssueStatus> drafts being made into an issue, or that failed to, by id
---@field issued fathom.FinishIssued[] drafts that became issues; no longer in the review
---@field threads table<string, table> the PR's review threads from the cache, by id, for what a reply answers

---@class fathom.FinishIssueStatus
---@field status "posting"|"failed"
---@field error string|nil

---@class fathom.FinishIssued
---@field draft fathom.Draft the draft as it was
---@field number integer
---@field url string

---@class fathom.FinishUnpushed
---@field count integer commits on the review's commit that the PR head does not have
---@field plan fathom.UnpushedPlan where each draft goes when submitted against the PR head

---@param id string
---@return fathom.FinishDecision
local function decision_of(id)
  for _, decision in ipairs(M.DECISIONS) do
    if decision.id == id then
      return decision
    end
  end
  return M.DECISIONS[1]
end

---An approval goes to GitHub: choosing it turns GitHub on where it was off,
---and choosing something else turns it off again, unless its key was used.
---@param state fathom.FinishState
local function state_github_follow(state)
  local submission = state.review.submission
  local submitted = type(submission) == "table" and submission.state == "done"
  if state.review.decision == "approve" then
    if state.has_github and not state.send.github and not submitted then
      state.send.github, state.github_auto = true, true
    end
  elseif state.github_auto then
    state.send.github, state.github_auto = false, nil
  end
end

---A PR review sends to GitHub by default, unless opened from an agent's
---prompt; a local review, which has no GitHub, copies to the clipboard then.
---@param opts { review: fathom.Review, has_prompt: boolean|nil, has_github: boolean|nil, agent: string|nil, threads: table[]|nil, own_pr: boolean|nil }
---@return fathom.FinishState
function M.state_new(opts)
  local has_prompt = opts.has_prompt == true
  local has_github = opts.has_github ~= false
  local threads = {}
  for _, thread in ipairs(type(opts.threads) == "table" and opts.threads or {}) do
    if type(thread) == "table" and type(thread.id) == "string" then
      threads[thread.id] = thread
    end
  end
  local state = {
    review = opts.review,
    has_prompt = has_prompt,
    has_github = has_github,
    agent = opts.agent,
    send = { prompt = has_prompt, github = has_github and not has_prompt, clipboard = not has_github and not has_prompt },
    cursor = 0,
    empty = {},
    taken = {},
    text_before = {},
    sending = nil,
    failed = nil,
    prompt_written = false,
    issues = {},
    issued = {},
    threads = threads,
    own_pr = opts.own_pr == true,
  }
  state_github_follow(state)
  return state
end

---What a reply answers: the thread's first author and where it is, from the
---cache. nil for a draft that is not a reply; fields nil when the thread is
---not in the cache.
---@param state fathom.FinishState
---@param draft fathom.Draft
---@return { author: string|nil, location: string|nil }|nil
function M.state_reply_target(state, draft)
  if type(draft.reply_to) ~= "string" or draft.reply_to == "" or draft.anchor then
    return nil
  end
  local thread = state.threads and state.threads[draft.reply_to] or nil
  if not thread then
    return {}
  end
  local first = type(thread.comments) == "table" and thread.comments[1] or nil
  local author = first and type(first.author) == "string" and first.author ~= "" and first.author or nil
  local location = nil
  if type(thread.path) == "string" and thread.path ~= "" then
    local line = thread.line or thread.original_line
    local old = thread.side == "LEFT" and "~" or ""
    location = type(line) == "number" and string.format("%s:%s%d", thread.path, old, line) or thread.path
  end
  return { author = author, location = location }
end

---Is a destination offered: the agent prompt only when detected, GitHub
---only in a PR review.
---@param state fathom.FinishState
---@param id string
---@return boolean
function M.state_offers(state, id)
  if id == "prompt" then
    return state.has_prompt
  end
  if id == "github" then
    return state.has_github ~= false
  end
  return true
end

---Destinations that are on, in header order.
---@param state fathom.FinishState
---@return fathom.FinishDestination[]
function M.state_destinations(state)
  local out = {}
  for _, destination in ipairs(M.DESTINATIONS) do
    if state.send[destination.id] and M.state_offers(state, destination.id) then
      table.insert(out, destination)
    end
  end
  return out
end

---Is this an approval of your own PR? GitHub refuses those, so it is sent as
---a comment.
---@param state fathom.FinishState
---@return boolean
function M.state_approves_own(state)
  return state.own_pr == true and state.review.decision == "approve"
end

---What a destination does, or did when `done`.
---@param state fathom.FinishState
---@param id "prompt"|"github"|"clipboard"
---@param done boolean|nil
---@return string
function M.state_verb(state, id, done)
  if id == "github" then
    local decision = decision_of(state.review.decision)
    local verb = done and decision.done or decision.verb
    if M.state_approves_own(state) then
      verb = done and "commented your approval on GitHub" or "comment your approval on GitHub"
    end
    if state.unpushed then
      return verb .. " at " .. state.unpushed.plan.commit:sub(1, 7)
    end
    return verb
  end
  if id == "prompt" then
    local name = state.agent or "the agent"
    return (done and "sent to " or "send to ") .. name
  end
  return done and "copied" or "copy to the clipboard"
end

---"a", "a and b", "a, b and c", capitalized.
---@param parts string[]
---@return string
function M.sentence(parts)
  if #parts == 0 then
    return ""
  end
  local text = parts[1]
  if #parts > 1 then
    text = table.concat(parts, ", ", 1, #parts - 1) .. " and " .. parts[#parts]
  end
  return text:sub(1, 1):upper() .. text:sub(2)
end

---@param state fathom.FinishState
---@return boolean
local function state_has_content(state)
  return vim.trim(state.review.body or "") ~= "" or #state.review.drafts > 0
end

---Is the draft outdated: marked so when the review moved forward, or
---anchored to a commit other than the review's?
---@param review fathom.Review
---@param draft fathom.Draft
---@return boolean
function M.draft_outdated(review, draft)
  if draft.outdated then
    return true
  end
  return draft.anchor ~= nil and draft.anchor.commit ~= review.commit
end

---How many drafts are outdated. They block GitHub until fixed (moved to a
---line, into the body, or deleted); the agent prompt and the clipboard take
---them marked.
---@param state fathom.FinishState
---@return integer
function M.state_outdated_count(state)
  local count = 0
  for _, draft in ipairs(state.review.drafts) do
    if M.draft_outdated(state.review, draft) then
      count = count + 1
    end
  end
  return count
end

local NO_TEXT = "A comment has no text: write it, or dd its heading"
local ISSUE_POSTING = "an issue is being created from it"

---Is an issue being made from the draft right now?
---@param state fathom.FinishState
---@param id string
---@return boolean
local function draft_posting(state, id)
  local issue = state.issues[id]
  return issue ~= nil and issue.status == "posting"
end

---Why <leader>Enter cannot send now; nil when it can.
---@param state fathom.FinishState
---@return string|nil
function M.state_blocker(state)
  local destinations = M.state_destinations(state)
  if #destinations == 0 then
    local keys = {}
    for _, destination in ipairs(M.DESTINATIONS) do
      if M.state_offers(state, destination.id) then
        table.insert(keys, "<leader>" .. destination.key)
      end
    end
    local list = #keys == 1 and keys[1] or (table.concat(keys, ", ", 1, #keys - 1) .. " or " .. keys[#keys])
    return "Destination(s): " .. list
  end
  if M.state_issue_busy(state) then
    return "Creating an issue; wait for GitHub to answer"
  end
  if next(state.empty) then
    return NO_TEXT
  end
  local outdated = M.state_outdated_count(state)
  if state.send.github and outdated > 0 then
    return string.format(
      "%d outdated draft%s GitHub: <leader>m moves to a line, <leader>b to the body, dd deletes",
      outdated,
      outdated == 1 and " blocks" or "s block"
    )
  end
  return nil
end

---The sentence that stands in for a review with no text and no comments, as
---the send line quotes it; nil when none is sent. GitHub takes an approval
---without one.
---@param state fathom.FinishState
---@return string|nil
local function state_stand_in(state)
  if state_has_content(state) then
    return nil
  end
  local decision = decision_of(state.review.decision).id
  for _, destination in ipairs(M.state_destinations(state)) do
    if destination.id ~= "github" or decision ~= "approve" or state.own_pr then
      return core_review.DECISION_TEXT[decision]
    end
  end
  return nil
end

---What Enter will do, as one sentence.
---@param state fathom.FinishState
---@return string
function M.state_sentence(state)
  local parts = {}
  for _, destination in ipairs(M.state_destinations(state)) do
    table.insert(parts, M.state_verb(state, destination.id, false))
  end
  local sentence = M.sentence(parts)
  if state.send.github and M.state_submit_interrupted(state) then
    sentence = sentence .. " (resumes the interrupted submit)"
  end
  if state.send.github and state.review.decision == "approve" then
    sentence = sentence .. ", then ask about merging"
  end
  local stand_in = state_stand_in(state)
  if stand_in then
    sentence = sentence .. ': "' .. stand_in .. '"'
  end
  local moved = M.state_body_count(state)
  if moved == 0 then
    return sentence
  end
  return sentence .. string.format(" (%d draft%s to the body)", moved, moved == 1 and " moves" or "s move")
end

---Record what the unpushed-commit check found; nil or a count of 0 clears it.
---Kept for after the send while sending, so a send's statuses keep the words
---they started with.
---@param state fathom.FinishState
---@param unpushed fathom.FinishUnpushed|nil
---@return boolean changed
function M.state_unpushed_set(state, unpushed)
  if state.sending then
    state.unpushed_late = unpushed or false
    return false
  end
  if type(unpushed) ~= "table" or type(unpushed.count) ~= "number" or unpushed.count < 1 or type(unpushed.plan) ~= "table" then
    unpushed = nil
  end
  state.unpushed = unpushed
  return true
end

---Does the draft go into the review body on GitHub because its lines exist
---only in unpushed commits? Only while GitHub is a destination.
---@param state fathom.FinishState
---@param draft fathom.Draft
---@return boolean
function M.state_draft_to_body(state, draft)
  if not state.unpushed or not state.send.github then
    return false
  end
  local placement = state.unpushed.plan.by_id[draft.id]
  return placement ~= nil and placement.kind == "body"
end

---How many drafts move to the review body on GitHub; 0 when GitHub is off.
---@param state fathom.FinishState
---@return integer
function M.state_body_count(state)
  local count = 0
  for _, draft in ipairs(state.review.drafts) do
    if M.state_draft_to_body(state, draft) then
      count = count + 1
    end
  end
  return count
end

---Where each draft goes on GitHub, given the PR's diff at the commit
---submitted against: with unpushed commits, drafts are carried to the PR
---head first and those only in the unpushed commits go to the body. The
---agent prompt and the clipboard get state.review as is.
---@param state fathom.FinishState
---@param pr_diff string|fathom.DiffFile[] `git diff base...commit`
---@param base_diff string|fathom.DiffFile[]|nil `git diff base_shown base_pr`, when the review compares against another commit than GitHub
---@return fathom.SubmitPlan|nil
---@return string|nil err
function M.state_submit_plan(state, pr_diff, base_diff)
  local placements = state.unpushed and state.unpushed.plan or nil
  if base_diff then
    local commit = placements and placements.commit or state.review.commit
    placements = core_review.review_base_plan(state.review, base_diff, commit, placements)
  end
  return core_review.review_submit_plan(state.review, pr_diff, placements)
end

---The plan recorded when the interrupted submit began, to resume with, so
---nothing is placed anew and posted twice. Only the body and the decision are
---the current ones, and a draft that left the review since (GitHub refused it
---and it moved to the body) is left out. nil when no plan is recorded (a
---record from an earlier version) or it does not have every draft.
---@param state fathom.FinishState
---@return fathom.SubmitPlan|nil
function M.state_submit_resumed(state)
  local review = state.review
  local saved = M.state_submit_interrupted(state) and review.submission.plan or nil
  if type(saved) ~= "table" or type(saved.commit) ~= "string" or type(saved.body_entries) ~= "string" then
    return nil
  end
  local plan = { commit = saved.commit, event = core_review.EVENTS[review.decision], in_body = saved.in_body, body_entries = saved.body_entries }
  if type(saved.in_body) ~= "table" then
    return nil
  end
  local planned = {}
  for _, id in ipairs(saved.in_body) do
    planned[id] = true
  end
  for _, group in ipairs({ "threads", "files", "replies" }) do
    if type(saved[group]) ~= "table" then
      return nil
    end
    plan[group] = vim.tbl_filter(function(item)
      planned[item.key] = true
      return core_review.review_draft_find(review, item.key) ~= nil
    end, saved[group])
  end
  for _, draft in ipairs(review.drafts) do
    if not planned[draft.id] then
      return nil
    end
  end
  plan.body = core_review.review_submit_body(review, plan)
  return plan
end

---Is an earlier submit to GitHub recorded as interrupted? Enter resumes it.
---@param state fathom.FinishState
---@return boolean
function M.state_submit_interrupted(state)
  local submission = state.review.submission
  return type(submission) == "table" and submission.state == "submitting"
end

---@param state fathom.FinishState
---@param id string
---@return boolean changed
function M.state_toggle(state, id)
  if state.sending then
    return false
  end
  if state.send[id] == nil or not M.state_offers(state, id) then
    return false
  end
  state.send[id] = not state.send[id]
  if id == "github" then
    state.github_auto = nil
  end
  state.failed = nil
  return true
end

---@param state fathom.FinishState
---@param id string
---@return boolean changed
function M.state_decide(state, id)
  if state.sending then
    return false
  end
  if core_review.review_decision_set(state.review, id) ~= true then
    return false
  end
  state_github_follow(state)
  return true
end

---Make a submit plan one GitHub takes: an approval of your own PR becomes a
---comment that says you approve.
---@param state fathom.FinishState
---@param plan fathom.SubmitPlan
function M.state_plan_own(state, plan)
  if not M.state_approves_own(state) then
    return
  end
  plan.event = core_review.EVENTS.comment
  plan.body = core_review.DECISION_TEXT.approve .. (plan.body ~= "" and "\n\n" .. plan.body or "")
end

---Start a send: every destination that is on becomes busy.
---@param state fathom.FinishState
---@return fathom.FinishSending[]|nil
---@return string|nil err a blocker, or "already sending"
function M.state_send_begin(state)
  if state.sending then
    return nil, "already sending"
  end
  local blocked = M.state_blocker(state)
  if blocked then
    return nil, blocked
  end
  state.failed = nil
  state.refused = nil
  state.sending = {}
  for _, destination in ipairs(M.state_destinations(state)) do
    table.insert(state.sending, { id = destination.id, status = "busy" })
  end
  return state.sending
end

---Record one destination's result. When the last one lands: "ok" when all
---succeeded; "failed" when any failed, with the ones that succeeded switched
---off so Enter retries only the rest. "busy" while some are still running.
---@param state fathom.FinishState
---@param id string
---@param err string|nil
---@return "busy"|"ok"|"failed"|nil nil when no send has this destination
function M.state_send_settle(state, id, err)
  if not state.sending then
    return nil
  end
  local entry = nil
  for _, sending in ipairs(state.sending) do
    if sending.id == id and sending.status == "busy" then
      entry = sending
    end
  end
  if not entry then
    return nil
  end
  if err then
    entry.status, entry.error = "error", err
  else
    entry.status = "ok"
    if id == "prompt" then
      state.prompt_written = true
    elseif id == "github" then
      state.github_done = true
    end
  end
  local verbs, errors = {}, {}
  for _, sending in ipairs(state.sending) do
    if sending.status == "busy" then
      return "busy"
    end
    if sending.status == "error" then
      table.insert(verbs, M.state_verb(state, sending.id, false))
      table.insert(errors, sending.error)
    end
  end
  if #verbs == 0 then
    return "ok"
  end
  for _, sending in ipairs(state.sending) do
    if sending.status == "ok" then
      state.send[sending.id] = false
    end
  end
  state.sending = nil
  state.failed = { verbs = verbs, errors = errors }
  if state.unpushed_late ~= nil then
    M.state_unpushed_set(state, state.unpushed_late or nil)
    state.unpushed_late = nil
  end
  return "failed"
end

---The first draft GitHub refused on the last try, in list order.
---@param state fathom.FinishState
---@return fathom.Draft|nil
---@return integer|nil index
function M.state_refused_first(state)
  if not state.refused then
    return nil
  end
  for index, draft in ipairs(state.review.drafts) do
    if state.refused[draft.id] then
      return draft, index
    end
  end
  return nil
end

---The draft <leader>b moves into the review body: the one under the cursor, unless
---a submit is interrupted and GitHub did not refuse it; then the first one
---GitHub refused.
---@param state fathom.FinishState
---@return fathom.Draft|nil
function M.state_body_target(state)
  local draft = state.review.drafts[state.cursor]
  local refused = state.refused or {}
  if draft and (not M.state_submit_interrupted(state) or refused[draft.id]) then
    return draft
  end
  return (M.state_refused_first(state))
end

---Take a draft out of the list after it was moved or deleted: the cursor
---stays in range.
---@param state fathom.FinishState
---@param id string
local function state_draft_forget(state, id)
  if state.refused then
    state.refused[id] = nil
    if not next(state.refused) then
      state.refused = nil
    end
  end
  state.empty[id] = nil
  state.cursor = math.max(0, math.min(state.cursor, #state.review.drafts))
end

---Move a draft into the review body (<leader>b). Refused while sending, and while a
---submit is interrupted unless GitHub refused this draft (it was never
---posted).
---@param state fathom.FinishState
---@param id string
---@return fathom.Draft|nil draft the draft that moved
---@return string|nil err
function M.state_draft_body_move(state, id)
  if state.sending then
    return nil, "sending"
  end
  local draft = core_review.review_draft_find(state.review, id)
  if not draft then
    return nil, "no draft " .. tostring(id)
  end
  if draft_posting(state, id) then
    return nil, ISSUE_POSTING
  end
  if state.empty[id] then
    return nil, NO_TEXT
  end
  local refused = state.refused ~= nil and state.refused[id] ~= nil
  local entry, err = core_review.review_draft_to_body(state.review, id, { refused = refused })
  if not entry then
    return nil, err
  end
  state_draft_forget(state, id)
  state.taken[id] = { draft = draft, moved = true }
  return draft
end

---Why a draft cannot be deleted now; nil when it can. Asked before the draft
---is archived, so a refused delete leaves no archive behind.
---@param state fathom.FinishState
---@param id string
---@return string|nil
function M.state_draft_delete_blocker(state, id)
  if state.sending then
    return "sending"
  end
  if not core_review.review_draft_find(state.review, id) then
    return "no draft " .. tostring(id)
  end
  if state.review.submission then
    return "the review is being submitted; drafts are frozen"
  end
  if draft_posting(state, id) then
    return ISSUE_POSTING
  end
  return nil
end

---Delete a draft (dd on its heading). Refused while sending or while a submit is recorded.
---The caller archives it first (core_review.review_draft_archive).
---@param state fathom.FinishState
---@param id string
---@return fathom.Draft|nil draft the deleted draft
---@return string|nil err
function M.state_draft_delete(state, id)
  if state.sending then
    return nil, "sending"
  end
  local draft = core_review.review_draft_find(state.review, id)
  if not draft then
    return nil, "no draft " .. tostring(id)
  end
  local ok, err = core_review.review_draft_delete(state.review, id)
  if not ok then
    return nil, err
  end
  state_draft_forget(state, id)
  return draft
end

---Why <leader>x cannot archive now; nil when it can. Archiving while a submit is
---interrupted would strand fathom's pending review on GitHub.
---@param state fathom.FinishState
---@return string|nil
function M.state_archive_blocker(state)
  if state.sending then
    return "sending"
  end
  if M.state_issue_busy(state) then
    return "Creating an issue; wait for GitHub to answer"
  end
  if M.state_submit_interrupted(state) then
    return "A submit to GitHub was interrupted: resume it (<leader>Enter) or finish it on GitHub before archiving"
  end
  return nil
end

---A submit that failed: forget a create GitHub definitely refused, and the
---whole submission record when nothing reached GitHub (no review id, no
---create sent), which unlocks the drafts. Remembers the drafts GitHub
---refused. A review found submitted without all of the plan is marked done,
---with what it lacks: it takes no more comments, and the drafts stay to copy
---or archive. Returns true when the submission record changed.
---@param state fathom.FinishState
---@param failure fathom.SubmitFailure|nil
---@return boolean changed
function M.state_submit_failed(state, failure)
  if failure and failure.in_flight then
    return false
  end
  state.refused = failure and failure.refused and next(failure.refused) and vim.deepcopy(failure.refused) or nil
  local submission = state.review.submission
  if type(submission) ~= "table" or submission.state ~= "submitting" then
    return false
  end
  if failure and failure.submitted then
    core_review.review_submission_finish(state.review, failure.submitted.review_id)
    submission.lacks = failure.submitted.lacks
    return true
  end
  if failure and failure.create_refused then
    submission.create_sent = nil
  end
  if not submission.review_id and not submission.create_sent then
    core_review.review_submission_clear(state.review)
  end
  return true
end

-- Edits of the list ---------------------------------------------------------------

---The list's parts from the review.
---@param state fathom.FinishState
---@return fathom.ListBlocks
function M.state_blocks(state)
  local body = vim.split(finish_list.text_trim(state.review.body or ""), "\n", { plain = true })
  local blocks = { body = body, drafts = {} }
  if #state.review.drafts > 0 then
    table.insert(body, "")
  end
  for _, draft in ipairs(state.review.drafts) do
    table.insert(blocks.drafts, { id = draft.id, lines = finish_list.text_lines(draft.body) })
  end
  return blocks
end

---Why an edit of the list cannot be taken; nil when it can. Asked before
---anything changes.
---@param state fathom.FinishState
---@param blocks fathom.ListBlocks
---@param removed string[] ids of the drafts deleted by the edit
---@return string|nil
function M.state_edit_blocker(state, blocks, removed)
  if state.sending then
    return "sending"
  end
  for _, id in ipairs(removed) do
    local blocked = M.state_draft_delete_blocker(state, id)
    if blocked then
      return blocked
    end
  end
  for _, block in ipairs(blocks.drafts) do
    local draft = draft_posting(state, block.id) and core_review.review_draft_find(state.review, block.id)
    if draft and finish_list.lines_text(block.lines) ~= finish_list.text_trim(draft.body) then
      return ISSUE_POSTING
    end
  end
  local submission = state.review.submission
  if not submission then
    return nil
  end
  if submission.state == "done" then
    return "the review was submitted; it is frozen"
  end
  for index, block in ipairs(blocks.drafts) do
    local draft, at = core_review.review_draft_find(state.review, block.id)
    if not draft or at ~= index or finish_list.lines_text(block.lines) ~= finish_list.text_trim(draft.body) then
      return "the review is being submitted; drafts are frozen"
    end
  end
  return nil
end

---Take an edit of the list into the review: the body, the drafts' text and
---order, drafts deleted, and drafts back by undo. A draft whose text is gone
---keeps its last text in the review and is marked empty.
---@param state fathom.FinishState
---@param blocks fathom.ListBlocks
---@param removed string[]
---@param archive fun(draft: fathom.Draft): string|nil, string|nil put a draft in the archive before it is deleted; its path, or nil and why not
---@param moved table<string, boolean>|nil removed drafts whose text is in the body, so not deleted (redo of <leader>b)
---@return boolean|nil ok
---@return string|nil err nothing was changed
function M.state_edit_apply(state, blocks, removed, archive, moved)
  local blocked = M.state_edit_blocker(state, blocks, removed)
  if blocked then
    return nil, blocked
  end
  local review = state.review
  -- All in the archive before any is deleted.
  local taken_now = {}
  for _, id in ipairs(removed) do
    local draft = core_review.review_draft_find(review, id)
    ---@cast draft fathom.Draft
    if moved and moved[id] then
      taken_now[id] = { draft = draft, moved = true }
    else
      local archived, archive_err = archive(draft)
      if not archived then
        for _, taken in pairs(taken_now) do
          if taken.archived then
            vim.fn.delete(taken.archived)
          end
        end
        return nil, "could not archive the draft: " .. tostring(archive_err)
      end
      taken_now[id] = { draft = draft, archived = archived }
    end
  end
  for id, taken in pairs(taken_now) do
    M.state_draft_delete(state, id)
    state.taken[id] = taken
  end
  local body = finish_list.lines_text(blocks.body)
  if body ~= finish_list.text_trim(review.body or "") then
    core_review.review_body_set(review, body)
  end
  local place = {}
  for index, block in ipairs(blocks.drafts) do
    local id = block.id
    place[id] = index
    local taken = state.taken[id]
    if taken and not core_review.review_draft_find(review, id) then
      core_review.review_draft_put_back(review, taken.draft)
      state.taken[id] = nil
      if taken.archived then
        vim.fn.delete(taken.archived)
      end
    end
    local draft = core_review.review_draft_find(review, id)
    local text = finish_list.lines_text(block.lines)
    if draft and text == "" and not state.empty[id] then
      -- Backspaced away letter by letter: the whole text stays, not the last letter.
      core_review.review_draft_edit(review, id, { body = state.text_before[id] })
    end
    state.empty[id] = text == "" or nil
    if draft and text ~= "" and text ~= finish_list.text_trim(draft.body) then
      core_review.review_draft_edit(review, id, { body = text })
    end
  end
  table.sort(review.drafts, function(a, b)
    return (place[a.id] or 0) < (place[b.id] or 0)
  end)
  return true
end

-- Issues from drafts --------------------------------------------------------------

---Is a draft being made into an issue right now?
---@param state fathom.FinishState
---@return boolean
function M.state_issue_busy(state)
  for _, issue in pairs(state.issues or {}) do
    if issue.status == "posting" then
      return true
    end
  end
  return false
end

---Start making a draft into an issue (<leader>i). Refused in a local review (no
---pull request), while sending, while a submit is recorded (drafts are
---frozen), and while this draft is already on its way.
---@param state fathom.FinishState
---@param id string
---@return fathom.Draft|nil
---@return string|nil err
function M.state_issue_begin(state, id)
  if state.has_github == false then
    return nil, "issues are made from a pull request review"
  end
  if state.sending then
    return nil, "sending"
  end
  if state.review.submission then
    return nil, "the review is being submitted; drafts are frozen"
  end
  local draft = core_review.review_draft_find(state.review, id)
  if not draft then
    return nil, "no draft " .. tostring(id)
  end
  state.issues = state.issues or {}
  local issue = state.issues[id]
  if issue and issue.status == "posting" then
    return nil, "already creating an issue from this draft"
  end
  if state.empty[id] then
    return nil, NO_TEXT
  end
  state.issues[id] = { status = "posting" }
  return draft
end

---Record what GitHub said to an issue. On success the draft leaves the review
---and is listed as the issue; on failure it stays, marked, for another try.
---@param state fathom.FinishState
---@param id string
---@param err string|nil
---@param issue fathom.CreatedIssue|nil
---@return fathom.Draft|nil draft the draft that left the review
function M.state_issue_settle(state, id, err, issue)
  state.issues = state.issues or {}
  state.issued = state.issued or {}
  local entry = state.issues[id]
  if not entry or entry.status ~= "posting" then
    return nil
  end
  if err or not issue then
    state.issues[id] = { status = "failed", error = vim.trim((tostring(err or "GitHub did not answer")):gsub("%s+", " ")) }
    return nil
  end
  state.issues[id] = nil
  local draft = core_review.review_draft_find(state.review, id)
  if not draft then
    return nil
  end
  local copy = vim.deepcopy(draft)
  local ok = core_review.review_draft_delete(state.review, id)
  if not ok then
    return nil
  end
  table.insert(state.issued, { draft = copy, number = issue.number, url = issue.url })
  state_draft_forget(state, id)
  return copy
end

---The lines of a draft on GitHub: "#L4", "#L4-L6"; "" for a file or a reply.
---@param anchor fathom.Anchor|nil
---@return string
local function line_fragment(anchor)
  if not anchor or not anchor.line then
    return ""
  end
  if anchor.line_end and anchor.line_end ~= anchor.line then
    return string.format("#L%d-L%d", anchor.line, anchor.line_end)
  end
  return "#L" .. anchor.line
end

---@class fathom.IssueUnpushed
---@field commit string the PR head on GitHub
---@field anchor fathom.Anchor|nil the draft carried to the PR head; nil when it could not be
---@field file boolean the draft's file is at the PR head, for a file link when the lines could not be carried

---The title and body of the issue a draft becomes: the draft's first line
---as the title; its text, a permalink to its lines, and "From the review of
---#N" linking the PR as the body. Lines link at the commit the draft was
---written on, or with `opts.unpushed` (that commit is not on GitHub) at the
---PR head: the carried lines, else the file, else the PR. Old-side lines
---link at `opts.old_commit` (the merge base) when known, else the file
---without lines. A reply has no permalink; the PR line links it.
---@param draft fathom.Draft
---@param opts { slug: string, number: integer, host: string|nil, old_commit: string|nil, pr_url: string|nil, unpushed: fathom.IssueUnpushed|nil }
---@return { title: string, body: string }
function M.issue_text(draft, opts)
  local host = opts.host or "https://github.com"
  local text = vim.trim(draft.body or "")
  local title = ""
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    if vim.trim(line) ~= "" then
      title = vim.trim(line)
      break
    end
  end
  title = frame.text_truncate(title, M.ISSUE_TITLE_MAX)
  local pr_url = opts.pr_url or string.format("%s/%s/pull/%d", host, opts.slug, opts.number)
  local function blob(commit, path, fragment)
    local encoded = path:gsub("[^%w%-%._~/]", function(char)
      return string.format("%%%02X", string.byte(char))
    end)
    return string.format("%s/%s/blob/%s/%s%s", host, opts.slug, commit, encoded, fragment)
  end
  local link = nil
  local anchor = draft.anchor
  if anchor and anchor.path then
    if anchor.side == "LEFT" and anchor.line then
      local commit = opts.old_commit
      if commit and commit ~= "" then
        link = blob(commit, anchor.path, line_fragment(anchor))
      else
        link = blob(anchor.commit, anchor.path, "")
      end
    elseif opts.unpushed then
      local unpushed = opts.unpushed
      if unpushed.anchor and unpushed.anchor.path then
        link = blob(unpushed.commit, unpushed.anchor.path, line_fragment(unpushed.anchor))
      elseif unpushed.file then
        link = blob(unpushed.commit, anchor.path, "")
      else
        link = pr_url
      end
    else
      link = blob(anchor.commit, anchor.path, line_fragment(anchor))
    end
  end
  local parts = { text }
  if link and link ~= pr_url then
    table.insert(parts, link)
  end
  table.insert(parts, string.format("From the review of [#%d](%s)", opts.number, pr_url))
  return { title = title, body = table.concat(parts, "\n\n") }
end

---Copy markdown to the + register and check it landed. Without a provider
---setreg only prints a message, so success is read back, not assumed.
---@param markdown string
---@return string|nil err nil when the clipboard holds the markdown
function M.clipboard_copy(markdown)
  if vim.fn.has("clipboard") == 0 then
    return "no clipboard provider"
  end
  local ok, err = pcall(vim.fn.setreg, "+", markdown)
  if not ok then
    return "could not copy: " .. tostring(err)
  end
  local ok_read, copied = pcall(vim.fn.getreg, "+")
  -- Providers may add or drop a trailing newline on the round trip.
  if not ok_read or vim.trim(tostring(copied)) ~= vim.trim(markdown) then
    return "the clipboard did not take the review"
  end
  return nil
end

-- Drawing -----------------------------------------------------------------------

---@param draft fathom.Draft
---@return string
local function range_text(draft)
  local anchor = draft.anchor
  if not anchor then
    return "reply"
  end
  if not anchor.line then
    return "file"
  end
  local old = anchor.side == "LEFT" and "~" or ""
  if anchor.line_end and anchor.line_end ~= anchor.line then
    return string.format("%s%d–%d", old, anchor.line, anchor.line_end)
  end
  return old .. tostring(anchor.line)
end

---A path that fits `width` cells, cut from the left.
---@param path string
---@param width integer
---@return string
local function path_fit(path, width)
  if frame.text_width(path) <= width then
    return path
  end
  if width <= 1 then
    return "…"
  end
  local chars = vim.fn.strchars(path)
  local tail = path
  while frame.text_width(tail) > width - 1 and chars > 0 do
    chars = chars - 1
    tail = vim.fn.strcharpart(path, vim.fn.strchars(path) - chars)
  end
  return "…" .. tail
end

---@param text string
---@return string
local function line_first(text)
  return (vim.trim(text):match("^[^\n]*") or "")
end

---"issue a.lua:4", "note reply", for a status line.
---@param draft fathom.Draft
---@return string
local function draft_describe(draft)
  local anchor = draft.anchor
  if draft.reply_to and not anchor then
    return draft.type .. " reply"
  end
  if not anchor then
    return draft.type
  end
  local range = range_text(draft)
  return string.format("%s %s%s", draft.type, anchor.path, range == "file" and "" or (":" .. range))
end

---@param state fathom.FinishState
---@param canvas fathom.Canvas
---@param frame_count integer
---@param width integer cells a line may take; reasons wrap, for nothing else shows them
local function status_line(state, canvas, frame_count, width)
  local pad = { frame.spaces(PAD), nil }
  if state.sending then
    local chunks = { pad }
    for i, sending in ipairs(state.sending) do
      if i > 1 then
        table.insert(chunks, { "   ", nil })
      end
      if sending.status == "busy" then
        table.insert(chunks, { SPINNER[frame_count % #SPINNER + 1] .. " ", "FathomBusy" })
        table.insert(chunks, { M.state_verb(state, sending.id, false) .. "…", "FathomMuted" })
      elseif sending.status == "ok" then
        table.insert(chunks, { "✓ ", "FathomOk" })
        table.insert(chunks, { M.state_verb(state, sending.id, true), nil })
      else
        table.insert(chunks, { "✗ ", "FathomError" })
        table.insert(chunks, { sending.error or "failed", "FathomError" })
      end
    end
    return canvas.line(chunks)
  end
  if state.failed then
    local reason = table.concat(state.failed.errors, "; "):gsub("%s*\n%s*", " ")
    local chunks = {
      pad,
      { "<leader>⏎", "FathomKey" },
      { "  Retry: " .. table.concat(state.failed.verbs, ", "), "FathomError" },
    }
    local refused = M.state_refused_first(state)
    if refused then
      table.insert(chunks, { "  <leader>b", "FathomKey" })
      table.insert(chunks, { " moves " .. draft_describe(refused) .. " to the body", "FathomAction" })
    end
    canvas.line(chunks)
    for index, text in ipairs(frame.text_wrap(reason, width - 2)) do
      canvas.line({ pad, { index == 1 and "✗ " or "  ", "FathomError" }, { text, "FathomMuted" } })
    end
    return
  end
  local blocked = M.state_blocker(state)
  if blocked then
    for _, text in ipairs(frame.text_wrap(blocked, width)) do
      canvas.line({ pad, { text, "FathomWarn" } })
    end
    return
  end
  local key = "<leader>⏎"
  local indent = frame.text_width(key) + 2
  for index, text in ipairs(frame.text_wrap(M.state_sentence(state), width - indent)) do
    canvas.line({ pad, { index == 1 and key .. "  " or frame.spaces(indent), "FathomKey" }, { text, "FathomAction" } })
  end
end

---@class fathom.FinishHeaderInfo
---@field number integer|nil the PR's number; nil for a local review
---@field title string
---@field repo string
---@field commit string the commit, or "working tree"
---@field branch string

---@param chunks { [1]: string, [2]: string|nil }[]
---@return integer
local function chunks_width(chunks)
  local width = 0
  for _, chunk in ipairs(chunks) do
    width = width + frame.text_width(chunk[1])
  end
  return width
end

---The decisions: "Comment (<leader>c)", the chosen one filled. Each keeps its width
---when chosen, so nothing moves.
---@param state fathom.FinishState
---@param gap integer
---@return { [1]: string, [2]: string|nil }[]
local function decision_chunks(state, gap)
  local chunks = {}
  for index, decision in ipairs(M.DECISIONS) do
    if index > 1 then
      table.insert(chunks, { frame.spaces(gap - 1), nil })
    end
    if decision.id == state.review.decision then
      table.insert(chunks, { string.format(" %s (<leader>%s) ", decision.label, decision.key), decision.pill })
    else
      table.insert(chunks, { " " .. decision.label .. " ", "FathomMuted" })
      table.insert(chunks, { "(<leader>" .. decision.key .. ") ", "FathomKey" })
    end
  end
  return chunks
end

---@param state fathom.FinishState
---@param gap integer
---@return { [1]: string, [2]: string|nil }[]
local function destination_chunks(state, gap)
  local chunks = {}
  for _, destination in ipairs(M.DESTINATIONS) do
    if M.state_offers(state, destination.id) then
      local on = state.send[destination.id]
      if #chunks > 0 then
        table.insert(chunks, { frame.spaces(gap), nil })
      end
      table.insert(chunks, { on and "●" or "○", on and "FathomOn" or "FathomFaint" })
      table.insert(chunks, { " " .. destination.label .. " ", on and "Normal" or "FathomMuted" })
      table.insert(chunks, { "(<leader>" .. destination.key .. ")", "FathomKey" })
    end
  end
  return chunks
end

---The header: what is reviewed, the decision, where it goes, the send line.
---The decision and the destinations share a row where they fit.
---@param state fathom.FinishState
---@param info fathom.FinishHeaderInfo
---@param width integer
---@param frame_count integer|nil spinner frame
---@return fathom.Canvas
function M.render_header(state, info, width, frame_count)
  local canvas = frame.canvas_new()
  local pad = { frame.spaces(PAD), nil }
  local inner = width - PAD * 2

  local number = info.number and ("#" .. info.number) or "Local review"
  local title = frame.text_truncate(info.title or "", inner - frame.text_width(number) - 1)
  canvas.line({ pad, { number, "FathomMuted" }, { title ~= "" and " " or "", nil }, { title, "FathomTitle" } })

  local commit = info.commit or ""
  if commit:match("^%x+$") then
    commit = commit:sub(1, 7)
  end
  local unpushed = state.unpushed and ("  " .. state.unpushed.count .. " unpushed") or ""
  local branch = frame.text_truncate(info.branch or "", math.max(8, inner - frame.text_width(info.repo) - #commit - #unpushed - 6))
  canvas.line({
    pad,
    { info.repo, "FathomMuted" },
    { "  ", nil },
    { commit, "FathomKey" },
    { unpushed, "FathomWarn" },
    { " ← ", "FathomFaint" },
    { branch, "FathomMuted" },
  })
  canvas.line()

  -- The labels line up with the text above: a pill's own space hangs left.
  local decisions, destinations = decision_chunks(state, GAP), destination_chunks(state, GAP)
  if math.max(chunks_width(decisions) - 1, chunks_width(destinations)) > inner then
    decisions, destinations = decision_chunks(state, 2), destination_chunks(state, 2)
  end
  local hang = { frame.spaces(PAD - 1), nil }
  local gap = inner + 1 - chunks_width(decisions) - chunks_width(destinations)
  if gap >= GAP then
    canvas.line(vim.iter({ { hang }, decisions, { { frame.spaces(gap), nil } }, destinations }):flatten(1):totable())
  else
    canvas.line(vim.list_extend({ hang }, decisions))
    canvas.line(vim.list_extend({ pad }, destinations))
  end
  canvas.line()

  status_line(state, canvas, frame_count or 0, inner)
  return canvas
end

---A draft's heading, without its id: "issue  a.lua:4", "reply  to @who  a.lua:4".
---@param state fathom.FinishState
---@param draft fathom.Draft
---@return string
function M.draft_label(state, draft)
  local reply = M.state_reply_target(state, draft)
  if reply then
    local who = reply.author and ("to @" .. reply.author) or "to a thread"
    return "reply  " .. who .. (reply.location and ("  " .. path_fit(reply.location, PATH_WIDTH_MAX)) or "")
  end
  local range = range_text(draft)
  if not draft.anchor then
    return draft.type .. "  " .. range
  end
  local path = path_fit(draft.anchor.path, PATH_WIDTH_MAX)
  return draft.type .. "  " .. path .. (range == "file" and "" or (":" .. range))
end

---What the right end of a heading says about its draft; "" for nothing.
---@param state fathom.FinishState
---@param draft fathom.Draft
---@param frame_count integer
---@return string
function M.draft_flags(state, draft, frame_count)
  local flags = {}
  local issue = state.issues[draft.id]
  if issue and issue.status == "posting" then
    table.insert(flags, SPINNER[frame_count % #SPINNER + 1] .. " creating issue")
  elseif issue then
    table.insert(flags, "issue not created")
  end
  if state.empty[draft.id] then
    table.insert(flags, "no text")
  end
  if M.draft_outdated(state.review, draft) then
    table.insert(flags, "outdated")
  end
  if state.refused and state.refused[draft.id] then
    table.insert(flags, "refused")
  end
  -- Lines only in unpushed commits: GitHub gets this draft in the body.
  if M.state_draft_to_body(state, draft) then
    table.insert(flags, BODY_MARK)
  end
  return table.concat(flags, "  ")
end

---A heading's label as chunks: the type in its color, the path's file name
---bright and the rest muted.
---@param label string
---@return { [1]: string, [2]: string|nil }[]
local function label_chunks(label)
  local kind, rest = label:match("^(%S+)(.*)$")
  local dir, base = rest:match("^(.*/)([^/]*)$")
  if not dir then
    dir, base = rest:match("^(%s*)(.*)$")
  end
  return {
    { kind, "FathomType" .. kind:sub(1, 1):upper() .. kind:sub(2) },
    { dir, "FathomMuted" },
    { base, "FathomTitle" },
  }
end

---What is drawn over the list's text: headings, flags, the code each draft
---is about, and the drafts that became issues.
---@param state fathom.FinishState
---@param lines string[] the list's lines
---@param code_read (fun(draft: fathom.Draft): { lines: string[], lang: string|nil })|nil the code at a draft's lines
---@param frame_count integer|nil spinner frame
---@return { row: integer, col: integer, opts: vim.api.keyset.set_extmark }[] marks 0-based
function M.render_marks(state, lines, code_read, frame_count)
  local marks = {}
  local function mark(row, col, opts)
    table.insert(marks, { row = row, col = col, opts = opts })
  end
  local body_empty = true
  for _, line in ipairs(lines) do
    if finish_list.heading_id(line) then
      break
    end
    body_empty = body_empty and vim.trim(line) == ""
  end
  if body_empty then
    mark(0, 0, { virt_text = { { "Summary (optional)", "FathomFaint" } }, virt_text_pos = "overlay" })
  end
  for index, line in ipairs(lines) do
    local id, size = finish_list.heading_id(line)
    local draft = id and core_review.review_draft_find(state.review, id)
    if draft and size then
      local row = index - 1
      mark(row, 0, { end_col = size, conceal = "" })
      local col = size
      for _, chunk in ipairs(label_chunks(line:sub(size + 1))) do
        if #chunk[1] > 0 then
          mark(row, col, { end_col = col + #chunk[1], hl_group = chunk[2] })
        end
        col = col + #chunk[1]
      end
      local flags = M.draft_flags(state, draft, frame_count or 0)
      if flags ~= "" then
        mark(row, 0, { virt_text = { { flags .. frame.spaces(PAD), "FathomWarn" } }, virt_text_pos = "right_align" })
      end
      local below = {}
      local issue = state.issues[id]
      if issue and issue.status == "failed" then
        table.insert(below, { { "✗ not created: " .. (issue.error or "") .. ", <leader>i to retry", "FathomError" } })
      end
      local code = code_read and code_read(draft) or { lines = {} }
      if #code.lines > 0 then
        local first = draft.anchor and draft.anchor.line or 1
        local number_width = #tostring(first + #code.lines - 1)
        code.chunks = code.chunks
          or frame.code_chunks(
            vim.tbl_map(function(text)
              return (text:gsub("\t", "  "))
            end, code.lines),
            code.lang
          )
        for i, chunks in ipairs(code.chunks) do
          local number = string.format("%" .. number_width .. "d  ", first + i - 1)
          table.insert(below, vim.list_extend({ { number, "FathomFaint" } }, chunks))
        end
      end
      if #below > 0 then
        mark(row, 0, { virt_lines = below })
      end
    end
  end
  -- Drafts that became issues: no longer in the review, listed for the record.
  local issued_lines = {}
  for _, issued in ipairs(state.issued) do
    local path = issued.draft.anchor and issued.draft.anchor.path or "reply"
    table.insert(issued_lines, {
      { "issue #" .. issued.number, "FathomOk" },
      { "  " .. path_fit(path, PATH_WIDTH_MAX) .. "  ", "FathomMuted" },
      { line_first(issued.draft.body), "FathomFaint" },
    })
  end
  if #issued_lines > 0 then
    mark(#lines - 1, 0, { virt_lines = issued_lines })
  end
  return marks
end

-- The screen ----------------------------------------------------------------------

---@class fathom.FinishScreen
---@field state fathom.FinishState
---@field session table a PR session (FathomPrSession), or a local one (FathomLocalSession, kind "local")
---@field frame fathom.Frame
---@field info fathom.FinishHeaderInfo
---@field lines string[] the list's text as last read into the review
---@field headings table<string, string> heading lines by draft id, of drafts taken out too
---@field unsaved boolean edits typed since the review was last written
---@field save_failed boolean the last write did not work, so :q must not drop the edits
---@field history table<integer, { lines: string[], moved: table<string, boolean> }> the list at each undo state
---@field after_insert fun()[] what waits for insert mode to end
---@field persistable boolean
---@field prompt fathom.PromptTarget|nil
---@field timer uv.uv_timer_t|nil
---@field frame_count integer
---@field code_cache table<string, { lines: string[], lang: string|nil, chunks: table|nil }>
---@field merge_base string|false|nil

---@type fathom.FinishScreen|nil
local current = nil

local ns_list = vim.api.nvim_create_namespace("fathom_finish_list")

---@return fathom.FinishScreen|nil
function M._current()
  return current
end

---@param screen fathom.FinishScreen
local function timer_stop(screen)
  if screen.timer then
    screen.timer:stop()
    if not screen.timer:is_closing() then
      screen.timer:close()
    end
    screen.timer = nil
  end
end

---The draft the cursor is in; says so when it is in the review body.
---@param screen fathom.FinishScreen
---@return fathom.Draft|nil
local function draft_under_cursor(screen)
  local draft = screen.state.review.drafts[screen.state.cursor]
  if not draft then
    notify("Put the cursor on a comment first", vim.log.levels.WARN)
  end
  return draft
end

---Is the screen a PR review's (else a local review's)?
---@param screen fathom.FinishScreen
---@return boolean
local function screen_is_pr(screen)
  return screen.session.kind ~= "local"
end

---"#18", or "the local review", for messages.
---@param session table
---@return string
local function session_name(session)
  if session.kind == "local" then
    return "the local review"
  end
  return "#" .. tostring(session.number)
end

-- Set below: the list follows a review that a save merged with the disk's.
local list_rebuild

---The review with its body, decision, submission record and drafts, saved
---so a pause keeps them. Saving takes in what was written elsewhere since
---(another Neovim, a comment added in the diff), which the list then shows.
---@param screen fathom.FinishScreen
---@return boolean|nil ok
---@return string|nil err
local function review_save(screen)
  if not screen.persistable then
    return nil, "the review cannot be saved (no owner/name repo or commit)"
  end
  local ok, err, merged = core_review.review_save(screen.state.review)
  screen.save_failed = not ok
  if frame.frame_is_open(screen.frame) then
    -- A modified buffer makes :q and :wq refuse.
    vim.bo[screen.frame.list_buf].modified = not ok
  end
  if not ok then
    notify("Could not save the review: " .. tostring(err), vim.log.levels.WARN)
  else
    screen.unsaved = false
  end
  -- Also after a refusal: the review may have taken in the disk's changes.
  if merged then
    list_rebuild(screen)
  end
  return ok and true or nil, err
end

---@param screen fathom.FinishScreen
---@return boolean|nil ok
local function review_archive(screen)
  if not screen.persistable then
    return true
  end
  local ok, err, merged = core_review.review_archive(screen.state.review)
  if not ok then
    notify("Could not archive the review: " .. tostring(err), vim.log.levels.WARN)
    if merged then
      list_rebuild(screen)
    end
    return nil
  end
  -- Closing the screen must not write the live file again.
  screen.unsaved = false
  return true
end

---Is a send or an issue on its way to GitHub?
---@param screen fathom.FinishScreen
---@return boolean
local function screen_busy(screen)
  return screen.state.sending ~= nil or M.state_issue_busy(screen.state)
end

---Is this still the review that is open?
---@param session table
---@return boolean
local function session_open(session)
  if session.kind == "local" then
    return require("fathom.review_local").session == session
  end
  return require("fathom.pr").session == session
end

---@param screen fathom.FinishScreen
---@param args string[]
---@return string|nil stdout
local function git_out(screen, args)
  local cmd = { "git", "-C", screen.session.worktree }
  vim.list_extend(cmd, args)
  local ok, result = pcall(function()
    return vim.system(cmd, { text = true }):wait(2000)
  end)
  if not ok or not result or result.code ~= 0 then
    return nil
  end
  return result.stdout
end

---The revision the old side shows: a PR's merge base with its base, a local
---review's base. Read once.
---@param screen fathom.FinishScreen
---@return string|nil
local function old_revision(screen)
  if screen.merge_base == nil then
    if screen_is_pr(screen) then
      local shown = screen.session.base_shown
      local out = shown or git_out(screen, { "merge-base", screen.session.base or "HEAD", "HEAD" })
      screen.merge_base = out and vim.trim(out) or false
    else
      screen.merge_base = screen.session.base or false
    end
  end
  return screen.merge_base or nil
end

---The code a draft is anchored to: the review's commit for the new side (a
---working-tree review's file on disk), the old side's revision for the old
---side. Local only; cached per draft.
---@param screen fathom.FinishScreen
---@param draft fathom.Draft
---@return { lines: string[], lang: string|nil }
local function code_read(screen, draft)
  local anchor = draft.anchor
  if not anchor or not anchor.line then
    return { lines = {} }
  end
  local key = draft.id
  if screen.code_cache[key] then
    return screen.code_cache[key]
  end
  local lines = nil
  local new_commit = screen.state.review.commit
  if anchor.side == "LEFT" then
    local revision = old_revision(screen)
    local out = revision and git_out(screen, { "show", revision .. ":" .. anchor.path })
    lines = out and vim.split(out, "\n", { plain = true }) or nil
  elseif new_commit and new_commit ~= require("fathom.review_local").WORKTREE then
    local out = git_out(screen, { "show", new_commit .. ":" .. anchor.path })
    lines = out and vim.split(out, "\n", { plain = true }) or nil
  else
    local path = screen.session.worktree .. "/" .. anchor.path
    local ok, read = pcall(vim.fn.readfile, path, "", anchor.line + M.SNIPPET_LINES_MAX)
    lines = ok and read or nil
  end
  local code = { lines = {} }
  if lines then
    local last = math.min(anchor.line_end or anchor.line, anchor.line + M.SNIPPET_LINES_MAX - 1, #lines)
    for i = anchor.line, last do
      table.insert(code.lines, lines[i])
    end
    local filetype = vim.filetype.match({ filename = anchor.path })
    code.lang = filetype and vim.treesitter.language.get_lang(filetype) or nil
  end
  screen.code_cache[key] = code
  return code
end

---@param screen fathom.FinishScreen
local function draw(screen)
  if not frame.frame_is_open(screen.frame) then
    return
  end
  local width = frame.width_for(screen.frame.opts)
  local header = M.render_header(screen.state, screen.info, width, screen.frame_count)
  frame.canvas_paint(screen.frame.header_buf, header)
  local buf, win = screen.frame.list_buf, screen.frame.list_win
  vim.api.nvim_buf_clear_namespace(buf, ns_list, 0, -1)
  local marks = M.render_marks(screen.state, screen.lines, function(draft)
    return code_read(screen, draft)
  end, screen.frame_count)
  for _, mark in ipairs(marks) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns_list, mark.row, mark.col, mark.opts)
  end
  -- Wrapped lines, folds and the code count; the box only grows, so it does
  -- not jump about while you type.
  local height = vim.api.nvim_win_text_height(win, {}).all
  frame.frame_resize(screen.frame, #header.lines, math.max(height, screen.frame.list_height))
  if height <= vim.api.nvim_win_get_height(win) then
    vim.api.nvim_win_call(win, function()
      vim.fn.winrestview({ topline = 1 })
    end)
  end
end

---@param screen fathom.FinishScreen
local function cursor_read(screen)
  if frame.frame_is_open(screen.frame) then
    local row = vim.api.nvim_win_get_cursor(screen.frame.list_win)[1]
    screen.state.cursor = finish_list.index_at(screen.lines, row)
  end
end

---Remember the list at the current undo state, to know it again after u and
---<C-r>.
---@param screen fathom.FinishScreen
local function history_record(screen)
  local moved = {}
  for id, taken in pairs(screen.state.taken) do
    moved[id] = taken.moved
  end
  local seq = vim.fn.undotree(screen.frame.list_buf).seq_cur
  screen.history[seq] = { lines = screen.lines, moved = moved }
end

---Write the list's text. `undoable` joins it to the edit it completes;
---otherwise the undo history starts over, for changes undo must not cross.
---@param screen fathom.FinishScreen
---@param lines string[]
---@param undoable boolean
local function list_write(screen, lines, undoable)
  local buf = screen.frame.list_buf
  local modifiable = vim.bo[buf].modifiable
  vim.bo[buf].modifiable = true
  if undoable then
    finish_list.buf_write(buf, lines)
  else
    local levels = vim.bo[buf].undolevels
    vim.bo[buf].undolevels = -1
    -- An empty write too: any change made at -1 drops the history.
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { (vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]) })
    finish_list.buf_write(buf, lines)
    vim.bo[buf].undolevels = levels
    screen.history = {}
  end
  vim.bo[buf].modifiable = modifiable
  vim.bo[buf].modified = screen.save_failed
  screen.lines = lines
  history_record(screen)
end

---Write the list anew from the review.
---@param screen fathom.FinishScreen
list_rebuild = function(screen)
  if not frame.frame_is_open(screen.frame) then
    return
  end
  for _, draft in ipairs(screen.state.review.drafts) do
    screen.headings[draft.id] = finish_list.heading(draft.id, M.draft_label(screen.state, draft))
  end
  screen.state.empty, screen.state.taken = {}, {}
  list_write(screen, finish_list.compose(M.state_blocks(screen.state), screen.headings), false)
  cursor_read(screen)
  draw(screen)
end

---@param screen fathom.FinishScreen
---@return fathom.ListBlocks
local function list_blocks(screen)
  return assert(finish_list.parse(screen.lines, screen.headings))
end

---Take a draft that left the review out of the list.
---@param screen fathom.FinishScreen
---@param id string
---@param undoable boolean
---@param body string|nil the review body, when it changed too
local function list_draft_remove(screen, id, undoable, body)
  local blocks = list_blocks(screen)
  blocks.drafts = vim.tbl_filter(function(draft)
    return draft.id ~= id
  end, blocks.drafts)
  if body then
    blocks.body = vim.split(finish_list.text_trim(body), "\n", { plain = true })
    if #blocks.drafts > 0 then
      table.insert(blocks.body, "")
    end
  end
  list_write(screen, finish_list.compose(blocks, screen.headings), undoable)
  cursor_read(screen)
end

---Put a deleted draft in the archive; its path there.
---@param screen fathom.FinishScreen
---@param draft fathom.Draft
---@return string|nil path
---@return string|nil err
local function draft_archive(screen, draft)
  if not screen.persistable then
    return nil, "the review cannot be saved (no owner/name repo or commit)"
  end
  return core_review.review_draft_archive(screen.state.review, draft)
end

---Keep the cursor off a heading in insert mode, so typing never lands on
---one: past it in the direction it came from.
---@param screen fathom.FinishScreen
---@param row_from integer|nil the row the cursor was on
local function cursor_off_heading(screen, row_from)
  local lines = screen.lines
  local row = vim.api.nvim_win_get_cursor(0)[1]
  if not lines[row] or not finish_list.heading_id(lines[row]) then
    return
  end
  local target = finish_list.text_row(lines, row)
  if row_from and row_from > row and row > 1 then
    target = row - 1
  end
  pcall(vim.api.nvim_win_set_cursor, 0, { target, 0 })
end

---Read an edit of the list into the review. One that damages a heading, or
---changes frozen drafts, is undone.
---@param screen fathom.FinishScreen
---@return boolean changed the text was not as last read
local function list_sync(screen)
  local buf = screen.frame.list_buf
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  vim.bo[buf].modified = screen.save_failed
  if vim.deep_equal(lines, screen.lines) then
    return false
  end
  local state = screen.state
  local inserting = vim.api.nvim_get_mode().mode:match("^[iR]") ~= nil
  local earlier = screen.history[vim.fn.undotree(buf).seq_cur]
  local history = earlier ~= nil and vim.deep_equal(earlier.lines, lines)
  local texts = {}
  for id, taken in pairs(state.taken) do
    texts[id] = taken.draft.body
  end
  local blocks, removed = finish_list.edit_read(screen.lines, lines, screen.headings, {
    inserting = inserting,
    history = history,
    texts = texts,
  })
  local moved = history and earlier.moved or {}
  local ok, err = nil, "A heading stays as it is: dd on it deletes the comment"
  if blocks then
    ok, err = M.state_edit_apply(state, blocks, removed or {}, function(draft)
      return draft_archive(screen, draft)
    end, moved)
  end
  -- What follows belongs to the edit, so one u takes both back. Refused
  -- right after an undo, where nothing needs joining.
  pcall(vim.cmd, "undojoin")
  if not blocks or not ok then
    list_write(screen, screen.lines, true)
    if inserting then
      cursor_off_heading(screen)
    end
    notify(tostring(err), vim.log.levels.WARN)
    draw(screen)
    return true
  end
  list_write(screen, finish_list.compose(blocks, screen.headings), true)
  cursor_read(screen)
  screen.unsaved = true
  if not inserting then
    review_save(screen)
  end
  local deleted = #vim.tbl_filter(function(id)
    return not moved[id]
  end, removed or {})
  if deleted > 0 then
    local one = deleted == 1
    notify(string.format("Deleted %s; u or :Fathom restore brings %s back", one and "the comment" or (deleted .. " comments"), one and "it" or "them"))
  end
  draw(screen)
  return true
end

---@param screen fathom.FinishScreen
local function close(screen)
  frame.frame_close(screen.frame)
end

---End the round (the review file is archived already): clear the reviewed
---marks and the signs, close the review. Edits in a PR's checkout stay
---uncommitted; its worktree record is kept when there are any, so the next
---open treats them as yours. Only what fathom writes is removed from the
---PR's state dir: files the earlier fathom left there stay.
---@param session table
---@param message string
local function session_end(session, message)
  if not session_open(session) then
    -- Another review may be open by now: leave it and its marks alone.
    notify(message)
    return
  end
  require("fathom.reviewed").clear()
  pcall(function()
    require("fathom.ui.signs").clear_all()
  end)
  if session.kind == "local" then
    notify(message)
    require("fathom.review_local").session_close(session)
    return
  end
  local pr = require("fathom.pr")
  local edits = session.worktree and vim.fn.isdirectory(session.worktree) == 1 and pr.edit_count(session.worktree) or 0
  if edits == 0 then
    vim.fn.delete(session.state .. "/worktree")
    -- Only when empty: an earlier fathom's files are left alone.
    vim.fn.delete(session.state, "d")
  else
    message = message .. string.format("; kept your edits to %d file(s) uncommitted in %s", edits, session.worktree)
  end
  notify(message)
  pr.close_session(session)
end

---Pause: keep the drafts, reviewed files and edits; close the review.
---@param session table
local function session_pause(session)
  if session.kind == "local" then
    notify("Paused the local review; drafts kept. The same :Fathom command resumes it")
    require("fathom.review_local").session_close(session)
    return
  end
  notify(string.format("Paused #%d; drafts kept. Resume with :Fathom %d", session.number, session.number))
  require("fathom.pr").close_session(session)
end

---Run `fn` when closing windows cannot catch someone typing: at once on the
---finish screen, else in normal mode with no float focused.
---@param fn fun()
local function when_idle(fn)
  local floating = vim.api.nvim_win_get_config(0).relative ~= ""
  if vim.api.nvim_get_mode().mode == "n" and not floating then
    fn()
    return
  end
  vim.defer_fn(function()
    when_idle(fn)
  end, 200)
end

---End the round after a send, or after <leader>x.
---@param screen fathom.FinishScreen
---@param message string
local function round_end(screen, message)
  local quit = screen.state.prompt_written
  close(screen)
  session_end(screen.session, message)
  if quit then
    agent.agent_session_end()
  end
end

---Ask whether to merge an approved PR, then end the round. An agent whose
---prompt has the review is told of a merge too.
---@param screen fathom.FinishScreen
---@param message string
local function merge_then_end(screen, message)
  local session, state = screen.session, screen.state
  close(screen)
  require("fathom.ui.merge").open(session, {
    commit = state.review.submission.commit,
    unpushed = state.unpushed and state.unpushed.count or 0,
    edits = session.worktree and vim.fn.isdirectory(session.worktree) == 1 and require("fathom.pr").edit_count(session.worktree) or 0,
  }, function(base)
    if base then
      message = message .. ". Merged into " .. base
      if state.prompt_written then
        local _, err = agent.agent_prompt_write(screen.prompt or {}, string.format("I merged #%d into %s.", session.number, base))
        if err then
          notify("The merge is not in the prompt: " .. err, vim.log.levels.WARN)
        end
      end
    end
    round_end(screen, message)
  end)
end

---A send finished with the screen closed: the review ends, but Neovim does
---not, for someone may be editing in it.
---@param screen fathom.FinishScreen
---@param message string
local function round_end_away(screen, message)
  local session = screen.session
  if screen.state.prompt_written then
    message = message .. ". Quit Neovim (:qa) to hand the prompt back to the agent"
  end
  if not session_open(session) then
    session_end(session, message)
    return
  end
  when_idle(function()
    session.quit_after = nil
    session_end(session, message)
  end)
end

---@param screen fathom.FinishScreen
---@param id string
---@param err string|nil
local function settle(screen, id, err)
  local result = M.state_send_settle(screen.state, id, err)
  if result == "busy" or result == nil then
    draw(screen)
    return
  end
  timer_stop(screen)
  if result == "failed" and frame.frame_is_open(screen.frame) then
    vim.bo[screen.frame.list_buf].modifiable = true
  end
  draw(screen)
  if result == "failed" then
    if not frame.frame_is_open(screen.frame) then
      local failed = screen.state.failed or { verbs = {}, errors = {} }
      notify(
        string.format("Could not %s (%s): %s. The review is kept; finish it again to retry", table.concat(failed.verbs, " or "), session_name(screen.session), table.concat(failed.errors, "; ")),
        vim.log.levels.ERROR
      )
    end
    return
  end
  local done = {}
  for _, sending in ipairs(screen.state.sending) do
    table.insert(done, M.state_verb(screen.state, sending.id, true))
  end
  local message = M.sentence(done)
  if screen_is_pr(screen) then
    message = message .. " (#" .. screen.session.number .. ")"
  end
  vim.defer_fn(function()
    review_archive(screen)
    screen.state.sending = nil
    local submission = screen.state.review.submission
    local approved = screen.state.github_done and screen.state.review.decision == "approve" and submission and submission.commit
    if frame.frame_is_open(screen.frame) then
      if approved then
        merge_then_end(screen, message)
      else
        round_end(screen, message)
      end
    else
      round_end_away(screen, message)
    end
  end, M.CLOSE_DELAY_MS)
end

---How far the review's commit is ahead of the commit GitHub has, and where
---each draft goes when submitted against that one. GitHub's commit is the PR
---head (the local refs/fathom/<remote>/pr/<n>), or the one an interrupted submit began
---on. Local git only. `callback(nil, nil)` when GitHub has the commit.
---@param screen fathom.FinishScreen
---@param callback fun(err: string|nil, unpushed: fathom.FinishUnpushed|nil)
local function unpushed_read(screen, callback)
  local session, review = screen.session, screen.state.review
  local root, pinned = session.worktree, review.commit
  if not root or not session.repo.remote then
    callback(nil, nil)
    return
  end
  local recorded = M.state_submit_interrupted(screen.state) and review.submission.commit or nil
  if recorded == pinned then
    callback(nil, nil)
    return
  end
  git.rev_parse(root, recorded or require("fathom.pr_branch").head_ref(session.repo.remote, session.number), function(head_err, head)
    if head_err or not head then
      callback(recorded and ("could not find the commit this submit began on: " .. tostring(head_err)) or nil, nil)
      return
    end
    git.git_run(root, { "rev-list", "--count", head .. ".." .. pinned }, nil, function(count_err, stdout)
      local count = tonumber(vim.trim(stdout or ""))
      if not recorded and (count_err or not count or count < 1) then
        callback(nil, nil)
        return
      end
      git.diff_text(root, pinned, head, nil, function(diff_err, diff)
        if diff_err then
          callback("could not carry the drafts to " .. head:sub(1, 7) .. ": " .. diff_err, nil)
          return
        end
        local plan = core_review.review_unpushed_plan(review, diff, head)
        callback(nil, plan and { count = math.max(count or 1, 1), plan = plan } or nil)
      end)
    end)
  end)
end

---Submit `plan` (submit steps 2 to 6): record the submit and its plan before
---the first request (rule 5) and the review id as soon as it exists, then
---mark it done.
---@param screen fathom.FinishScreen
---@param plan fathom.SubmitPlan
---@param callback fun(err: string|nil)
local function github_submit(screen, plan, callback)
  local state, session = screen.state, screen.session
  local review = state.review
  M.state_plan_own(state, plan)
  local resuming = review.submission ~= nil
  if not resuming then
    local begun, begin_err = core_review.review_submission_begin(review)
    if not begun then
      callback(begin_err)
      return
    end
  end
  review.submission.commit = plan.commit
  if not M.state_submit_resumed(state) then
    review.submission.plan = {
      commit = plan.commit,
      threads = plan.threads,
      files = plan.files,
      replies = plan.replies,
      in_body = plan.in_body,
      body_entries = plan.body_entries,
    }
  end
  local before = vim.deepcopy({ review.drafts, review.body, review.decision })
  local saved, save_err = review_save(screen)
  if not saved then
    if not resuming then
      core_review.review_submission_clear(review)
    end
    callback("could not record the submit: " .. tostring(save_err))
    return
  end
  -- Saving may have taken in what another Neovim wrote.
  if not review.submission or review.submission.state == "done" then
    callback("this review was submitted from another Neovim")
    return
  end
  if not vim.deep_equal(before, { review.drafts, review.body, review.decision }) then
    if not resuming then
      core_review.review_submission_clear(review)
      review_save(screen)
    end
    callback("the review changed in another Neovim; look it over, then send it again")
    return
  end
  github.submit({
    slug = session.repo.slug,
    number = session.number,
    plan = plan,
    since = review.submission.at,
    review_id = review.submission.review_id,
    create_sent = review.submission.create_sent == true,
    on_create_sent = function()
      if review.submission.create_sent then
        return true
      end
      core_review.review_submission_create_sent_set(review)
      local marked, mark_err = review_save(screen)
      if not marked then
        review.submission.create_sent = nil
      end
      return marked, mark_err
    end,
    on_review_gone = function()
      review.submission.review_id, review.submission.create_sent = nil, nil
    end,
    on_review_id = function(review_id)
      core_review.review_submission_review_id_set(review, review_id)
      review_save(screen)
    end,
  }, nil, function(err, result, failure)
    if err then
      if M.state_submit_failed(state, failure) then
        review_save(screen)
      end
      callback(err)
      return
    end
    ---@cast result fathom.SubmitResult
    core_review.review_submission_finish(review, result.review_id)
    review.submission.plan = nil
    review_save(screen)
    callback(nil)
  end)
end

---Submit the review to GitHub (submit steps 0 to 6): read the PR's diff at
---the commit submitted against, place every draft, then github_submit. An
---interrupted submit goes on with the plan it recorded; github.submit checks
---GitHub for it before sending anything again. `callback(err)` on the main
---loop.
---@param screen fathom.FinishScreen
---@param callback fun(err: string|nil)
---@param base_diff string|nil see M.state_submit_plan
local function github_send_placed(screen, callback, base_diff)
  local state, session = screen.state, screen.session
  local review = state.review
  if review.submission and review.submission.state == "done" then
    local lacks = review.submission.lacks
    callback("this review was already submitted to GitHub" .. (lacks and (", but " .. lacks) or "") .. "; <leader>x archives it")
    return
  end
  if not screen.persistable then
    callback("cannot record the submit: the review has no owner/name repo or commit")
    return
  end
  if github.submit_running(session.repo.slug, session.number) then
    -- Before anything is saved: the running one keeps the record.
    callback(string.format("a submit of #%d is already running; wait for it to finish", session.number))
    return
  end
  -- For as long as it runs: two Neovims resuming one submit would both post.
  local path = core_review.review_path(review)
  local release, claim_err = require("fathom.core.storage").claim_take(path or "")
  if not path or not release then
    callback(string.format("could not start a submit of #%d: %s", session.number, claim_err or "the review has no file"))
    return
  end
  local answer = callback
  callback = function(err)
    release()
    answer(err)
  end
  local resumed = M.state_submit_resumed(state)
  if resumed then
    github_submit(screen, resumed, callback)
    return
  end
  -- Read again: what the screen showed may be from before a push.
  unpushed_read(screen, function(unpushed_err, unpushed)
    if unpushed_err then
      callback(unpushed_err)
      return
    end
    state.unpushed = unpushed
    local commit = unpushed and unpushed.plan.commit or review.commit
    git.diff_text(session.worktree, session.base_pr or session.base, commit, { merge_base = true }, function(diff_err, diff)
      if diff_err then
        callback("could not read the PR's diff: " .. diff_err)
        return
      end
      local plan, plan_err = M.state_submit_plan(state, diff, base_diff)
      if not plan then
        callback(plan_err)
        return
      end
      github_submit(screen, plan, callback)
    end)
  end)
end

---github_send_placed, after reading how the old side on screen differs from
---GitHub's when a merged PR is compared against one of its commits.
---@param screen fathom.FinishScreen
---@param callback fun(err: string|nil)
local function github_send(screen, callback)
  local session = screen.session
  local shown, whole = session.base_shown, session.base_pr
  -- The base the drafts' lines are on. It is not the one on screen when an
  -- interrupted submit, whose drafts are frozen, is resumed with another.
  local base_saved = screen.state.review.base
  if shown and require("fathom.pr_base").is_commit(base_saved) then
    shown = base_saved
  end
  if not shown or not whole or shown == whole or M.state_submit_resumed(screen.state) then
    github_send_placed(screen, callback)
    return
  end
  git.diff_text(session.worktree, shown, whole, nil, function(err, base_diff)
    if err then
      callback("could not read the PR's base: " .. err)
      return
    end
    github_send_placed(screen, callback, base_diff)
  end)
end

---Turn the spinners while something is on its way.
---@param screen fathom.FinishScreen
local function timer_start(screen)
  if screen.timer then
    return
  end
  screen.timer = vim.uv.new_timer()
  screen.timer:start(80, 80, vim.schedule_wrap(function()
    if not screen_busy(screen) then
      return
    end
    screen.frame_count = screen.frame_count + 1
    draw(screen)
  end))
end

---@param screen fathom.FinishScreen
local function send(screen)
  local state = screen.state
  local entries = M.state_send_begin(state)
  if not entries then
    local blocked = M.state_blocker(state)
    if blocked and not state.sending then
      notify(blocked, vim.log.levels.WARN)
    end
    draw(screen)
    return
  end
  vim.bo[screen.frame.list_buf].modifiable = false
  if screen.unsaved then
    review_save(screen)
  end
  local markdown = agent.review_export(agent.review_on_disk(state.review, screen.session))
  screen.frame_count = 0
  timer_start(screen)
  draw(screen)
  -- Copy first entries: the loop below may settle and end the round.
  local ids = vim.tbl_map(function(entry)
    return entry.id
  end, entries)
  for _, id in ipairs(ids) do
    if id == "github" then
      github_send(screen, function(err)
        settle(screen, "github", err)
      end)
    elseif id == "prompt" then
      local _, err = agent.agent_prompt_write(screen.prompt or {}, markdown)
      settle(screen, "prompt", err)
    elseif id == "clipboard" then
      settle(screen, "clipboard", M.clipboard_copy(markdown))
    end
  end
end

---Where an issue links a draft whose commit is not on GitHub: the draft
---carried to the PR head (the local refs/fathom/<remote>/pr/<n>), or whether its file is
---there. `callback(nil)` when the commit is on GitHub (the PR head has it),
---for old-side lines (they are on the base) and for replies. Local git only.
---@param worktree string
---@param pr_ref string e.g. origin/pr/18
---@param draft fathom.Draft
---@param callback fun(unpushed: fathom.IssueUnpushed|nil)
function M.issue_unpushed(worktree, pr_ref, draft, callback)
  local anchor = draft.anchor
  if not anchor or anchor.side == "LEFT" or type(anchor.commit) ~= "string" or anchor.commit == "" then
    callback(nil)
    return
  end
  git.git_run(worktree, { "rev-list", "--count", pr_ref .. ".." .. anchor.commit }, nil, function(count_err, stdout)
    local count = tonumber(vim.trim(stdout or ""))
    if count_err or not count or count < 1 then
      callback(nil)
      return
    end
    git.rev_parse(worktree, pr_ref, function(head_err, pr_head)
      if head_err or not pr_head then
        callback(nil)
        return
      end
      git.diff_text(worktree, anchor.commit, pr_head, nil, function(diff_err, diff)
        if diff_err then
          callback({ commit = pr_head, file = false })
          return
        end
        local carried = core_review.review_unpushed_plan({ drafts = { draft } }, diff, pr_head)
        local placement = carried and carried.by_id[draft.id]
        if placement and placement.kind == "carried" and placement.anchor then
          callback({ commit = pr_head, anchor = placement.anchor, file = true })
          return
        end
        git.git_run(worktree, { "cat-file", "-e", pr_head .. ":" .. anchor.path }, nil, function(missing)
          callback({ commit = pr_head, file = missing == nil })
        end)
      end)
    end)
  end)
end

---Make the draft under the cursor into a GitHub issue at once (<leader>i): it is
---marked "creating issue" until GitHub answers; then it leaves the review
---and is listed as "issue #N", or stays marked with the reason for another
---try. Only in a PR review.
---@param screen fathom.FinishScreen
local function issue_create(screen)
  local state, session = screen.state, screen.session
  if not screen_is_pr(screen) then
    notify("Issues are made from a pull request review", vim.log.levels.WARN)
    return
  end
  local draft = draft_under_cursor(screen)
  if not draft then
    return
  end
  local begun, err = M.state_issue_begin(state, draft.id)
  if not begun then
    notify("Could not create an issue: " .. tostring(err), vim.log.levels.WARN)
    return
  end
  local snapshot = session.snapshot or {}
  local old_commit = nil
  if draft.anchor and draft.anchor.side == "LEFT" then
    old_commit = old_revision(screen)
  end
  local url = type(snapshot.url) == "string" and snapshot.url ~= "" and snapshot.url or nil
  timer_start(screen)
  draw(screen)
  local id = draft.id
  local pr_ref = require("fathom.pr_branch").head_ref(session.repo.remote or "origin", session.number)
  M.issue_unpushed(session.worktree, pr_ref, draft, function(unpushed)
    local host = github.slug_host(session.repo.slug)
    local issue = M.issue_text(draft, {
      slug = session.repo.name or session.repo.slug,
      number = session.number,
      host = url and url:match("^(https?://[^/]+)/") or (host and "https://" .. host) or nil,
      old_commit = old_commit,
      pr_url = url,
      unpushed = unpushed,
    })
    github.issue_create({
      slug = session.repo.slug,
      repository_id = snapshot.repo_id,
      title = issue.title,
      body = issue.body,
    }, nil, function(create_err, created)
      local function land()
        local left = M.state_issue_settle(state, id, create_err, created)
        if left then
          if frame.frame_is_open(screen.frame) then
            -- The issue exists now: undo must not bring the draft back.
            list_draft_remove(screen, id, false)
          end
          -- Nor may a yanked heading.
          screen.headings[id] = nil
          review_save(screen)
        end
        if not screen_busy(screen) then
          timer_stop(screen)
        end
        draw(screen)
      end
      if created and not create_err then
        notify(string.format("Created issue #%d from the draft on %s", created.number, draft_describe(draft)))
      elseif not frame.frame_is_open(screen.frame) then
        notify("Could not create the issue; the comment is kept: " .. tostring(create_err), vim.log.levels.ERROR)
      end
      -- Taking the comment away under someone's insert mode would put the
      -- rest of their typing into the next one.
      local under_cursor = frame.frame_is_open(screen.frame)
        and vim.api.nvim_get_current_win() == screen.frame.list_win
        and vim.api.nvim_get_mode().mode:match("^[iR]")
        and (state.review.drafts[state.cursor] or {}).id == id
      if under_cursor then
        table.insert(screen.after_insert, land)
        return
      end
      land()
    end)
  end)
end

---Close the screen and show a draft in the diff.
---@param screen fathom.FinishScreen
local function draft_open(screen)
  local draft = draft_under_cursor(screen)
  if not draft or not draft.anchor then
    return
  end
  close(screen)
  local session = screen.session
  if not vim.api.nvim_tabpage_is_valid(session.tab) then
    return
  end
  vim.api.nvim_set_current_tabpage(session.tab)
  local anchor = draft.anchor
  local diff_tab = require("fathom.diff_tab")
  local explorer = diff_tab.explorer(session.tab)
  if explorer then
    local ok, tree = pcall(require, "codediff.ui.explorer.tree")
    local file_data = nil
    for _, node in ipairs(ok and tree.get_all_files(explorer.tree) or {}) do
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
  end
  vim.defer_fn(function()
    local lifecycle_ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
    if lifecycle_ok then
      local original_win, modified_win = lifecycle.get_windows(session.tab)
      local win = anchor.side == "LEFT" and original_win or modified_win
      if win and vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_set_current_win(win)
      end
    end
    require("fathom.drafts").cursor_to_draft(draft)
  end, 100)
end

---Move the draft under the cursor, or the one GitHub refused, into the body.
---@param screen fathom.FinishScreen
local function draft_to_body(screen)
  local state = screen.state
  local draft = M.state_body_target(state) or draft_under_cursor(screen)
  if not draft then
    return
  end
  local moved, err = M.state_draft_body_move(state, draft.id)
  if not moved then
    notify("Could not move the draft into the body: " .. tostring(err), vim.log.levels.WARN)
    return
  end
  -- While a submit is recorded the drafts are frozen: undo cannot put it back.
  list_draft_remove(screen, draft.id, state.review.submission == nil, state.review.body)
  review_save(screen)
  draw(screen)
end

---Close the screen to put a draft on another line of the diff.
---@param screen fathom.FinishScreen
local function draft_move(screen)
  local state = screen.state
  local draft = draft_under_cursor(screen)
  if not draft or not draft.anchor or state.sending then
    return
  end
  if state.review.submission then
    notify("The review is being submitted; drafts are frozen", vim.log.levels.WARN)
    return
  end
  screen.session.move_pending = { id = draft.id }
  draft_open(screen)
  local keys = (require("fathom.config").get().keymaps or {}).move_draft
  local key = type(keys) == "string" and keys ~= "" and (keys .. " or ") or ""
  notify("Put the cursor on the draft's new line, then " .. key .. ":Fathom move")
end

---@param screen fathom.FinishScreen
local function pause(screen)
  if screen.state.sending then
    return
  end
  if M.state_issue_busy(screen.state) then
    notify("Creating an issue; wait for GitHub to answer", vim.log.levels.WARN)
    return
  end
  close(screen)
  session_pause(screen.session)
end

---@param screen fathom.FinishScreen
local function archive(screen)
  local state = screen.state
  if state.sending then
    return
  end
  local blocked = M.state_archive_blocker(state)
  if blocked then
    notify(blocked, vim.log.levels.WARN)
    return
  end
  local count = #state.review.drafts
  local message = string.format("Archived %d draft%s of %s", count, count == 1 and "" or "s", session_name(screen.session))
  if not review_archive(screen) then
    return
  end
  round_end(screen, message)
end

---The screen's keys, by section, for the maps and for <leader>?.
---@param screen fathom.FinishScreen
---@return { title: string, keys: { key: string, desc: string, fn: fun()|nil, hidden: boolean|nil }[] }[] keys without `fn` are Vim's own
local function key_sections(screen)
  local state = screen.state
  local is_pr = screen_is_pr(screen)
  local decide, send_to = {}, {}
  for _, decision in ipairs(M.DECISIONS) do
    table.insert(decide, {
      key = "<leader>" .. decision.key,
      desc = decision.label,
      fn = function()
        if M.state_decide(state, decision.id) then
          review_save(screen)
        end
        draw(screen)
      end,
    })
  end
  for _, destination in ipairs(M.DESTINATIONS) do
    if M.state_offers(state, destination.id) then
      table.insert(send_to, {
        key = "<leader>" .. destination.key,
        desc = "Send to: " .. destination.label .. " on or off",
        fn = function()
          M.state_toggle(state, destination.id)
          draw(screen)
        end,
      })
    else
      -- Mapped all the same: unmapped, the key after <leader> would edit the text.
      table.insert(send_to, {
        key = "<leader>" .. destination.key,
        desc = destination.label .. " is not offered here",
        hidden = true,
        fn = function()
          notify(destination.id == "github" and "A local review has no pull request to send to" or "Not opened from an agent's prompt", vim.log.levels.WARN)
        end,
      })
    end
  end
  local comment = {
    { key = "dd", desc = "On its heading: delete it, to the archive (u undoes)" },
    { key = "za", desc = "Fold it" },
    { key = "<leader>o", desc = "Open it in the diff", fn = function()
      draft_open(screen)
    end },
    { key = "<leader>m", desc = "Move it to another line", fn = function()
      draft_move(screen)
    end },
    { key = "<leader>b", desc = "Move it into the review body", fn = function()
      draft_to_body(screen)
    end },
  }
  table.insert(comment, { key = "<leader>i", desc = "Make it a GitHub issue", hidden = not is_pr, fn = function()
    issue_create(screen)
  end })
  return {
    { title = "Review", keys = vim.list_extend(vim.list_extend(decide, send_to), {
      { key = "<leader>d", desc = "Show the PR's description and conversation", hidden = not is_pr, fn = function()
        if not is_pr then
          notify("A local review has no pull request to show", vim.log.levels.WARN)
          return
        end
        require("fathom.ui.overview").open()
      end },
      { key = "<leader><CR>", desc = "Send", fn = function()
        send(screen)
      end },
    }) },
    { title = "Comment under the cursor", keys = comment },
    { title = "Leave", keys = {
      { key = ":q", desc = "Back to the diff; edits are kept" },
      { key = "<leader>q", desc = "Pause the review, keeping everything", fn = function()
        pause(screen)
      end },
      { key = "<leader>x", desc = "Archive the comments and end the review", fn = function()
        archive(screen)
      end },
    } },
  }
end

---The key list's lines.
---@param sections { title: string, keys: { key: string, desc: string }[] }[]
---@return string[]
local function help_lines(sections)
  local help = require("fathom.ui.help")
  local width = 0
  for _, section in ipairs(sections) do
    section.keys = vim.tbl_filter(function(entry)
      return not entry.hidden
    end, section.keys)
    for _, entry in ipairs(section.keys) do
      width = math.max(width, #entry.key)
    end
  end
  local lines = {}
  for _, section in ipairs(sections) do
    help.section_append(lines, section.title, section.keys, width)
  end
  table.insert(lines, "")
  return lines
end

---@param screen fathom.FinishScreen
local function keys_setup(screen)
  local buf = screen.frame.list_buf
  local sections = key_sections(screen)
  local function map(lhs, fn, desc)
    vim.keymap.set({ "n", "x" }, lhs, function()
      if vim.api.nvim_get_mode().mode ~= "n" then
        vim.cmd.normal({ "\27", bang = true }) -- out of visual mode first
      end
      fn()
    end, { buffer = buf, nowait = true, desc = desc })
  end
  for _, section in ipairs(sections) do
    for _, entry in ipairs(section.keys) do
      if entry.fn then
        map(entry.key, entry.fn, entry.desc)
      end
    end
  end
  map("<leader>?", function()
    require("fathom.ui.help").toggle(help_lines(sections), "Finish review")
  end, "Show these keys")
end

---Fold level of a list line: each draft folds under its heading.
---@param row integer 1-based
---@return string|integer
function M.fold_level(row)
  if row == 1 then
    return 0
  end
  return finish_list.heading_id(vim.fn.getline(row)) and ">1" or "="
end

---A folded draft: its heading and the first line of its text.
---@return { [1]: string, [2]: string|nil }[]
function M.fold_text()
  local lines = vim.api.nvim_buf_get_lines(0, vim.v.foldstart - 1, vim.v.foldend, false)
  local _, size = finish_list.heading_id(lines[1])
  local chunks = label_chunks(lines[1]:sub((size or 0) + 1))
  table.insert(chunks, { "  " .. line_first(table.concat(vim.list_slice(lines, 2), "\n")), "FathomMuted" })
  return chunks
end

---@param screen fathom.FinishScreen
local function after_insert_run(screen)
  local waiting = screen.after_insert
  screen.after_insert = {}
  for _, fn in ipairs(waiting) do
    fn()
  end
end

---Make the list a normal buffer to write in, read into the review as it changes.
---@param screen fathom.FinishScreen
local function list_setup(screen)
  local buf, win = screen.frame.list_buf, screen.frame.list_win
  for _, draft in ipairs(screen.state.review.drafts) do
    screen.headings[draft.id] = finish_list.heading(draft.id, M.draft_label(screen.state, draft))
  end
  -- acwrite: :w saves the review, and :wq works.
  vim.bo[buf].buftype = "acwrite"
  pcall(vim.api.nvim_buf_set_name, buf, "fathom://finish/" .. (screen.session.number or "local"))
  vim.bo[buf].modifiable = true
  list_write(screen, finish_list.compose(M.state_blocks(screen.state), screen.headings), false)

  local wo = vim.wo[win]
  wo.winfixbuf = true -- :b and :e other would leave the box around another buffer
  wo.wrap, wo.linebreak, wo.breakindent = true, true, true
  wo.list, wo.colorcolumn = false, ""
  wo.fillchars = "eob: ,fold: "
  wo.statuscolumn = frame.spaces(PAD)
  wo.conceallevel, wo.concealcursor = 2, "nvic"
  wo.foldmethod, wo.foldlevel, wo.foldenable = "expr", 99, true
  wo.foldexpr = "v:lua.require'fathom.ui.finish'.fold_level(v:lnum)"
  wo.foldtext = "v:lua.require'fathom.ui.finish'.fold_text()"

  local function on(events, fn)
    vim.api.nvim_create_autocmd(events, { buffer = buf, callback = fn })
  end
  on({ "TextChanged", "TextChangedI", "TextChangedP" }, function()
    list_sync(screen)
  end)
  local row_last = 1
  on({ "CursorMoved", "CursorMovedI" }, function(event)
    if event.event == "CursorMovedI" then
      -- Before TextChangedI: an edit that reached a heading is undone first.
      -- An edit that ends on one (backspace) goes on under it, not above.
      local changed = list_sync(screen)
      cursor_off_heading(screen, not changed and row_last or nil)
    end
    row_last = vim.api.nvim_win_get_cursor(0)[1]
    cursor_read(screen)
  end)
  on("InsertEnter", function()
    for _, draft in ipairs(screen.state.review.drafts) do
      if not screen.state.empty[draft.id] then
        screen.state.text_before[draft.id] = draft.body
      end
    end
    -- i, a or A on a heading writes in the comment's text.
    local row = vim.api.nvim_win_get_cursor(0)[1]
    if finish_list.heading_id(vim.api.nvim_get_current_line()) then
      vim.v.char = "x" -- keep Vim from putting the cursor back
      vim.api.nvim_win_set_cursor(0, { finish_list.text_row(screen.lines, row), 0 })
    end
  end)
  -- ModeChanged, not InsertLeave: <C-c> skips that one.
  vim.api.nvim_create_autocmd("ModeChanged", {
    group = screen.frame.augroup,
    pattern = "*:n",
    callback = function()
      if vim.api.nvim_get_current_buf() ~= buf then
        return
      end
      after_insert_run(screen)
      if screen.unsaved then
        review_save(screen)
      end
    end,
  })
  -- Back from the diff, where comments may have been added.
  on("WinEnter", function()
    local path = core_review.review_path(screen.state.review)
    if not screen.state.sending and path and vim.uv.fs_stat(path) then
      review_save(screen)
    end
  end)
  -- :e, which would leave the buffer empty.
  on("BufReadCmd", function()
    list_rebuild(screen)
  end)
  on("BufWriteCmd", function()
    list_sync(screen)
    review_save(screen)
  end)
end

---Check, in the background, whether the review's commit has commits the PR
---head on GitHub (the local refs/fathom/<remote>/pr/<n>) does not, and if so plan where
---each draft goes when submitted against the PR head. Local git only; the
---screen is drawn already and redraws when the answer lands. Never blocks.
---@param screen fathom.FinishScreen
local function unpushed_detect(screen)
  if not screen_is_pr(screen) then
    return
  end
  unpushed_read(screen, function(err, unpushed)
    if err or not unpushed or current ~= screen then
      return
    end
    if M.state_unpushed_set(screen.state, unpushed) then
      draw(screen)
    end
  end)
end

---The buffer :Fathom was called from, as a prompt target, when it is
---detected as an agent's prompt; nil otherwise (the destination is hidden).
---@param session table
---@return fathom.PromptTarget|nil
---@return string|nil agent
local function prompt_target(session)
  local buf = session.prompt_buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if vim.bo[buf].buftype ~= "" or name == "" then
    return nil
  end
  local detected = agent.agent_detect(name)
  if not detected then
    return nil
  end
  return { buf = buf, path = name }, detected
end

---What the header names: the commit (or "working tree") and the branch.
---@param session table
---@param review fathom.Review
---@return fathom.FinishHeaderInfo
local function header_info(session, review)
  if session.kind ~= "local" then
    return {
      number = session.number,
      title = session.title or "",
      repo = session.repo.slug,
      commit = session.pr_oid or "",
      branch = session.head or "",
    }
  end
  local worktree = review.commit == require("fathom.review_local").WORKTREE
  return {
    number = nil,
    title = session.title or "",
    repo = session.repo.name or session.repo.slug,
    commit = worktree and "working tree" or review.commit,
    branch = session.target.key or "",
  }
end

---Show a screen in a box of its own: a new one, or one that was closed while
---it was sending or making an issue, whose answers it still gets.
---@param screen fathom.FinishScreen
local function screen_show(screen)
  local footer = {
    { " :q", "FathomKey" }, { " back   ", "FathomMuted" },
    { "<leader>?", "FathomKey" }, { " all keys ", "FathomMuted" },
  }
  if screen_is_pr(screen) then
    footer = vim.list_extend({ { " <leader>d", "FathomKey" }, { " PR text  ", "FathomMuted" } }, footer)
  end
  screen.frame = frame.frame_open({
    title = "Finish review",
    width = M.WIDTH,
    list_height_min = M.LIST_HEIGHT_MIN,
    footer = footer,
    on_resize = function()
      draw(screen)
    end,
    on_close = function()
      timer_stop(screen)
      if current == screen then
        current = nil
      end
      after_insert_run(screen)
      if screen.unsaved then
        review_save(screen)
      end
      -- Drafts may have changed here (deleted, moved to the body, made issues).
      vim.schedule(function()
        pcall(function()
          require("fathom.ui.signs").refresh()
        end)
      end)
    end,
  })
  vim.bo[screen.frame.list_buf].filetype = "fathom_finish"
  current = screen
  list_setup(screen)
  keys_setup(screen)
  if screen_busy(screen) then
    vim.bo[screen.frame.list_buf].modifiable = screen.state.sending == nil
    timer_start(screen)
  end
  draw(screen)
end

---Open the finish screen for a review session: a PR's, or a local one
---(GitHub hidden). The drafts come from the review file only.
---@param session table
function M.open(session)
  if current and frame.frame_is_open(current.frame) then
    vim.api.nvim_set_current_win(current.frame.list_win)
    return
  end
  local before = session.finish_screen
  if before and screen_busy(before) then
    -- One review, one send: the running one, not a second screen beside it.
    if not before.state.sending then
      review_save(before)
    end
    screen_show(before)
    return
  end
  local drafts = require("fathom.drafts")
  local review, review_err = drafts.review_load_or_new(drafts.target_of(session))
  if not review then
    notify("Could not read the review, so it is left as it is: " .. tostring(review_err), vim.log.levels.ERROR)
    return
  end
  local is_pr = session.kind ~= "local"
  local snapshot = is_pr and type(session.snapshot) == "table" and session.snapshot or {}
  local prompt, prompt_agent = prompt_target(session)
  local state = M.state_new({
    review = review,
    has_prompt = prompt ~= nil,
    has_github = is_pr,
    agent = prompt_agent,
    threads = snapshot.threads,
    own_pr = type(snapshot.viewer) == "string" and snapshot.viewer ~= "" and snapshot.viewer == snapshot.author,
  })

  frame.highlights_setup()
  ---@type fathom.FinishScreen
  local screen = {
    state = state,
    session = session,
    info = header_info(session, review),
    lines = {},
    headings = {},
    unsaved = false,
    save_failed = false,
    history = {},
    after_insert = {},
    persistable = true,
    prompt = prompt,
    frame_count = 0,
    code_cache = {},
  }
  session.finish_screen = screen
  screen_show(screen)
  unpushed_detect(screen)
end

return M
