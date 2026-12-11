-- The finish screen (:wq in a review): one box of two windows, a pinned
-- header and a scrolling list. The header says what is reviewed, the
-- decision, where it goes, and the send line that turns into the status
-- while sending. The list has the review body, then the drafts.
--
-- The state functions (state_*) are plain data in, data out, and tested
-- directly; the rest draws them and runs the destinations. Nothing here
-- waits on the network: GitHub reports through a callback.
local M = {}

local frame = require("fathom.ui.frame")
local agent = require("fathom.agent")
local git = require("fathom.git")
local github = require("fathom.github")
local core_review = require("fathom.core.review")

M.WIDTH = 84
M.CLOSE_DELAY_MS = 600
M.SNIPPET_LINES_MAX = 20
M.ISSUE_TITLE_MAX = 120

local PAD = 2
local TYPE_COL = 12 -- type column width
local TEXT_COL = PAD + TYPE_COL -- where paths and draft text start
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
---@field needs string what the blocker says it needs

---@type fathom.FinishDecision[]
M.DECISIONS = {
  { id = "comment", key = "c", label = "Comment", pill = "FathomPillComment", verb = "comment on GitHub", done = "commented on GitHub", needs = "Commenting" },
  { id = "changes", key = "r", label = "Request changes", pill = "FathomPillChanges", verb = "request changes on GitHub", done = "requested changes on GitHub", needs = "Requesting changes" },
  { id = "approve", key = "a", label = "Approve", pill = "FathomPillApprove", verb = "approve on GitHub", done = "approved on GitHub", needs = "Approving" },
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
---@field agent string|nil the detected agent; nil when unknown
---@field send table<string, boolean> destinations switched on
---@field cursor integer 0 is the review body; 1.. the drafts
---@field expanded table<integer, boolean>
---@field sending fathom.FinishSending[]|nil while sending, and after a success
---@field failed { verbs: string[], errors: string[] }|nil after a failed send
---@field prompt_written boolean the export is in the prompt; quit after the round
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

---@param opts { review: fathom.Review, has_prompt: boolean|nil, agent: string|nil, threads: table[]|nil }
---@return fathom.FinishState
function M.state_new(opts)
  local has_prompt = opts.has_prompt == true
  local drafts = #opts.review.drafts
  local threads = {}
  for _, thread in ipairs(type(opts.threads) == "table" and opts.threads or {}) do
    if type(thread) == "table" and type(thread.id) == "string" then
      threads[thread.id] = thread
    end
  end
  return {
    review = opts.review,
    has_prompt = has_prompt,
    agent = opts.agent,
    send = { prompt = has_prompt, github = not has_prompt, clipboard = false },
    cursor = drafts > 0 and 1 or 0,
    expanded = drafts > 0 and { [1] = true } or {},
    sending = nil,
    failed = nil,
    prompt_written = false,
    issues = {},
    issued = {},
    threads = threads,
  }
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

---Destinations that are on, in header order.
---@param state fathom.FinishState
---@return fathom.FinishDestination[]
function M.state_destinations(state)
  local out = {}
  for _, destination in ipairs(M.DESTINATIONS) do
    if state.send[destination.id] and (destination.id ~= "prompt" or state.has_prompt) then
      table.insert(out, destination)
    end
  end
  return out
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

---Why Enter cannot send now; nil when it can.
---@param state fathom.FinishState
---@return string|nil
function M.state_blocker(state)
  local destinations = M.state_destinations(state)
  if #destinations == 0 then
    return state.has_prompt and "Choose where it goes: p, g or y" or "Choose where it goes: g or y"
  end
  if M.state_issue_busy(state) then
    return "Creating an issue; wait for GitHub to answer"
  end
  local outdated = M.state_outdated_count(state)
  if state.send.github and outdated > 0 then
    return string.format(
      "%d outdated draft%s GitHub: m moves to a line, b to the body, D deletes",
      outdated,
      outdated == 1 and " blocks" or "s block"
    )
  end
  if state_has_content(state) then
    return nil
  end
  if state.send.github and state.review.decision ~= "approve" then
    return decision_of(state.review.decision).needs .. " needs a review body or a comment"
  end
  for _, destination in ipairs(destinations) do
    if destination.id ~= "github" then
      return "Nothing to send yet: write a review body (e) or add comments"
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
  local moved = M.state_body_count(state)
  if moved == 0 then
    return sentence
  end
  return sentence .. string.format(" (%d draft%s to the body)", moved, moved == 1 and " moves" or "s move")
end

---Record what the unpushed-commit check found; nil or a count of 0 clears it.
---Ignored while sending, so a send's statuses keep the words they started with.
---@param state fathom.FinishState
---@param unpushed fathom.FinishUnpushed|nil
---@return boolean changed
function M.state_unpushed_set(state, unpushed)
  if state.sending then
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
---@return fathom.SubmitPlan|nil
---@return string|nil err
function M.state_submit_plan(state, pr_diff)
  return core_review.review_submit_plan(state.review, pr_diff, state.unpushed and state.unpushed.plan or nil)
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
  if id == "prompt" and not state.has_prompt then
    return false
  end
  if state.send[id] == nil then
    return false
  end
  state.send[id] = not state.send[id]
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
  return core_review.review_decision_set(state.review, id) == true
end

---@param state fathom.FinishState
---@param delta integer
function M.state_cursor_move(state, delta)
  state.cursor = math.max(0, math.min(#state.review.drafts, state.cursor + delta))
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

---The draft `b` moves into the review body: the one under the cursor, unless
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
---stays in range and the expanded rows reset.
---@param state fathom.FinishState
---@param id string
local function state_draft_forget(state, id)
  if state.refused then
    state.refused[id] = nil
    if not next(state.refused) then
      state.refused = nil
    end
  end
  state.expanded = {}
  state.cursor = math.max(0, math.min(state.cursor, #state.review.drafts))
end

---Move a draft into the review body (b). Refused while sending, and while a
---submit is interrupted unless GitHub refused this draft (it was never
---posted). The caller drops it from the comment store when it came from
---there.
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
  local refused = state.refused ~= nil and state.refused[id] ~= nil
  local entry, err = core_review.review_draft_to_body(state.review, id, { refused = refused })
  if not entry then
    return nil, err
  end
  state_draft_forget(state, id)
  return draft
end

---Why D cannot delete the draft now; nil when it can. Asked before the draft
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
  return nil
end

---Delete a draft (D). Refused while sending or while a submit is recorded.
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

---Why `x` cannot archive now; nil when it can. Archiving while a submit is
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
    return "A submit to GitHub was interrupted: resume it (Enter) or finish it on GitHub before archiving"
  end
  return nil
end

---A submit that failed: forget a create GitHub definitely refused, and the
---whole submission record when nothing reached GitHub (no review id, no
---create sent), which unlocks the drafts. Remembers the drafts GitHub
---refused. Returns true when the submission record changed.
---@param state fathom.FinishState
---@param failure fathom.SubmitFailure|nil
---@return boolean changed
function M.state_submit_failed(state, failure)
  state.refused = failure and failure.refused and next(failure.refused) and vim.deepcopy(failure.refused) or nil
  local submission = state.review.submission
  if type(submission) ~= "table" or submission.state ~= "submitting" then
    return false
  end
  if failure and failure.create_refused then
    submission.create_sent = nil
  end
  if not submission.review_id and not submission.create_sent then
    core_review.review_submission_clear(state.review)
  end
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

---Start making a draft into an issue (I). Refused while sending, while a
---submit is recorded (drafts are frozen), and while this draft is already
---on its way.
---@param state fathom.FinishState
---@param id string
---@return fathom.Draft|nil
---@return string|nil err
function M.state_issue_begin(state, id)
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
  state.issues[id] = { status = "posting" }
  return draft
end

---Record what GitHub said to an issue. On success the draft leaves the review
---and is listed as the issue; on failure it stays, marked, for another try.
---@param state fathom.FinishState
---@param id string
---@param err string|nil
---@param issue fathom.CreatedIssue|nil
---@return fathom.Draft|nil draft the draft that left the review (the caller drops it from the comment store)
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

-- Drafts from the existing comment store --------------------------------------

---Is `draft` a usable draft read from a review file?
---@param draft any
---@return boolean
local function core_draft_usable(draft)
  if type(draft) ~= "table" or type(draft.id) ~= "string" or draft.id == "" then
    return false
  end
  if not core_review.DRAFT_TYPES[draft.type] or type(draft.body) ~= "string" or vim.trim(draft.body) == "" then
    return false
  end
  if draft.anchor ~= nil then
    return core_review.anchor_validate(draft.anchor) == true
  end
  return type(draft.reply_to) == "string" and draft.reply_to ~= ""
end

---A core review for a PR session: drafts adapted from the comment store
---(marked `source = "store"`, with the comment's id as `store_id`), then the
---drafts only the review file can hold (replies) from `saved`. Body and
---decision come from `saved` (the review last saved for this PR) when there
---is one. Comments without text are left out; a comment whose lines are not
---usable becomes a file-level draft. A comment marked outdated stays
---outdated.
---@param session { repo: { slug: string }, number: integer, pr_oid: string|nil, head: string|nil, base: string|nil }
---@param comments Comment[]
---@param saved fathom.Review|nil
---@return fathom.Review review
---@return boolean persistable false when the review cannot be saved (no usable repo or commit)
function M.review_from_comments(session, comments, saved)
  local commit = (session.pr_oid and session.pr_oid ~= "") and session.pr_oid or "unknown"
  local persistable = true
  local review = core_review.review_new({
    repo = session.repo.slug,
    pr = session.number,
    commit = commit,
    base = session.base,
    head = session.head,
  })
  if not review then
    persistable = false
    review = {
      kind = "pr",
      repo = session.repo.slug,
      pr = session.number,
      commit = commit,
      base = session.base,
      head = session.head,
      body = "",
      decision = "comment",
      drafts = {},
      draft_id_next = 1,
      created = os.time(),
      updated = os.time(),
    }
  end
  if type(saved) == "table" then
    if type(saved.body) == "string" then
      review.body = saved.body
    end
    if core_review.DECISIONS[saved.decision] then
      review.decision = saved.decision
    end
  end

  -- The review file's drafts first, for their ids; they are listed last.
  local ids = {}
  local core_drafts = {}
  local saved_drafts = type(saved) == "table" and type(saved.drafts) == "table" and saved.drafts or {}
  local id_next = type(saved) == "table" and tonumber(saved.draft_id_next) or 1
  id_next = math.max(1, math.floor(id_next or 1))
  for _, draft in ipairs(saved_drafts) do
    if core_draft_usable(draft) and not ids[draft.id] then
      local copy = vim.deepcopy(draft)
      copy.source, copy.store_id = nil, nil
      ids[copy.id] = true
      table.insert(core_drafts, copy)
      local number = tonumber(copy.id:match("^d(%d+)$"))
      if number and number >= id_next then
        id_next = number + 1
      end
    end
  end

  local now = os.time()
  for _, comment in ipairs(comments or {}) do
    local text = type(comment.text) == "string" and comment.text or ""
    local path = type(comment.file) == "string" and comment.file or ""
    if vim.trim(text) ~= "" and path ~= "" then
      local draft_type = core_review.DRAFT_TYPES[comment.type] and comment.type or "note"
      local anchor = { commit = commit, path = path }
      local line = tonumber(comment.line)
      if line and line >= 1 then
        anchor.side = comment.side == "old" and "LEFT" or "RIGHT"
        anchor.line = math.floor(line)
        local line_end = tonumber(comment.line_end)
        if line_end and line_end > anchor.line then
          anchor.line_end = math.floor(line_end)
        end
      end
      if not core_review.anchor_validate(anchor) then
        anchor = { commit = commit, path = path }
      end
      local store_id = type(comment.id) == "string" and comment.id ~= "" and comment.id or nil
      local id = store_id
      if not id or ids[id] then
        id = "d" .. id_next
        id_next = id_next + 1
      end
      ids[id] = true
      local created = tonumber(comment.created_at) or now
      table.insert(review.drafts, {
        id = id,
        type = draft_type,
        anchor = anchor,
        body = text,
        created = created,
        updated = created,
        outdated = comment.outdated == true or nil,
        source = "store",
        store_id = store_id,
      })
    end
  end
  vim.list_extend(review.drafts, core_drafts)
  review.draft_id_next = id_next
  -- An interrupted (or unrecorded-as-archived) submit comes back with the
  -- review, after the drafts, which it freezes (rule 5).
  if type(saved) == "table" and type(saved.submission) == "table" then
    local state = saved.submission.state
    if state == "submitting" or state == "done" then
      review.submission = vim.deepcopy(saved.submission)
    end
  end
  return review, persistable
end

---The review as the review file keeps it: without the drafts that live in
---the comment store.
---@param review fathom.Review
---@return fathom.Review
function M.review_for_file(review)
  local copy = vim.deepcopy(review)
  copy.drafts = vim.tbl_filter(function(draft)
    return draft.source ~= "store"
  end, copy.drafts)
  return copy
end

---Write the store drafts' anchors and outdated marks back to the comment
---store (after moving the review forward). Only comments that changed are
---written.
---@param review fathom.Review
---@param store table the comment store module
---@return integer written
function M.review_store_apply(review, store)
  local written = 0
  for _, draft in ipairs(review.drafts) do
    local comment = draft.source == "store" and draft.store_id and store.get(draft.store_id) or nil
    if comment and draft.anchor then
      local anchor = draft.anchor
      local fields = {
        file = anchor.path,
        line = anchor.line or 0,
        line_end = anchor.line_end,
        side = anchor.side == "LEFT" and "old" or "new",
        outdated = draft.outdated == true,
      }
      local changed = comment.file ~= fields.file
        or comment.line ~= fields.line
        or (comment.line_end or comment.line) ~= (fields.line_end or fields.line)
        or (anchor.line and (comment.side or "new") ~= fields.side)
        or (comment.outdated == true) ~= fields.outdated
      if changed then
        if not anchor.line then
          fields.side = nil
        end
        store.relocate(draft.store_id, fields)
        written = written + 1
      end
    end
  end
  return written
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
local function status_line(state, canvas, frame_count)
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
      { "⏎", "FathomKey" },
      { "  Retry: " .. table.concat(state.failed.verbs, ", "), "FathomError" },
    }
    local refused = M.state_refused_first(state)
    if refused then
      table.insert(chunks, { "  b", "FathomKey" })
      table.insert(chunks, { " moves " .. draft_describe(refused) .. " to the body", "FathomAction" })
    end
    table.insert(chunks, { "  ✗ " .. reason, "FathomMuted" })
    return canvas.line(chunks)
  end
  local blocked = M.state_blocker(state)
  if blocked then
    return canvas.line({ pad, { blocked, "FathomError" } })
  end
  return canvas.line({ pad, { "⏎", "FathomKey" }, { "  " .. M.state_sentence(state), "FathomAction" } })
end

---@class fathom.FinishHeaderInfo
---@field number integer
---@field title string
---@field repo string
---@field commit string
---@field branch string

---The header: what is reviewed, the decision, where it goes, the send line.
---@param state fathom.FinishState
---@param info fathom.FinishHeaderInfo
---@param width integer
---@param frame_count integer|nil spinner frame
---@return fathom.Canvas
function M.render_header(state, info, width, frame_count)
  local canvas = frame.canvas_new()
  local pad = { frame.spaces(PAD), nil }
  local inner = width - PAD * 2

  local number = "#" .. info.number
  local title = frame.text_truncate(info.title or "", inner - #number - 1)
  canvas.line({ pad, { number, "FathomMuted" }, { title ~= "" and " " or "", nil }, { title, "FathomTitle" } })

  local drafts = #state.review.drafts
  local count = drafts == 1 and "1 comment" or (drafts .. " comments")
  local commit = (info.commit or ""):sub(1, 7)
  local unpushed = state.unpushed and ("  " .. state.unpushed.count .. " unpushed") or ""
  local branch = frame.text_truncate(info.branch or "", math.max(8, inner - frame.text_width(info.repo) - #commit - #unpushed - #count - 8))
  local left = info.repo .. "  " .. commit .. unpushed .. " ← " .. branch
  canvas.line({
    pad,
    { info.repo, "FathomMuted" },
    { "  ", nil },
    { commit, "FathomKey" },
    { unpushed, "FathomWarn" },
    { " ← ", "FathomFaint" },
    { branch, "FathomMuted" },
    { frame.spaces(inner - frame.text_width(left) - #count), nil },
    { count, "FathomMuted" },
  })

  local chunks = { pad, { "Decision  ", "FathomMuted" } }
  for _, decision in ipairs(M.DECISIONS) do
    -- The key sits inside the label's box, so a chosen decision is one block.
    if decision.id == state.review.decision then
      table.insert(chunks, { " " .. decision.key .. " " .. decision.label .. " ", decision.pill })
    else
      table.insert(chunks, { " ", nil })
      table.insert(chunks, { decision.key, "FathomKey" })
      table.insert(chunks, { " " .. decision.label .. " ", "FathomFaint" })
    end
    table.insert(chunks, { " ", nil })
  end
  canvas.line(chunks)

  chunks = { pad, { "Send to  ", "FathomMuted" }, { " ", nil } }
  for _, destination in ipairs(M.DESTINATIONS) do
    if destination.id ~= "prompt" or state.has_prompt then
      local on = state.send[destination.id]
      table.insert(chunks, { destination.key, "FathomKey" })
      table.insert(chunks, { " ", nil })
      table.insert(chunks, { on and "●" or "○", on and "FathomOn" or "FathomFaint" })
      table.insert(chunks, { " " .. destination.label, on and "Normal" or "FathomFaint" })
      table.insert(chunks, { "   ", nil })
    end
  end
  canvas.line(chunks)

  status_line(state, canvas, frame_count or 0)
  return canvas
end

---@param canvas fathom.Canvas
---@param draft fathom.Draft
---@param code { lines: string[], lang: string|nil }
---@param bar { [1]: string, [2]: string }
---@param width integer
local function render_snippet(canvas, draft, code, bar, width)
  local first = draft.anchor and draft.anchor.line or 1
  local number_width = #tostring(first + #code.lines - 1)
  local rows = {}
  local lines = {}
  for i, raw in ipairs(code.lines) do
    local text = raw:gsub("\t", "  ")
    local number = string.format("%" .. number_width .. "d", first + i - 1)
    local shown = frame.text_truncate(text, width - TEXT_COL - number_width - 2 - PAD)
    local row = canvas.line({ bar, { frame.spaces(TEXT_COL - 1), nil }, { number, "FathomFaint" }, { "  ", nil }, { shown, nil } })
    local col = #bar[1] + (TEXT_COL - 1) + #number + 2
    table.insert(rows, { row = row, col = col, limit = col + #shown })
    table.insert(lines, text)
  end
  if #rows > 0 and code.lang then
    table.insert(canvas.snippets, { rows = rows, code = lines, lang = code.lang })
  end
end

---The list: the review body first, then the drafts.
---@param state fathom.FinishState
---@param width integer
---@param code_read (fun(draft: fathom.Draft): { lines: string[], lang: string|nil })|nil the code at a draft's lines
---@param frame_count integer|nil spinner frame
---@return fathom.Canvas canvas with `items[i]`, the 0-based row of item i
function M.render_list(state, width, code_read, frame_count)
  local canvas = frame.canvas_new()
  ---@diagnostic disable-next-line: inject-field
  canvas.items = {}
  local inner = width - PAD * 2
  local text_width = width - TEXT_COL - PAD
  local body = state.review.body or ""

  local body_selected = state.cursor == 0
  local bar = { body_selected and "▌" or " ", "FathomBar" }
  canvas.items[0] = canvas.line({
    bar,
    { frame.spaces(PAD - 1), nil },
    { "review", "FathomMuted" },
    { frame.spaces(TYPE_COL - 6), nil },
    { "Review body", body_selected and "FathomTitle" or nil },
    { frame.spaces(inner - TYPE_COL - 11 - 6), nil },
    { "e", "FathomKey" },
    { " edit", "FathomMuted" },
  })
  local body_empty = vim.trim(body) == ""
  local body_lines = body_empty and { "No review body." } or frame.text_wrap(body, text_width)
  for _, text in ipairs(body_lines) do
    canvas.line({ bar, { frame.spaces(TEXT_COL - 1), nil }, { text, body_empty and "FathomFaint" or nil } })
  end

  for i, draft in ipairs(state.review.drafts) do
    canvas.line()
    local selected = i == state.cursor
    bar = { selected and "▌" or " ", "FathomBar" }
    local range = range_text(draft)
    local draft_type, path = draft.type, draft.anchor and draft.anchor.path or ""
    local reply = M.state_reply_target(state, draft)
    if reply then
      -- A reply to a GitHub thread: whom it answers, and where.
      draft_type = "reply"
      path = reply.author and ("to @" .. reply.author) or "to a thread"
      range = reply.location or ""
    end
    -- Lines only in unpushed commits: GitHub gets this draft in the body.
    local moved = M.state_draft_to_body(state, draft) and (BODY_MARK .. "  ") or ""
    if state.refused and state.refused[draft.id] then
      moved = "refused  " .. moved
    end
    if M.draft_outdated(state.review, draft) then
      moved = "outdated  " .. moved
    end
    local issue = state.issues and state.issues[draft.id] or nil
    if issue and issue.status == "posting" then
      moved = SPINNER[(frame_count or 0) % #SPINNER + 1] .. " creating issue  " .. moved
    elseif issue then
      moved = "issue not created  " .. moved
    end
    path = path_fit(path, math.max(1, width - PAD - TEXT_COL - frame.text_width(range) - frame.text_width(moved) - 2))
    local dir, base = path:match("^(.-)([^/]*)$")
    local gap = width - PAD - TEXT_COL - frame.text_width(path) - frame.text_width(moved) - frame.text_width(range)
    local type_group = "FathomType" .. draft_type:sub(1, 1):upper() .. draft_type:sub(2)
    canvas.items[i] = canvas.line({
      bar,
      { frame.spaces(PAD - 1), nil },
      { draft_type, type_group },
      { frame.spaces(TYPE_COL - #draft_type), nil },
      { dir, "FathomMuted" },
      { base, selected and "FathomTitle" or nil },
      { frame.spaces(gap), nil },
      { moved, "FathomWarn" },
      { range, "FathomMuted" },
    })

    if state.expanded[i] then
      local code = code_read and code_read(draft) or { lines = {} }
      if #code.lines > 0 then
        render_snippet(canvas, draft, code, bar, width)
        canvas.line({ bar })
      end
      for _, text in ipairs(frame.text_wrap(draft.body, text_width)) do
        canvas.line({ bar, { frame.spaces(TEXT_COL - 1), nil }, { text, nil } })
      end
    else
      local first = frame.text_truncate(line_first(draft.body), text_width)
      canvas.line({ bar, { frame.spaces(TEXT_COL - 1), nil }, { first, selected and nil or "FathomMuted" } })
    end
    if issue and issue.status == "failed" then
      local tail = ", I to retry"
      local reason = frame.text_truncate(issue.error or "", math.max(1, text_width - frame.text_width("✗ not created: " .. tail)))
      canvas.line({ bar, { frame.spaces(TEXT_COL - 1), nil }, { "✗ not created: " .. reason .. tail, "FathomError" } })
    end
  end

  -- Drafts that became issues: no longer in the review, listed for the record.
  for _, issued in ipairs(state.issued or {}) do
    canvas.line()
    local label = "issue #" .. issued.number
    local path = issued.draft.anchor and issued.draft.anchor.path or "reply"
    canvas.line({
      { " ", nil },
      { frame.spaces(PAD - 1), nil },
      { label, "FathomOk" },
      { frame.spaces(TYPE_COL - frame.text_width(label)), nil },
      { path_fit(path, math.max(1, width - PAD - TEXT_COL)), "FathomMuted" },
    })
    canvas.line({ { " ", nil }, { frame.spaces(TEXT_COL - 1), nil }, { frame.text_truncate(line_first(issued.draft.body), text_width), "FathomFaint" } })
  end
  return canvas
end

-- The screen ----------------------------------------------------------------------

---@class fathom.FinishScreen
---@field state fathom.FinishState
---@field session FathomPrSession
---@field frame fathom.Frame
---@field info fathom.FinishHeaderInfo
---@field items table<integer, integer>
---@field persistable boolean
---@field prompt fathom.PromptTarget|nil
---@field timer uv.uv_timer_t|nil
---@field frame_count integer
---@field code_cache table<string, { lines: string[], lang: string|nil }>
---@field merge_base string|false|nil

---@type fathom.FinishScreen|nil
local current = nil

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

---Body, decision, the submission record and the drafts the comment store
---cannot hold, saved so a pause keeps them. The comment store keeps its own
---drafts until step 7.
---@param screen fathom.FinishScreen
---@return boolean|nil ok
---@return string|nil err
local function review_save(screen)
  if not screen.persistable then
    return nil, "the review cannot be saved (no owner/name repo or commit)"
  end
  local ok, err = core_review.review_save(M.review_for_file(screen.state.review))
  if not ok then
    notify("Could not save the review: " .. tostring(err), vim.log.levels.WARN)
    return nil, err
  end
  return true
end

---@param screen fathom.FinishScreen
local function review_archive(screen)
  if not screen.persistable then
    return
  end
  local ok, err = core_review.review_archive(screen.state.review)
  if not ok then
    notify("Could not archive the review: " .. tostring(err), vim.log.levels.WARN)
  end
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

---The code a draft is anchored to: the working tree for the new side, the
---merge base for the old side. Local only; cached per draft.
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
  if anchor.side == "LEFT" then
    if screen.merge_base == nil then
      local out = git_out(screen, { "merge-base", screen.session.base or "HEAD", "HEAD" })
      screen.merge_base = out and vim.trim(out) or false
    end
    local out = screen.merge_base and git_out(screen, { "show", screen.merge_base .. ":" .. anchor.path })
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
  local list = M.render_list(screen.state, width, function(draft)
    return code_read(screen, draft)
  end, screen.frame_count)
  screen.items = list.items
  frame.canvas_paint(screen.frame.header_buf, header)
  frame.canvas_paint(screen.frame.list_buf, list)
  frame.frame_resize(screen.frame, #header.lines, #list.lines)

  local row = screen.items[screen.state.cursor]
  if row and vim.api.nvim_get_current_win() == screen.frame.list_win then
    local line = list.lines[row + 1] or ""
    local col = vim.fn.byteidx(line, TEXT_COL)
    pcall(vim.api.nvim_win_set_cursor, screen.frame.list_win, { row + 1, col >= 0 and col or 0 })
  end
end

---@param screen fathom.FinishScreen
local function close(screen)
  frame.frame_close(screen.frame)
end

---End the round for the comment store: archive the comments, clear marks
---and reviewed files, close the review. Edits in the PR's checkout stay
---uncommitted; the state dir is kept when there are any, so the next open
---treats them as yours.
---@param session FathomPrSession
---@param message string
local function session_end(session, message)
  require("fathom.store").archive_and_clear()
  require("fathom.marks").clear_all()
  require("fathom.storage").clear_reviewed()
  local pr = require("fathom.pr")
  local edits = session.worktree and vim.fn.isdirectory(session.worktree) == 1 and pr.edit_count(session.worktree) or 0
  if edits == 0 then
    vim.fn.delete(session.state, "rf")
  else
    message = message .. string.format("; kept your edits to %d file(s) uncommitted in %s", edits, session.worktree)
  end
  notify(message)
  pr.close_session()
end

---Pause: keep the comments, reviewed files and edits; close the review.
---@param session FathomPrSession
local function session_pause(session)
  notify(string.format("Paused #%d; drafts kept. Resume with :Fathom %d", session.number, session.number))
  require("fathom.pr").close_session()
end

---@param screen fathom.FinishScreen
---@param message string
local function round_end(screen, message)
  local quit = screen.state.prompt_written
  review_archive(screen)
  close(screen)
  session_end(screen.session, message)
  if quit then
    agent.agent_session_end()
  end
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
  draw(screen)
  if result == "failed" then
    return
  end
  local done = {}
  for _, sending in ipairs(screen.state.sending) do
    table.insert(done, M.state_verb(screen.state, sending.id, true))
  end
  local message = M.sentence(done) .. " (#" .. screen.session.number .. ")"
  vim.defer_fn(function()
    round_end(screen, message)
  end, M.CLOSE_DELAY_MS)
end

---Submit the review to GitHub (submit steps 0 to 6): read the PR's diff at
---the commit submitted against, place every draft, record the submit before
---the first request (rule 5) and the review id as soon as it exists, then
---mark it done. An interrupted submit is resumed: github.submit checks
---GitHub for it before sending anything again. `callback(err)` on the main
---loop.
---@param screen fathom.FinishScreen
---@param callback fun(err: string|nil)
local function github_send(screen, callback)
  local state, session = screen.state, screen.session
  local review = state.review
  if review.submission and review.submission.state == "done" then
    callback("this review was already submitted to GitHub; x archives it")
    return
  end
  if not screen.persistable then
    callback("cannot record the submit: the review has no owner/name repo or commit")
    return
  end
  local unpushed = state.unpushed and state.unpushed.plan or nil
  local commit = unpushed and unpushed.commit or review.commit
  git.diff_text(session.worktree, session.base, commit, { merge_base = true }, function(diff_err, diff)
    if diff_err then
      callback("could not read the PR's diff: " .. diff_err)
      return
    end
    local plan, plan_err = M.state_submit_plan(state, diff)
    if not plan then
      callback(plan_err)
      return
    end
    local resuming = review.submission ~= nil
    if not resuming then
      local begun, begin_err = core_review.review_submission_begin(review)
      if not begun then
        callback(begin_err)
        return
      end
      review.submission.commit = plan.commit
    end
    local saved, save_err = review_save(screen)
    if not saved then
      if not resuming then
        core_review.review_submission_clear(review)
      end
      callback("could not record the submit: " .. tostring(save_err))
      return
    end
    github.submit({
      slug = session.repo.slug,
      number = session.number,
      plan = plan,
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
      review_save(screen)
      callback(nil)
    end)
  end)
end

---@param screen fathom.FinishScreen
local function send(screen)
  local state = screen.state
  local entries = M.state_send_begin(state)
  if not entries then
    draw(screen)
    return
  end
  local markdown = agent.agent_export(state.review)
  screen.frame_count = 0
  screen.timer = vim.uv.new_timer()
  screen.timer:start(80, 80, vim.schedule_wrap(function()
    if not state.sending then
      return
    end
    screen.frame_count = screen.frame_count + 1
    draw(screen)
  end))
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
---carried to the PR head (the local <remote>/pr/<n>), or whether its file is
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

---Make the draft under the cursor into a GitHub issue at once (I): it is
---marked "creating issue" until GitHub answers; then it leaves the review
---(and the comment store) and is listed as "issue #N", or stays marked with
---the reason for another try.
---@param screen fathom.FinishScreen
local function issue_create(screen)
  local state, session = screen.state, screen.session
  local draft = state.review.drafts[state.cursor]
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
    if screen.merge_base == nil then
      local out = git_out(screen, { "merge-base", session.base or "HEAD", "HEAD" })
      screen.merge_base = out and vim.trim(out) or false
    end
    old_commit = screen.merge_base or nil
  end
  local url = type(snapshot.url) == "string" and snapshot.url ~= "" and snapshot.url or nil
  if not screen.timer then
    screen.timer = vim.uv.new_timer()
    screen.timer:start(80, 80, vim.schedule_wrap(function()
      if not M.state_issue_busy(state) then
        return
      end
      screen.frame_count = screen.frame_count + 1
      draw(screen)
    end))
  end
  draw(screen)
  local id = draft.id
  local pr_ref = (session.repo.remote or "origin") .. "/pr/" .. session.number
  M.issue_unpushed(session.worktree, pr_ref, draft, function(unpushed)
    local issue = M.issue_text(draft, {
      slug = session.repo.slug,
      number = session.number,
      host = url and url:match("^(https?://[^/]+)/") or nil,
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
      local left = M.state_issue_settle(state, id, create_err, created)
      if left then
        if left.store_id then
          require("fathom.store").delete(left.store_id)
        end
        review_save(screen)
        notify(string.format("Created issue #%d from the draft on %s", created.number, draft_describe(left)))
      end
      if not M.state_issue_busy(state) and not state.sending then
        timer_stop(screen)
      end
      draw(screen)
    end)
  end)
end

---Edit the review body in a float; :w saves it.
---@param screen fathom.FinishScreen
local function body_edit(screen)
  if screen.state.sending then
    return
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(screen.state.review.body or "", "\n", { plain = true }))
  pcall(vim.api.nvim_buf_set_name, buf, "fathom://review-body/" .. screen.session.number)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modified = false
  local config = vim.api.nvim_win_get_config(screen.frame.list_win)
  local width = math.max(20, config.width - 4)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = config.row,
    col = config.col + 2,
    width = width,
    height = 6,
    border = "rounded",
    title = { { " Review body ", "FloatTitle" } },
    footer = { { " :w ", "FathomKey" }, { "saves  ", "FathomMuted" }, { ":q ", "FathomKey" }, { "cancels ", "FathomMuted" } },
    footer_pos = "right",
    zindex = 60,
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  local function back()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if frame.frame_is_open(screen.frame) then
      vim.api.nvim_set_current_win(screen.frame.list_win)
      draw(screen)
    end
  end
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
      vim.bo[buf].modified = false
      core_review.review_body_set(screen.state.review, text)
      review_save(screen)
      -- After :wq's quit, or at once for :w.
      vim.schedule(back)
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      vim.schedule(back)
    end,
  })
end

---Close the screen and show a draft in the diff.
---@param screen fathom.FinishScreen
local function draft_open(screen)
  local draft = screen.state.review.drafts[screen.state.cursor]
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
  local hooks = require("fathom.hooks")
  local explorer = hooks.get_explorer(session.tab)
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
    pcall(vim.api.nvim_win_set_cursor, 0, { anchor.line or 1, 0 })
  end, 100)
end

---@param screen fathom.FinishScreen
local function keys_setup(screen)
  local buf = screen.frame.list_buf
  local state = screen.state
  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true })
  end
  for _, decision in ipairs(M.DECISIONS) do
    map(decision.key, function()
      if M.state_decide(state, decision.id) then
        review_save(screen)
      end
      draw(screen)
    end)
  end
  for _, destination in ipairs(M.DESTINATIONS) do
    map(destination.key, function()
      M.state_toggle(state, destination.id)
      draw(screen)
    end)
  end
  local function move(delta)
    return function()
      M.state_cursor_move(state, delta * math.max(1, vim.v.count1))
      draw(screen)
    end
  end
  map("j", move(1))
  map("k", move(-1))
  map("<Down>", move(1))
  map("<Up>", move(-1))
  map("G", function()
    state.cursor = #state.review.drafts
    draw(screen)
  end)
  map("<Space>", function()
    if state.cursor > 0 then
      state.expanded[state.cursor] = not state.expanded[state.cursor]
    end
    draw(screen)
  end)
  map("e", function()
    body_edit(screen)
  end)
  map("o", function()
    draft_open(screen)
  end)
  map("<CR>", function()
    send(screen)
  end)
  map("q", function()
    if state.sending then
      return
    end
    if M.state_issue_busy(state) then
      notify("Creating an issue; wait for GitHub to answer", vim.log.levels.WARN)
      return
    end
    close(screen)
    session_pause(screen.session)
  end)
  map("b", function()
    local draft = M.state_body_target(state)
    if not draft then
      return
    end
    local moved, err = M.state_draft_body_move(state, draft.id)
    if not moved then
      notify("Could not move the draft into the body: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    if moved.store_id then
      require("fathom.store").delete(moved.store_id)
    end
    review_save(screen)
    draw(screen)
  end)
  map("m", function()
    local draft = state.review.drafts[state.cursor]
    if not draft or not draft.anchor or state.sending then
      return
    end
    if state.review.submission then
      notify("The review is being submitted; drafts are frozen", vim.log.levels.WARN)
      return
    end
    screen.session.move_pending = { id = draft.id, store_id = draft.store_id }
    draft_open(screen)
    local keys = (require("fathom.config").get().keymaps or {}).move_draft
    local key = type(keys) == "string" and keys ~= "" and (keys .. " or ") or ""
    notify("Put the cursor on the draft's new line, then " .. key .. ":Fathom move")
  end)
  map("D", function()
    local draft = state.review.drafts[state.cursor]
    if not draft then
      return
    end
    local blocked = M.state_draft_delete_blocker(state, draft.id)
    if blocked then
      notify("Could not delete the draft: " .. blocked, vim.log.levels.WARN)
      return
    end
    -- Into the archive first: D never deletes for good.
    local archived, archive_err = nil, "the review cannot be saved (no owner/name repo or commit)"
    if screen.persistable then
      archived, archive_err = core_review.review_draft_archive(state.review, draft)
    end
    if not archived then
      notify("Could not archive the draft, so it stays: " .. tostring(archive_err), vim.log.levels.WARN)
      return
    end
    local deleted, err = M.state_draft_delete(state, draft.id)
    if not deleted then
      vim.fn.delete(archived)
      notify("Could not delete the draft: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    if deleted.store_id then
      require("fathom.store").delete(deleted.store_id)
    end
    review_save(screen)
    notify(string.format("Deleted the %s; :Fathom restore brings it back", draft_describe(deleted)))
    draw(screen)
  end)
  map("I", function()
    issue_create(screen)
  end)
  map("x", function()
    if state.sending then
      return
    end
    local blocked = M.state_archive_blocker(state)
    if blocked then
      notify(blocked, vim.log.levels.WARN)
      return
    end
    local count = #state.review.drafts
    local message = string.format("Archived %d draft%s of #%d", count, count == 1 and "" or "s", screen.session.number)
    round_end(screen, message)
  end)
  -- Back to the review without ending it.
  map("<Esc>", function()
    if state.sending then
      return
    end
    close(screen)
  end)

  -- Keep the cursor off the labels: never left of the text column.
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = buf,
    callback = function()
      local cursor = vim.api.nvim_win_get_cursor(0)
      local line = vim.api.nvim_get_current_line()
      local min = vim.fn.byteidx(line, TEXT_COL)
      if min < 0 then
        min = math.max(#line - 1, 0)
      end
      if cursor[2] < min then
        vim.api.nvim_win_set_cursor(0, { cursor[1], min })
      end
    end,
  })
end

---Check, in the background, whether the review's commit has commits the PR
---head on GitHub (the local <remote>/pr/<n>) does not, and if so plan where
---each draft goes when submitted against the PR head. Local git only; the
---screen is drawn already and redraws when the answer lands. Never blocks.
---@param screen fathom.FinishScreen
local function unpushed_detect(screen)
  local session = screen.session
  local pinned = session.pr_oid
  if type(pinned) ~= "string" or pinned == "" or not session.worktree or not session.repo.remote then
    return
  end
  local root = session.worktree
  local pr_ref = session.repo.remote .. "/pr/" .. session.number
  git.git_run(root, { "rev-list", "--count", pr_ref .. ".." .. pinned }, nil, function(count_err, stdout)
    local count = tonumber(vim.trim(stdout or ""))
    if count_err or not count or count < 1 then
      return
    end
    git.rev_parse(root, pr_ref, function(head_err, pr_head)
      if head_err or not pr_head then
        return
      end
      git.diff_text(root, pinned, pr_head, nil, function(diff_err, diff)
        if diff_err or current ~= screen then
          return
        end
        local plan = core_review.review_unpushed_plan(screen.state.review, diff, pr_head)
        if plan and M.state_unpushed_set(screen.state, { count = count, plan = plan }) then
          draw(screen)
        end
      end)
    end)
  end)
end

---The buffer :Fathom was called from, as a prompt target, when it is
---detected as an agent's prompt; nil otherwise (the destination is hidden).
---@param session FathomPrSession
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

---Open the finish screen for a PR review session.
---@param session FathomPrSession
function M.open(session)
  if current and frame.frame_is_open(current.frame) then
    vim.api.nvim_set_current_win(current.frame.list_win)
    return
  end
  local store = require("fathom.store")
  store.load()
  local saved, saved_err = core_review.review_load_pr(session.repo.slug, session.number)
  if saved_err then
    notify("Starting a new review body: " .. saved_err, vim.log.levels.WARN)
  end
  local review, persistable = M.review_from_comments(session, store.get_all(), saved)
  local prompt, prompt_agent = prompt_target(session)
  local state = M.state_new({
    review = review,
    has_prompt = prompt ~= nil,
    agent = prompt_agent,
    threads = type(session.snapshot) == "table" and session.snapshot.threads or nil,
  })

  frame.highlights_setup()
  ---@type fathom.FinishScreen
  local screen = {
    state = state,
    session = session,
    info = {
      number = session.number,
      title = session.title or "",
      repo = session.repo.slug,
      commit = session.pr_oid or "",
      branch = session.head or "",
    },
    items = {},
    persistable = persistable,
    prompt = prompt,
    frame_count = 0,
    code_cache = {},
  }
  screen.frame = frame.frame_open({
    title = "Finish review",
    width = M.WIDTH,
    footer = {
      { " space ", "FathomKey" }, { "expand  ", "FathomMuted" },
      { "o ", "FathomKey" }, { "open  ", "FathomMuted" },
      { "m ", "FathomKey" }, { "move  ", "FathomMuted" },
      { "b ", "FathomKey" }, { "body  ", "FathomMuted" },
      { "D ", "FathomKey" }, { "delete  ", "FathomMuted" },
      { "I ", "FathomKey" }, { "issue  ", "FathomMuted" },
      { "q ", "FathomKey" }, { "pause  ", "FathomMuted" },
      { "x ", "FathomKey" }, { "archive ", "FathomMuted" },
    },
    on_resize = function()
      draw(screen)
    end,
    on_close = function()
      timer_stop(screen)
      if current == screen then
        current = nil
      end
      -- Drafts may have changed here (deleted, moved to the body, made issues).
      vim.schedule(function()
        pcall(function()
          require("fathom.marks").refresh()
        end)
      end)
    end,
  })
  vim.bo[screen.frame.list_buf].filetype = "fathom_finish"
  current = screen
  keys_setup(screen)
  draw(screen)
  unpushed_detect(screen)
end

return M
