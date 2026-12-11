local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = H.eq, H.expect_match, H.expect_no_match

local finish = require("fathom.ui.finish")
local core_review = require("fathom.core.review")

local function review_with(drafts, body)
  local r = assert(core_review.review_new({ repo = "o/r", pr = 18, commit = "A", head = "feat" }))
  for i = 1, drafts or 0 do
    assert(core_review.review_draft_add(r, { type = "issue", anchor = { path = "a.lua", side = "RIGHT", line = i }, body = "Draft " .. i }))
  end
  r.body = body or ""
  return r
end

local function state_with(opts)
  opts = opts or {}
  return finish.state_new({ review = review_with(opts.drafts, opts.body), has_prompt = opts.has_prompt, agent = opts.agent })
end

local T = MiniTest.new_set()

T["defaults"] = MiniTest.new_set()

T["defaults"]["should send to the agent prompt when opened from a detected agent prompt"] = function()
  local state = state_with({ has_prompt = true, drafts = 1 })
  eq(state.send, { prompt = true, github = false, clipboard = false })
  eq(vim.tbl_map(function(d) return d.id end, finish.state_destinations(state)), { "prompt" })
end

T["defaults"]["should send to GitHub and hide the agent prompt when opened from the shell"] = function()
  local state = state_with({ has_prompt = false, drafts = 1 })
  eq(state.send, { prompt = false, github = true, clipboard = false })
  eq(vim.tbl_map(function(d) return d.id end, finish.state_destinations(state)), { "github" })
end

T["defaults"]["should start on the first draft, expanded, when there are drafts"] = function()
  local state = state_with({ drafts = 2 })
  eq(state.cursor, 1)
  eq(state.expanded, { [1] = true })
end

T["defaults"]["should start on the review body when there are no drafts"] = function()
  local state = state_with({ drafts = 0 })
  eq(state.cursor, 0)
  eq(state.expanded, {})
end

T["toggle"] = MiniTest.new_set()

T["toggle"]["should never turn on the agent prompt when it is not offered"] = function()
  local state = state_with({ has_prompt = false })
  eq(finish.state_toggle(state, "prompt"), false)
  state.send.prompt = true -- even if set by hand, it is not a destination
  eq(vim.tbl_map(function(d) return d.id end, finish.state_destinations(state)), { "github" })
end

T["toggle"]["should flip a destination and ignore unknown ones"] = function()
  local state = state_with({ has_prompt = true })
  eq(finish.state_toggle(state, "clipboard"), true)
  eq(state.send.clipboard, true)
  eq(finish.state_toggle(state, "clipboard"), true)
  eq(state.send.clipboard, false)
  eq(finish.state_toggle(state, "email"), false)
  eq(state.send.email, nil)
end

T["toggle"]["should not change destinations or the decision while sending"] = function()
  local state = state_with({ drafts = 1 })
  assert(finish.state_send_begin(state))
  eq(finish.state_toggle(state, "clipboard"), false)
  eq(finish.state_decide(state, "approve"), false)
  eq(state.review.decision, "comment")
end

T["toggle"]["should refuse an unknown decision"] = function()
  local state = state_with({})
  eq(finish.state_decide(state, "merge"), false)
  eq(finish.state_decide(state, "changes"), true)
  eq(state.review.decision, "changes")
end

T["sentence"] = MiniTest.new_set()

T["sentence"]["should join parts with commas and a final and, capitalized"] = function()
  eq(finish.sentence({}), "")
  eq(finish.sentence({ "copy" }), "Copy")
  eq(finish.sentence({ "a", "b" }), "A and b")
  eq(finish.sentence({ "a", "b", "c" }), "A, b and c")
end

T["sentence"]["should say what Enter does for every destination that is on"] = function()
  local state = state_with({ has_prompt = true, agent = "pi", drafts = 1 })
  state.send.github = true
  state.send.clipboard = true
  finish.state_decide(state, "changes")
  eq(finish.state_sentence(state), "Send to pi, request changes on GitHub and copy to the clipboard")
end

T["sentence"]["should call an unnamed agent the agent"] = function()
  local state = state_with({ has_prompt = true, drafts = 1 })
  eq(finish.state_sentence(state), "Send to the agent")
  eq(finish.state_verb(state, "prompt", true), "sent to the agent")
end

T["sentence"]["should follow the decision for GitHub"] = function()
  local state = state_with({ drafts = 1 })
  eq(finish.state_sentence(state), "Comment on GitHub")
  finish.state_decide(state, "approve")
  eq(finish.state_sentence(state), "Approve on GitHub")
  eq(finish.state_verb(state, "github", true), "approved on GitHub")
end

T["blocker"] = MiniTest.new_set()

T["blocker"]["should ask where it goes when no destination is on"] = function()
  local state = state_with({ has_prompt = true, drafts = 1 })
  state.send.prompt = false
  eq(finish.state_blocker(state), "Choose where it goes: p, g or y")
  state = state_with({ has_prompt = false, drafts = 1 })
  state.send.github = false
  eq(finish.state_blocker(state), "Choose where it goes: g or y")
end

T["blocker"]["should need a body or a comment to comment or request changes on GitHub"] = function()
  local state = state_with({ drafts = 0 })
  eq(finish.state_blocker(state), "Commenting needs a review body or a comment")
  finish.state_decide(state, "changes")
  eq(finish.state_blocker(state), "Requesting changes needs a review body or a comment")
end

T["blocker"]["should let an empty approve through to GitHub"] = function()
  local state = state_with({ drafts = 0 })
  finish.state_decide(state, "approve")
  eq(finish.state_blocker(state), nil)
end

T["blocker"]["should treat a whitespace-only body as empty"] = function()
  local state = state_with({ drafts = 0, body = "  \n\t" })
  eq(finish.state_blocker(state), "Commenting needs a review body or a comment")
end

T["blocker"]["should not send nothing to the agent or the clipboard"] = function()
  local state = state_with({ has_prompt = true, drafts = 0 })
  expect_match(finish.state_blocker(state), "Nothing to send")
  state.send.prompt, state.send.clipboard = false, true
  expect_match(finish.state_blocker(state), "Nothing to send")
end

T["blocker"]["should let a body alone through when there are no drafts"] = function()
  local state = state_with({ has_prompt = true, drafts = 0, body = "Looks right." })
  state.send.github = true
  eq(finish.state_blocker(state), nil)
end

T["send"] = MiniTest.new_set()

T["send"]["should refuse to begin while blocked or already sending"] = function()
  local state = state_with({ drafts = 0 })
  local entries, err = finish.state_send_begin(state)
  eq(entries, nil)
  expect_match(err, "needs a review body")
  eq(state.sending, nil)
  state = state_with({ drafts = 1 })
  assert(finish.state_send_begin(state))
  entries, err = finish.state_send_begin(state)
  eq(entries, nil)
  eq(err, "already sending")
end

T["send"]["should mark every destination busy and finish ok when all succeed"] = function()
  local state = state_with({ has_prompt = true, drafts = 1 })
  state.send.clipboard = true
  local entries = assert(finish.state_send_begin(state))
  eq(vim.tbl_map(function(e) return e.id .. ":" .. e.status end, entries), { "prompt:busy", "clipboard:busy" })
  eq(finish.state_send_settle(state, "clipboard", nil), "busy")
  eq(finish.state_send_settle(state, "prompt", nil), "ok")
  eq(state.prompt_written, true)
  eq(state.failed, nil)
  -- Statuses stay for the header until the screen closes.
  eq(vim.tbl_map(function(e) return e.status end, state.sending), { "ok", "ok" })
end

T["send"]["should switch off what succeeded and keep what failed for a retry"] = function()
  local state = state_with({ has_prompt = true, drafts = 1 })
  state.send.github, state.send.clipboard = true, true
  assert(finish.state_send_begin(state))
  eq(finish.state_send_settle(state, "prompt", nil), "busy")
  eq(finish.state_send_settle(state, "clipboard", nil), "busy")
  eq(finish.state_send_settle(state, "github", "secondary rate limit"), "failed")
  eq(state.send, { prompt = false, github = true, clipboard = false })
  eq(state.sending, nil)
  eq(state.failed, { verbs = { "comment on GitHub" }, errors = { "secondary rate limit" } })
  eq(state.prompt_written, true)

  -- Enter again: only GitHub is sent.
  local entries = assert(finish.state_send_begin(state))
  eq(vim.tbl_map(function(e) return e.id end, entries), { "github" })
  eq(state.failed, nil)
  eq(finish.state_send_settle(state, "github", nil), "ok")
  eq(state.prompt_written, true)
end

T["send"]["should keep every failure and reason when several fail"] = function()
  local state = state_with({ has_prompt = true, drafts = 1 })
  state.send.github = true
  assert(finish.state_send_begin(state))
  finish.state_send_settle(state, "prompt", "could not save the prompt")
  eq(finish.state_send_settle(state, "github", "offline"), "failed")
  eq(state.failed.verbs, { "send to the agent", "comment on GitHub" })
  eq(state.failed.errors, { "could not save the prompt", "offline" })
  eq(state.prompt_written, false)
  eq(state.send, { prompt = true, github = true, clipboard = false })
end

T["send"]["should ignore results for destinations not being sent, or sent twice"] = function()
  local state = state_with({ drafts = 1 })
  eq(finish.state_send_settle(state, "github", nil), nil)
  assert(finish.state_send_begin(state))
  eq(finish.state_send_settle(state, "clipboard", nil), nil)
  eq(finish.state_send_settle(state, "github", nil), "ok")
  eq(finish.state_send_settle(state, "github", "late failure"), nil)
  eq(state.sending[1].status, "ok")
end

T["send"]["should clear a failure when a destination is toggled"] = function()
  local state = state_with({ drafts = 1 })
  assert(finish.state_send_begin(state))
  finish.state_send_settle(state, "github", "offline")
  finish.state_toggle(state, "clipboard")
  eq(state.failed, nil)
end

T["submit decisions"] = MiniTest.new_set()

local DECISIONS_INFO = { number = 18, title = "T", repo = "o/r", commit = "a1b2c3d4e5", branch = "feat/bg" }

local function interrupted(state, fields)
  state.review.submission = vim.tbl_extend("force", { state = "submitting", commit = "A", at = 1 }, fields or {})
end

T["submit decisions"]["should refuse x while a submit is recorded as interrupted"] = function()
  local state = state_with({ drafts = 1 })
  eq(finish.state_archive_blocker(state), nil)
  interrupted(state, { review_id = "PRR_1" })
  expect_match(finish.state_archive_blocker(state), "resume it %(Enter%) or finish it")
  state.review.submission.state = "done"
  eq(finish.state_archive_blocker(state), nil)
end

T["submit decisions"]["should clear the create mark and the record when GitHub definitely refused the create"] = function()
  local state = state_with({ drafts = 1 })
  interrupted(state, { create_sent = true })
  eq(finish.state_submit_failed(state, { create_refused = true }), true)
  eq(state.review.submission, nil)
  -- The drafts are unlocked again.
  assert(core_review.review_draft_edit(state.review, "d1", { body = "changed" }))
end

T["submit decisions"]["should clear the record when a submit failed before anything was sent"] = function()
  local state = state_with({ drafts = 1 })
  interrupted(state)
  eq(finish.state_submit_failed(state, nil), true)
  eq(state.review.submission, nil)
end

T["submit decisions"]["should keep the record when the create may have reached GitHub"] = function()
  local state = state_with({ drafts = 1 })
  interrupted(state, { create_sent = true })
  finish.state_submit_failed(state, nil)
  eq(state.review.submission.create_sent, true)
end

T["submit decisions"]["should keep the record when fathom's pending review exists"] = function()
  local state = state_with({ drafts = 1 })
  interrupted(state, { review_id = "PRR_1", create_sent = true })
  finish.state_submit_failed(state, { create_refused = true })
  eq(state.review.submission.review_id, "PRR_1")
  eq(state.review.submission.state, "submitting")
end

T["submit decisions"]["should leave a done or missing record alone"] = function()
  local state = state_with({ drafts = 1 })
  eq(finish.state_submit_failed(state, { create_refused = true }), false)
  state.review.submission = { state = "done", commit = "A", at = 1 }
  eq(finish.state_submit_failed(state, nil), false)
  eq(state.review.submission.state, "done")
end

T["submit decisions"]["should name a refused draft and the key that moves it into the body"] = function()
  local state = state_with({ drafts = 2 })
  interrupted(state, { review_id = "PRR_1" })
  assert(finish.state_send_begin(state))
  finish.state_submit_failed(state, { refused = { d2 = "Could not resolve to a node" } })
  finish.state_send_settle(state, "github", "1 of 1 comments did not post")
  local line = finish.render_header(state, DECISIONS_INFO, 120).lines[5]
  expect_match(line, "Retry: comment on GitHub", true)
  expect_match(line, "b moves issue a.lua:2 to the body", true)
  local list = finish.render_list(state, 84)
  expect_match(list.lines[list.items[2] + 1], "refused", true)
  expect_no_match(list.lines[list.items[1] + 1], "refused", true)
end

T["submit decisions"]["should move only a refused draft into the body while a submit is interrupted"] = function()
  local state = state_with({ drafts = 2, body = "Summary." })
  interrupted(state, { review_id = "PRR_1" })
  state.refused = { d2 = "gone" }
  state.cursor = 1
  -- The cursor is on a draft GitHub took: b goes to the refused one instead.
  eq(finish.state_body_target(state).id, "d2")
  expect_match(select(2, finish.state_draft_body_move(state, "d1")), "frozen")
  local moved = assert(finish.state_draft_body_move(state, "d2"))
  eq(moved.id, "d2")
  eq(vim.tbl_map(function(d) return d.id end, state.review.drafts), { "d1" })
  eq(state.review.body, "Summary.\n\n- **[ISSUE]** `a.lua:2` - Draft 2")
  eq(state.refused, nil)
  eq(finish.state_body_target(state), nil)
end

T["submit decisions"]["should move the draft under the cursor into the body when nothing is being submitted"] = function()
  local state = state_with({ drafts = 3 })
  state.cursor = 3
  eq(finish.state_body_target(state).id, "d3")
  assert(finish.state_draft_body_move(state, "d3"))
  eq(state.cursor, 2)
  assert(finish.state_draft_body_move(state, "d1"))
  eq(state.review.body, "- **[ISSUE]** `a.lua:3` - Draft 3\n- **[ISSUE]** `a.lua:1` - Draft 1")
  expect_match(select(2, finish.state_draft_body_move(state, "d9")), "no draft")
end

T["submit decisions"]["should delete a draft only when nothing is being submitted"] = function()
  local state = state_with({ drafts = 2 })
  state.cursor = 2
  assert(finish.state_draft_delete(state, "d2"))
  eq(state.cursor, 1)
  interrupted(state)
  expect_match(select(2, finish.state_draft_delete(state, "d1")), "frozen")
  state.review.submission = nil
  assert(finish.state_send_begin(state))
  eq(select(2, finish.state_draft_delete(state, "d1")), "sending")
end

T["submit decisions"]["should say why D cannot delete before anything is archived"] = function()
  local state = state_with({ drafts = 1 })
  eq(finish.state_draft_delete_blocker(state, "d1"), nil)
  eq(finish.state_draft_delete_blocker(state, "d9"), "no draft d9")
  eq(finish.state_draft_delete_blocker(state, nil), "no draft nil")
  interrupted(state)
  expect_match(finish.state_draft_delete_blocker(state, "d1"), "frozen")
  state.review.submission = nil
  assert(finish.state_send_begin(state))
  eq(finish.state_draft_delete_blocker(state, "d1"), "sending")
  -- Whatever the blocker allows, the delete allows.
  state.sending = nil
  eq(finish.state_draft_delete_blocker(state, "d1"), nil)
  assert(finish.state_draft_delete(state, "d1"))
end

T["outdated"] = MiniTest.new_set()

local function outdated_state(opts)
  local state = state_with(vim.tbl_extend("force", { drafts = 2 }, opts or {}))
  state.review.drafts[2].outdated = true
  return state
end

T["outdated"]["should block GitHub while a draft is outdated and say how to fix it"] = function()
  local state = outdated_state()
  eq(finish.state_outdated_count(state), 1)
  expect_match(finish.state_blocker(state), "1 outdated draft blocks GitHub: m moves to a line, b to the body, D deletes", true)
  eq(finish.state_send_begin(state), nil)
end

T["outdated"]["should count a draft anchored off the review's commit as outdated"] = function()
  local state = state_with({ drafts = 2 })
  state.review.drafts[1].anchor.commit = "old"
  state.review.drafts[2].outdated = true
  expect_match(finish.state_blocker(state), "2 outdated drafts block GitHub", true)
end

T["outdated"]["should let the agent prompt and the clipboard take outdated drafts, marked"] = function()
  local state = outdated_state({ has_prompt = true })
  eq(finish.state_blocker(state), nil)
  assert(finish.state_send_begin(state))
  local text = require("fathom.agent").agent_export(state.review, "")
  expect_match(text, "2. **[ISSUE]** `a.lua:2` (outdated) - Draft 2", true)
  expect_no_match(text, "a.lua:1` (outdated)", true)
  -- With GitHub on as well, it blocks the whole send.
  state = outdated_state({ has_prompt = true })
  state.send.github = true
  expect_match(finish.state_blocker(state), "outdated draft blocks GitHub", true)
  state.send.github = false
  state.send.clipboard = true
  eq(finish.state_blocker(state), nil)
end

T["outdated"]["should unblock GitHub once the outdated draft is moved, sent to the body or deleted"] = function()
  local state = outdated_state()
  assert(core_review.review_draft_move(state.review, "d2", { path = "a.lua", side = "RIGHT", line = 5 }))
  eq(finish.state_blocker(state), nil)
  state = outdated_state()
  assert(finish.state_draft_body_move(state, "d2"))
  eq(finish.state_blocker(state), nil)
  expect_match(state.review.body, "`a.lua:2` at A - Draft 2", true)
  state = outdated_state()
  assert(finish.state_draft_delete(state, "d2"))
  eq(finish.state_blocker(state), nil)
end

T["outdated"]["should mark outdated drafts in the list"] = function()
  local state = outdated_state()
  local list = finish.render_list(state, 84)
  expect_match(list.lines[list.items[2] + 1], "outdated%s+2$")
  expect_no_match(list.lines[list.items[1] + 1], "outdated", true)
  for _, line in ipairs(list.lines) do
    eq(vim.fn.strdisplaywidth(line) <= 84, true)
  end
end

T["outdated"]["should write carried anchors and outdated marks back to the comment store"] = function()
  local store = require("fathom.store")
  store.clear()
  local moved = store.add("a.lua", 2, "note", "moves")
  local stale = store.add("a.lua", 4, "issue", "stale", 5)
  local same = store.add("b.lua", 0, "praise", "file")
  local review = finish.review_from_comments({ repo = { slug = "o/r" }, number = 7, pr_oid = "abc123" }, store.get_all())
  local by_store = {}
  for _, draft in ipairs(review.drafts) do
    by_store[draft.store_id] = draft
  end
  by_store[moved.id].anchor = { commit = "new", path = "c.lua", side = "LEFT", line = 9 }
  by_store[stale.id].outdated = true
  eq(finish.review_store_apply(review, store), 2)
  eq({ store.get(moved.id).file, store.get(moved.id).line, store.get(moved.id).side }, { "c.lua", 9, "old" })
  eq({ store.get(stale.id).line, store.get(stale.id).line_end, store.get(stale.id).outdated }, { 4, 5, true })
  eq(store.get(same.id).line, 0)
  -- Again, nothing changed.
  eq(finish.review_store_apply(review, store), 0)
  store.clear()
end

T["clipboard"] = MiniTest.new_set()

T["clipboard"]["should copy and report no error when a provider is present"] = function()
  vim.fn.setreg("+", "")
  eq(finish.clipboard_copy("1. **[ISSUE]** `a.lua:1` - Draft 1\n"), nil)
  eq(vim.fn.getreg("+"), "1. **[ISSUE]** `a.lua:1` - Draft 1\n")
end

-- The provider is set up once per Neovim, so run clipboard_copy in a fresh
-- one configured by `setup` and return what it reported.
local function clipboard_copy_in_child(setup)
  local result = vim.system({
    vim.v.progpath, "--headless", "--clean",
    "--cmd", setup,
    "--cmd", "set rtp^=" .. vim.fn.getcwd(),
    "-c", "lua io.stdout:write('ERR=' .. tostring(require('fathom.ui.finish').clipboard_copy('review')))",
    "-c", "qa!",
  }, { text = true }):wait(10000)
  return result.stdout
end

-- With the provider disabled setreg("+") only prints "clipboard: No provider"
-- and does not raise.
T["clipboard"]["should report an error when there is no clipboard provider"] = function()
  local stdout = clipboard_copy_in_child("let g:loaded_clipboard_provider = 1")
  expect_match(stdout, "ERR=no clipboard provider")
end

T["clipboard"]["should report an error when the clipboard does not hold the review after copying"] = function()
  local stdout = clipboard_copy_in_child(
    "lua vim.g.clipboard = { name = 'drops', copy = { ['+'] = function() end, ['*'] = function() end },"
      .. " paste = { ['+'] = function() return { '' } end, ['*'] = function() return { '' } end } }"
  )
  expect_match(stdout, "ERR=the clipboard did not take the review")
end

T["cursor"] = MiniTest.new_set()

T["cursor"]["should move by item and stay between the body and the last draft"] = function()
  local state = state_with({ drafts = 2 })
  finish.state_cursor_move(state, 1)
  eq(state.cursor, 2)
  finish.state_cursor_move(state, 5)
  eq(state.cursor, 2)
  finish.state_cursor_move(state, -10)
  eq(state.cursor, 0)
end

T["review_from_comments"] = MiniTest.new_set()

local SESSION = { repo = { slug = "o/r" }, number = 7, pr_oid = "abc123", head = "feature", base = "origin/main" }

T["review_from_comments"]["should adapt store comments into drafts pinned to the session commit"] = function()
  local review = finish.review_from_comments(SESSION, {
    { id = "c1", file = "a.lua", line = 3, line_end = 5, side = "new", type = "issue", text = "x" },
    { id = "c2", file = "b.lua", line = 2, side = "old", type = "question", text = "y" },
    { id = "c3", file = "c.lua", line = 0, type = "praise", text = "z" },
  })
  eq(review.commit, "abc123")
  eq(review.pr, 7)
  eq(#review.drafts, 3)
  eq(review.drafts[1].anchor, { commit = "abc123", path = "a.lua", side = "RIGHT", line = 3, line_end = 5 })
  eq(review.drafts[2].anchor, { commit = "abc123", path = "b.lua", side = "LEFT", line = 2 })
  eq(review.drafts[3].anchor, { commit = "abc123", path = "c.lua" })
  eq(vim.tbl_map(function(d) return d.type end, review.drafts), { "issue", "question", "praise" })
  eq(core_review.review_validate(review), true)
end

T["review_from_comments"]["should leave out comments without text or a file and fix unknown types"] = function()
  local review = finish.review_from_comments(SESSION, {
    { file = "a.lua", line = 1, type = "issue", text = "" },
    { file = "a.lua", line = 1, type = "issue", text = "   " },
    { file = "", line = 1, type = "issue", text = "no file" },
    { line = 1, type = "issue", text = "no file at all" },
    { file = "a.lua", line = 1, type = "rant", text = "odd type" },
  })
  eq(#review.drafts, 1)
  eq(review.drafts[1].type, "note")
end

T["review_from_comments"]["should make a file draft when the lines are not usable"] = function()
  local review = finish.review_from_comments(SESSION, {
    { file = "a.lua", line = -3, type = "note", text = "negative" },
    { file = "a.lua", line = "x", type = "note", text = "not a number" },
    { file = "a.lua", line = 4, line_end = 2, type = "note", text = "end before start" },
  })
  eq(review.drafts[1].anchor, { commit = "abc123", path = "a.lua" })
  eq(review.drafts[2].anchor, { commit = "abc123", path = "a.lua" })
  eq(review.drafts[3].anchor, { commit = "abc123", path = "a.lua", side = "RIGHT", line = 4 })
end

T["review_from_comments"]["should mark store drafts with their comment id and keep an outdated mark"] = function()
  local review = finish.review_from_comments(SESSION, {
    { id = "c1", file = "a.lua", line = 3, type = "issue", text = "x" },
    { id = "c2", file = "a.lua", line = 5, type = "note", text = "y", outdated = true },
  })
  eq(vim.tbl_map(function(d) return { d.id, d.store_id, d.source, d.outdated } end, review.drafts), {
    { "c1", "c1", "store" },
    { "c2", "c2", "store", true },
  })
end

T["review_from_comments"]["should add the review file's drafts after the store's, keeping their ids"] = function()
  local saved = review_with(0, "")
  saved.drafts = {
    { id = "d4", type = "note", reply_to = "PRRT_1", body = "a reply", created = 1, updated = 1 },
    { id = "d5", type = "issue", anchor = { commit = "old", path = "b.lua", side = "RIGHT", line = 2 }, body = "kept", outdated = true, created = 1, updated = 1 },
  }
  saved.draft_id_next = 6
  local review = finish.review_from_comments(SESSION, {
    { id = "c1", file = "a.lua", line = 3, type = "issue", text = "x" },
  }, saved)
  eq(vim.tbl_map(function(d) return d.id end, review.drafts), { "c1", "d4", "d5" })
  eq(review.drafts[2].source, nil)
  eq(review.drafts[3].anchor.commit, "old")
  eq(review.drafts[3].outdated, true)
  eq(review.draft_id_next, 6)
  eq(core_review.review_validate(review), true)
end

T["review_from_comments"]["should skip damaged or duplicate review file drafts and never reuse an id"] = function()
  local saved = review_with(0, "")
  saved.drafts = {
    { id = "d2", type = "note", reply_to = "PRRT_1", body = "ok" },
    { id = "d2", type = "note", reply_to = "PRRT_2", body = "duplicate id" },
    { id = "", type = "note", reply_to = "PRRT_1", body = "no id" },
    { id = "d7", type = "rant", reply_to = "PRRT_1", body = "bad type" },
    { id = "d8", type = "note", body = "no anchor or thread" },
    { id = "d9", type = "note", reply_to = "PRRT_1", body = "   " },
    { id = "d10", type = "note", anchor = { commit = "A", path = "a.lua", line = 0, side = "RIGHT" }, body = "bad line" },
    "not a table",
  }
  saved.draft_id_next = "x"
  local review = finish.review_from_comments(SESSION, {
    { file = "a.lua", line = 1, type = "note", text = "no comment id" },
  }, saved)
  eq(vim.tbl_map(function(d) return d.id end, review.drafts), { "d3", "d2" })
  eq(review.draft_id_next, 4)
end

T["review_from_comments"]["should keep only the review file's drafts when saving"] = function()
  local saved = review_with(0, "")
  saved.drafts = { { id = "d1", type = "note", reply_to = "PRRT_1", body = "a reply" } }
  saved.draft_id_next = 2
  local review = finish.review_from_comments(SESSION, { { id = "c1", file = "a.lua", line = 3, type = "issue", text = "x" } }, saved)
  local copy = finish.review_for_file(review)
  eq(vim.tbl_map(function(d) return d.id end, copy.drafts), { "d1" })
  eq(#review.drafts, 2)
end

T["review_from_comments"]["should take the body and decision from the saved review"] = function()
  local saved = review_with(0, "Saved body")
  saved.decision = "changes"
  local review = finish.review_from_comments(SESSION, {}, saved)
  eq(review.body, "Saved body")
  eq(review.decision, "changes")
end

T["review_from_comments"]["should ignore a saved decision it does not know"] = function()
  local review = finish.review_from_comments(SESSION, {}, { body = 3, decision = "merge" })
  eq(review.body, "")
  eq(review.decision, "comment")
end

T["review_from_comments"]["should still build an unsaveable review when the repo is not owner/name"] = function()
  local review, persistable = finish.review_from_comments({ repo = { slug = "weird" }, number = 7, pr_oid = "" }, {
    { file = "a.lua", line = 1, type = "note", text = "kept" },
  })
  eq(persistable, false)
  eq(review.commit, "unknown")
  eq(#review.drafts, 1)
end

T["render"] = MiniTest.new_set()

local INFO = { number = 18, title = "Run the fetch in the background", repo = "o/r", commit = "a1b2c3d4e5", branch = "feat/bg" }

T["render"]["should show the decision key inside the chosen label and the send line"] = function()
  local state = state_with({ has_prompt = true, agent = "pi", drafts = 2 })
  finish.state_decide(state, "changes")
  local header = finish.render_header(state, INFO, 84)
  eq(#header.lines, 5)
  expect_match(header.lines[1], "#18 Run the fetch in the background", true)
  expect_match(header.lines[2], "o/r  a1b2c3d ← feat/bg", true)
  expect_match(header.lines[2], "2 comments$")
  expect_match(header.lines[3], " r Request changes ", true)
  expect_match(header.lines[4], "p ● Agent prompt", true)
  expect_match(header.lines[4], "g ○ GitHub", true)
  expect_match(header.lines[5], "⏎  Send to pi", true)
end

T["render"]["should hide the agent prompt when it is not offered"] = function()
  local header = finish.render_header(state_with({ drafts = 1 }), INFO, 84)
  expect_no_match(header.lines[4], "Agent prompt", true)
  expect_match(header.lines[4], "g ● GitHub", true)
end

T["render"]["should turn the send line into statuses while sending and a retry after a failure"] = function()
  local state = state_with({ drafts = 1 })
  state.send.clipboard = true
  finish.state_send_begin(state)
  finish.state_send_settle(state, "clipboard", nil)
  local line = finish.render_header(state, INFO, 84).lines[5]
  expect_match(line, "comment on GitHub…", true)
  expect_match(line, "✓ copied", true)
  finish.state_send_settle(state, "github", "gh: offline")
  line = finish.render_header(state, INFO, 84).lines[5]
  expect_match(line, "Retry: comment on GitHub", true)
  expect_match(line, "gh: offline", true)
end

T["render"]["should list the body first, then each draft with type, path, range and first line"] = function()
  local state = state_with({ drafts = 2, body = "The body." })
  state.review.drafts[2].body = "First line\nsecond line"
  state.review.drafts[2].anchor.line_end = 9
  state.expanded = {}
  local list = finish.render_list(state, 84)
  expect_match(list.lines[1], "review%s+Review body%s+e edit$")
  expect_match(list.lines[2], "The body.", true)
  expect_match(list.lines[list.items[1] + 1], "issue%s+a.lua%s+1$")
  expect_match(list.lines[list.items[2] + 1], "a.lua%s+2–9$")
  expect_match(list.lines[list.items[2] + 2], "First line$")
  expect_no_match(table.concat(list.lines, "\n"), "second line", true)
end

T["render"]["should show the code and the full text of an expanded draft"] = function()
  local state = state_with({ drafts = 1 })
  state.review.drafts[1].body = "Line one\n\nLine two"
  local list = finish.render_list(state, 84, function()
    return { lines = { "local x = 1" }, lang = "lua" }
  end)
  local text = table.concat(list.lines, "\n")
  expect_match(text, "1  local x = 1", true)
  expect_match(text, "Line one", true)
  expect_match(text, "Line two", true)
  eq(#list.snippets, 1)
  eq(list.snippets[1].lang, "lua")
end

T["render"]["should say there is no review body when it is empty"] = function()
  local list = finish.render_list(state_with({}), 84)
  expect_match(list.lines[2], "No review body.", true)
end

T["render"]["should keep every line within the width when paths and titles are long"] = function()
  local state = state_with({ drafts = 1 })
  state.review.drafts[1].anchor.path = string.rep("very/long/directory/", 8) .. "file.lua"
  state.review.drafts[1].body = string.rep("word ", 60)
  local info = vim.tbl_extend("force", INFO, { title = string.rep("Title ", 30), branch = string.rep("b", 120) })
  for _, canvas in ipairs({ finish.render_header(state, info, 84), finish.render_list(state, 84) }) do
    for _, line in ipairs(canvas.lines) do
      eq(vim.fn.strdisplaywidth(line) <= 84, true)
    end
  end
end

T["unpushed"] = MiniTest.new_set()

-- Drafts 1..n on a.lua; the ones listed in `to_body` have lines only in the
-- unpushed commits, the rest move up two lines on the PR head.
local function unpushed_state(opts)
  local state = state_with({ drafts = opts.drafts or 2, has_prompt = opts.has_prompt, agent = opts.agent })
  local plan = { commit = "e4f5a6b7c8d9", placements = {}, by_id = {}, body_count = 0 }
  for _, draft in ipairs(state.review.drafts) do
    local placement
    if vim.tbl_contains(opts.to_body or {}, draft.id) then
      placement = { id = draft.id, kind = "body", reason = "a.lua changed" }
      plan.body_count = plan.body_count + 1
    else
      local carried = vim.deepcopy(draft.anchor)
      carried.commit, carried.line = plan.commit, draft.anchor.line + 2
      placement = { id = draft.id, kind = "carried", anchor = carried }
    end
    table.insert(plan.placements, placement)
    plan.by_id[draft.id] = placement
  end
  assert(finish.state_unpushed_set(state, { count = opts.count or 1, plan = plan }))
  return state
end

T["unpushed"]["should show N unpushed next to the commit in the header"] = function()
  local state = unpushed_state({ count = 2 })
  local line = finish.render_header(state, INFO, 84).lines[2]
  expect_match(line, "o/r  a1b2c3d  2 unpushed ← feat/bg", true)
  expect_match(line, "2 comments$")
end

T["unpushed"]["should name the commit it submits against and how many drafts move to the body"] = function()
  local state = unpushed_state({ drafts = 3, to_body = { "d1", "d3" } })
  eq(finish.state_sentence(state), "Comment on GitHub at e4f5a6b (2 drafts move to the body)")
  local send_line = finish.render_header(state, INFO, 84).lines[5]
  expect_match(send_line, "Comment on GitHub at e4f5a6b (2 drafts move to the body)", true)
  eq(finish.state_verb(state, "github", true), "commented on GitHub at e4f5a6b")
end

T["unpushed"]["should say one draft moves in the singular"] = function()
  local state = unpushed_state({ drafts = 2, to_body = { "d2" } })
  eq(finish.state_sentence(state), "Comment on GitHub at e4f5a6b (1 draft moves to the body)")
end

T["unpushed"]["should name only the commit when every draft is carried"] = function()
  local state = unpushed_state({ drafts = 2 })
  eq(finish.state_sentence(state), "Comment on GitHub at e4f5a6b")
end

T["unpushed"]["should mark the drafts that move to the body in the list"] = function()
  local state = unpushed_state({ drafts = 2, to_body = { "d2" } })
  state.expanded = {}
  local list = finish.render_list(state, 84)
  expect_no_match(list.lines[list.items[1] + 1], "body", true)
  expect_match(list.lines[list.items[2] + 1], "unpushed → body  2$")
end

T["unpushed"]["should not mention the body when GitHub is off"] = function()
  local state = unpushed_state({ drafts = 2, to_body = { "d2" }, has_prompt = true, agent = "pi" })
  eq(state.send.github, false)
  eq(finish.state_sentence(state), "Send to pi")
  eq(finish.state_body_count(state), 0)
  state.expanded = {}
  local list = finish.render_list(state, 84)
  expect_no_match(table.concat(list.lines, "\n"), "body  2", true)
  -- The header still says the commits are unpushed.
  expect_match(finish.render_header(state, INFO, 84).lines[2], "1 unpushed", true)
end

T["unpushed"]["should give GitHub carried anchors and keep the original ones for the prompt and clipboard"] = function()
  local state = unpushed_state({ drafts = 2, to_body = { "d2" } })
  local diff = table.concat({
    "diff --git a/a.lua b/a.lua",
    "--- a/a.lua",
    "+++ b/a.lua",
    "@@ -1,4 +1,4 @@",
    " one",
    " two",
    "-three",
    "+THREE",
    " four",
  }, "\n")
  local plan = assert(finish.state_submit_plan(state, diff))
  eq(plan.commit, "e4f5a6b7c8d9")
  eq(#plan.threads, 1)
  eq(plan.threads[1].line, 3)
  eq(plan.in_body, { "d2" })
  expect_match(plan.body, "`a.lua:2` - Draft 2", true)
  -- The review itself is untouched.
  eq(state.review.drafts[1].anchor.line, 1)
  eq(state.review.commit, "A")
end

T["unpushed"]["should plan against the review's commit when nothing is unpushed"] = function()
  local state = state_with({ drafts = 1 })
  local plan = assert(finish.state_submit_plan(state, "diff --git a/a.lua b/a.lua\n--- a/a.lua\n+++ b/a.lua\n@@ -1 +1 @@\n-x\n+y\n"))
  eq(plan.commit, "A")
  eq(plan.threads[1].key, "d1")
  eq(finish.state_sentence(state), "Comment on GitHub")
  expect_no_match(finish.render_header(state, INFO, 84).lines[2], "unpushed", true)
end

T["unpushed"]["should say Enter resumes an interrupted submit"] = function()
  local state = state_with({ drafts = 1 })
  state.review.submission = { state = "submitting", commit = "A", at = 1 }
  eq(finish.state_submit_interrupted(state), true)
  eq(finish.state_sentence(state), "Comment on GitHub (resumes the interrupted submit)")
  -- The decision can still change: only the last request sends it.
  eq(finish.state_decide(state, "approve"), true)
  state.send.github = false
  state.send.clipboard = true
  eq(finish.state_sentence(state), "Copy to the clipboard")
end

T["unpushed"]["should clear on nil or a zero count and ignore bad input"] = function()
  local state = unpushed_state({ drafts = 1 })
  eq(finish.state_unpushed_set(state, nil), true)
  eq(state.unpushed, nil)
  local plan = { commit = "P", placements = {}, by_id = {}, body_count = 0 }
  finish.state_unpushed_set(state, { count = 0, plan = plan })
  eq(state.unpushed, nil)
  finish.state_unpushed_set(state, { count = "2", plan = plan })
  eq(state.unpushed, nil)
  finish.state_unpushed_set(state, { count = 2 })
  eq(state.unpushed, nil)
end

T["unpushed"]["should not change while sending, so the statuses keep their words"] = function()
  local state = state_with({ drafts = 1 })
  assert(finish.state_send_begin(state))
  eq(finish.state_unpushed_set(state, { count = 1, plan = { commit = "P", placements = {}, by_id = {}, body_count = 0 } }), false)
  eq(state.unpushed, nil)
end

T["unpushed"]["should keep every line within the width with the unpushed marks"] = function()
  local state = unpushed_state({ drafts = 1, to_body = { "d1" }, count = 123 })
  state.review.drafts[1].anchor.path = string.rep("very/long/directory/", 8) .. "file.lua"
  local info = vim.tbl_extend("force", INFO, { branch = string.rep("b", 120) })
  for _, canvas in ipairs({ finish.render_header(state, info, 84), finish.render_list(state, 84) }) do
    for _, line in ipairs(canvas.lines) do
      eq(vim.fn.strdisplaywidth(line) <= 84, true)
    end
  end
end

T["issues"] = MiniTest.new_set()

local ISSUE_OPTS = { slug = "o/r", number = 18 }

local FROM = "\n\nFrom the review of [#18](https://github.com/o/r/pull/18)"

T["issues"]["should title the issue with the draft's first line and link its lines at the draft's commit"] = function()
  local draft = { id = "d1", type = "issue", body = "\n  Cache misses on force-push  \nmore detail", anchor = { commit = "abc123", path = "lua/a.lua", side = "RIGHT", line = 4 } }
  local issue = finish.issue_text(draft, ISSUE_OPTS)
  eq(issue.title, "Cache misses on force-push")
  eq(issue.body, "Cache misses on force-push  \nmore detail\n\nhttps://github.com/o/r/blob/abc123/lua/a.lua#L4" .. FROM)
end

T["issues"]["should link a range, a file, and percent-encode an unusual path"] = function()
  local range = { body = "x", anchor = { commit = "c", path = "a.lua", side = "RIGHT", line = 4, line_end = 6 } }
  expect_match(finish.issue_text(range, ISSUE_OPTS).body, "/blob/c/a.lua#L4%-L6\n\nFrom")
  local file = { body = "x", anchor = { commit = "c", path = "a.lua" } }
  expect_match(finish.issue_text(file, ISSUE_OPTS).body, "/blob/c/a.lua\n\nFrom")
  local odd = { body = "x", anchor = { commit = "c", path = "dir with space/naïve#1.lua", side = "RIGHT", line = 1 } }
  expect_match(finish.issue_text(odd, ISSUE_OPTS).body, "/blob/c/dir%%20with%%20space/na%%C3%%AFve%%231.lua#L1\n\nFrom")
end

T["issues"]["should link old-side lines at the merge base, or the file when it is unknown"] = function()
  local old = { body = "x", anchor = { commit = "c", path = "a.lua", side = "LEFT", line = 3 } }
  expect_match(finish.issue_text(old, vim.tbl_extend("force", ISSUE_OPTS, { old_commit = "base9" })).body, "/blob/base9/a.lua#L3\n\nFrom")
  expect_match(finish.issue_text(old, ISSUE_OPTS).body, "/blob/c/a.lua\n\nFrom")
  -- Unpushed commits do not move the base.
  local unpushed = { commit = "head1", anchor = { commit = "head1", path = "a.lua", side = "LEFT", line = 9 }, file = true }
  expect_match(finish.issue_text(old, vim.tbl_extend("force", ISSUE_OPTS, { old_commit = "base9", unpushed = unpushed })).body, "/blob/base9/a.lua#L3\n")
end

T["issues"]["should say which review a reply came from, linking the PR once, on the PR's host"] = function()
  local reply = { body = "x", reply_to = "T1" }
  eq(finish.issue_text(reply, ISSUE_OPTS).body, "x" .. FROM)
  local opts = vim.tbl_extend("force", ISSUE_OPTS, { host = "https://ghe.example", pr_url = "https://ghe.example/o/r/pull/18" })
  eq(finish.issue_text(reply, opts).body, "x\n\nFrom the review of [#18](https://ghe.example/o/r/pull/18)")
  local line = { body = "x", anchor = { commit = "c", path = "a.lua", side = "RIGHT", line = 1 } }
  eq(finish.issue_text(line, opts).body, "x\n\nhttps://ghe.example/o/r/blob/c/a.lua#L1\n\nFrom the review of [#18](https://ghe.example/o/r/pull/18)")
end

T["issues"]["should link the line carried to the PR head when the draft's commit is not on GitHub"] = function()
  local draft = { body = "x", anchor = { commit = "local1", path = "a.lua", side = "RIGHT", line = 5, line_end = 6 } }
  local unpushed = { commit = "head1", anchor = { commit = "head1", path = "b.lua", side = "RIGHT", line = 3, line_end = 4 }, file = true }
  eq(finish.issue_text(draft, vim.tbl_extend("force", ISSUE_OPTS, { unpushed = unpushed })).body,
    "x\n\nhttps://github.com/o/r/blob/head1/b.lua#L3-L4" .. FROM)
end

T["issues"]["should link the file at the PR head, or the PR, when the lines exist only in unpushed commits"] = function()
  local draft = { body = "x", anchor = { commit = "local1", path = "a.lua", side = "RIGHT", line = 5 } }
  local at_head = vim.tbl_extend("force", ISSUE_OPTS, { unpushed = { commit = "head1", file = true } })
  eq(finish.issue_text(draft, at_head).body, "x\n\nhttps://github.com/o/r/blob/head1/a.lua" .. FROM)
  local nowhere = vim.tbl_extend("force", ISSUE_OPTS, { unpushed = { commit = "head1", file = false } })
  eq(finish.issue_text(draft, nowhere).body, "x" .. FROM)
  local file_draft = { body = "x", anchor = { commit = "local1", path = "new.lua" } }
  eq(finish.issue_text(file_draft, at_head).body, "x\n\nhttps://github.com/o/r/blob/head1/new.lua" .. FROM)
end

T["issues"]["should cut a long title"] = function()
  local draft = { body = string.rep("long ", 60), anchor = { commit = "c", path = "a.lua" } }
  local title = finish.issue_text(draft, ISSUE_OPTS).title
  eq(vim.fn.strdisplaywidth(title), finish.ISSUE_TITLE_MAX)
  expect_match(title, "…$")
end

T["issues"]["should mark the draft while GitHub works and block sending, pausing and archiving"] = function()
  local state = state_with({ drafts = 2 })
  local draft = finish.state_issue_begin(state, "d1")
  eq(draft.id, "d1")
  eq(finish.state_issue_busy(state), true)
  expect_match(finish.state_blocker(state), "Creating an issue", true)
  expect_match(finish.state_archive_blocker(state), "Creating an issue", true)
  local _, again = finish.state_issue_begin(state, "d1")
  expect_match(again, "already", true)
  local list = finish.render_list(state, 84, nil, 2)
  expect_match(list.lines[list.items[1] + 1], "⠹ creating issue", true)
end

T["issues"]["should take the draft out of the review and list it as issue #N on success"] = function()
  local state = state_with({ drafts = 2 })
  state.cursor = 2
  finish.state_issue_begin(state, "d2")
  local left = finish.state_issue_settle(state, "d2", nil, { id = "I", number = 42, url = "https://x/42" })
  eq(left.id, "d2")
  eq(#state.review.drafts, 1)
  eq(state.cursor, 1)
  eq(finish.state_issue_busy(state), false)
  eq(finish.state_blocker(state), nil)
  eq(#state.issued, 1)
  local text = table.concat(finish.render_list(state, 84).lines, "\n")
  expect_match(text, "issue #42%s+a.lua")
  expect_match(text, "Draft 2", true)
  -- Not sent anywhere: the agent export and the submit only see the review.
  expect_no_match(require("fathom.agent").agent_export(state.review), "Draft 2", true)
end

T["issues"]["should keep a draft GitHub refused, show why and how to retry, then succeed on retry"] = function()
  local state = state_with({ drafts = 1 })
  finish.state_issue_begin(state, "d1")
  eq(finish.state_issue_settle(state, "d1", "HTTP 410:\nIssues are disabled", nil), nil)
  eq(#state.review.drafts, 1)
  eq(finish.state_issue_busy(state), false)
  local list = finish.render_list(state, 84)
  local text = table.concat(list.lines, "\n")
  expect_match(list.lines[list.items[1] + 1], "issue not created", true)
  expect_match(text, "✗ not created: HTTP 410: Issues are disabled, I to retry", true)
  eq(finish.state_issue_begin(state, "d1").id, "d1")
  finish.state_issue_settle(state, "d1", nil, { number = 7, url = "u" })
  eq(#state.review.drafts, 0)
  eq(state.issues, {})
end

T["issues"]["should ignore an answer for a draft that was not being made an issue"] = function()
  local state = state_with({ drafts = 1 })
  eq(finish.state_issue_settle(state, "d1", nil, { number = 1 }), nil)
  eq(finish.state_issue_settle(state, "nope", "x"), nil)
  eq(#state.review.drafts, 1)
end

T["issues"]["should refuse while sending, while a submit is recorded and for an unknown draft"] = function()
  local state = state_with({ drafts = 1 })
  local _, err = finish.state_issue_begin(state, "nope")
  expect_match(err, "no draft", true)
  assert(finish.state_send_begin(state))
  _, err = finish.state_issue_begin(state, "d1")
  eq(err, "sending")
  state = state_with({ drafts = 1 })
  state.review.submission = { state = "submitting", commit = "A", at = 1 }
  _, err = finish.state_issue_begin(state, "d1")
  expect_match(err, "frozen", true)
end

T["issues"]["should keep the list within the width with a long failure and issued drafts"] = function()
  local state = state_with({ drafts = 2 })
  finish.state_issue_begin(state, "d1")
  finish.state_issue_settle(state, "d1", string.rep("bad ", 50), nil)
  finish.state_issue_begin(state, "d2")
  state.review.drafts[2].anchor.path = string.rep("deep/", 30) .. "x.lua"
  finish.state_issue_settle(state, "d2", nil, { number = 123456, url = "u" })
  for _, line in ipairs(finish.render_list(state, 84).lines) do
    eq(vim.fn.strdisplaywidth(line) <= 84, true)
  end
end

return T
