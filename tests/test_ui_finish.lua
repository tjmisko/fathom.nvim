-- The finish screen (ui/finish.lua): its header, list, keys and sending,
-- on core reviews built in memory.
local helpers = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = helpers.eq, helpers.expect_match, helpers.expect_no_match

local finish = require("fathom.ui.finish")
local finish_list = require("fathom.ui.finish_list")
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

-- The list as the screen shows it: its lines, and per line the text drawn at
-- the right end and below it.
local function list_of(state, code_read, frame_count)
  local headings = {}
  for _, draft in ipairs(state.review.drafts) do
    headings[draft.id] = finish_list.heading(draft.id, finish.draft_label(state, draft))
  end
  local lines = finish_list.compose(finish.state_blocks(state), headings)
  local shown = {}
  for i, line in ipairs(lines) do
    local _, size = finish_list.heading_id(line)
    shown[i] = line:sub((size or 0) + 1)
  end
  local below = {}
  local function text_of(chunks)
    return table.concat(vim.tbl_map(function(chunk) return chunk[1] end, chunks))
  end
  for _, mark in ipairs(finish.render_marks(state, lines, code_read, frame_count)) do
    if mark.opts.virt_text then
      shown[mark.row + 1] = shown[mark.row + 1] .. "  " .. vim.trim(text_of(mark.opts.virt_text))
    end
    for _, chunks in ipairs(mark.opts.virt_lines or {}) do
      table.insert(below, text_of(chunks))
    end
  end
  local heads = {}
  for i, line in ipairs(lines) do
    local id = finish_list.heading_id(line)
    if id then
      heads[id] = shown[i]
    end
  end
  return { lines = lines, shown = shown, heads = heads, below = below, headings = headings }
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

T["defaults"]["should start in the review body, with or without drafts"] = function()
  eq(state_with({ drafts = 2 }).cursor, 0)
  eq(state_with({ drafts = 0 }).cursor, 0)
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
  eq(finish.state_blocker(state), "Destination(s): <leader>p, <leader>g or <leader>y")
  state = state_with({ has_prompt = false, drafts = 1 })
  state.send.github = false
  eq(finish.state_blocker(state), "Destination(s): <leader>g or <leader>y")
end

T["blocker"]["should let every decision through to every destination when nothing is written"] = function()
  for _, decision in ipairs({ "comment", "changes", "approve" }) do
    for _, destination in ipairs({ "prompt", "github", "clipboard" }) do
      local state = state_with({ has_prompt = true, drafts = 0, body = "  \n\t" })
      finish.state_decide(state, decision)
      state.send = { [destination] = true }
      eq(finish.state_blocker(state), nil)
      assert(finish.state_send_begin(state))
    end
  end
end

T["sentence"] = MiniTest.new_set()

T["sentence"]["should quote what stands in for an empty review"] = function()
  local state = state_with({ drafts = 0 })
  eq(finish.state_sentence(state), 'Comment on GitHub: "I have reviewed these changes and have no comments."')
  finish.state_decide(state, "changes")
  eq(finish.state_sentence(state), 'Request changes on GitHub: "I am requesting changes."')
end

T["sentence"]["should quote an approval only where its text is sent"] = function()
  local state = state_with({ has_prompt = true, drafts = 0 })
  finish.state_decide(state, "approve")
  expect_match(finish.state_sentence(state), '"I approve these changes."', true)
  state.send = { github = true }
  eq(finish.state_sentence(state), "Approve on GitHub, then ask about merging")
end

T["approve"] = MiniTest.new_set()

T["approve"]["should turn GitHub on when chosen from an agent's prompt, and off again when unchosen"] = function()
  local state = state_with({ has_prompt = true })
  eq(state.send.github, false)
  finish.state_decide(state, "approve")
  eq(state.send, { prompt = true, github = true, clipboard = false })
  finish.state_decide(state, "changes")
  eq(state.send.github, false)
end

T["approve"]["should leave GitHub as its key set it"] = function()
  local state = state_with({ has_prompt = true })
  finish.state_toggle(state, "github")
  finish.state_decide(state, "approve")
  finish.state_decide(state, "comment")
  eq(state.send.github, true)
  finish.state_decide(state, "approve")
  finish.state_toggle(state, "github")
  eq(state.send.github, false)
end

T["approve"]["should never turn GitHub on in a local review"] = function()
  local state = finish.state_new({ review = review_with(0), has_github = false })
  finish.state_decide(state, "approve")
  eq(state.send.github, false)
end

T["approve"]["should send an approval of your own PR as a comment that says so"] = function()
  local state = finish.state_new({ review = review_with(0), own_pr = true })
  finish.state_decide(state, "approve")
  eq(finish.state_sentence(state), 'Comment your approval on GitHub, then ask about merging: "I approve these changes."')
  local plan = { event = "APPROVE", body = "" }
  finish.state_plan_own(state, plan)
  eq(plan, { event = "COMMENT", body = "I approve these changes." })
  plan = { event = "APPROVE", body = "Nice." }
  finish.state_plan_own(state, plan)
  eq(plan, { event = "COMMENT", body = "I approve these changes.\n\nNice." })
  finish.state_decide(state, "changes")
  plan = { event = "REQUEST_CHANGES", body = "x" }
  finish.state_plan_own(state, plan)
  eq(plan, { event = "REQUEST_CHANGES", body = "x" })
end

T["sentence"]["should quote nothing when the review has a body or a comment"] = function()
  eq(finish.state_sentence(state_with({ drafts = 1 })), "Comment on GitHub")
  eq(finish.state_sentence(state_with({ drafts = 0, body = "Fine." })), "Comment on GitHub")
end

T["blocker"]["should let a body alone through when there are no drafts"] = function()
  local state = state_with({ has_prompt = true, drafts = 0, body = "Looks right." })
  state.send.github = true
  eq(finish.state_blocker(state), nil)
end

T["send"] = MiniTest.new_set()

T["send"]["should refuse to begin while blocked or already sending"] = function()
  local state = state_with({ drafts = 0 })
  state.send = {}
  local entries, err = finish.state_send_begin(state)
  eq(entries, nil)
  expect_match(err, "Destination(s)", true)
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
  expect_match(finish.state_archive_blocker(state), "resume it %(<leader>Enter%) or finish it")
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
  local line = finish.render_header(state, DECISIONS_INFO, 120).lines[7]
  expect_match(line, "Retry: comment on GitHub", true)
  expect_match(line, "<leader>b moves issue a.lua:2 to the body", true)
  local list = list_of(state)
  expect_match(list.heads.d2, "refused", true)
  expect_no_match(list.heads.d1, "refused", true)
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

T["submit decisions"]["should say why a draft cannot be deleted before anything is archived"] = function()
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
  expect_match(finish.state_blocker(state), "1 outdated draft blocks GitHub: <leader>m moves to a line, <leader>b to the body, dd deletes", true)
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
  local list = list_of(state)
  expect_match(list.heads.d2, "a.lua:2%s+outdated$")
  expect_no_match(list.heads.d1, "outdated", true)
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

T["local"] = MiniTest.new_set()

local function local_state(opts)
  opts = opts or {}
  local review = assert(core_review.review_new({ repo = "local/app-1234abcd", branch = "main", commit = "WORKTREE" }))
  for i = 1, opts.drafts or 0 do
    assert(core_review.review_draft_add(review, { anchor = { path = "a.lua", side = "RIGHT", line = i }, body = "Draft " .. i }))
  end
  return finish.state_new({ review = review, has_prompt = opts.has_prompt, has_github = false, agent = opts.agent })
end

T["local"]["should hide GitHub and copy to the clipboard by default when not opened from an agent's prompt"] = function()
  local state = local_state({ drafts = 1 })
  eq(state.send, { prompt = false, github = false, clipboard = true })
  eq(vim.tbl_map(function(d) return d.id end, finish.state_destinations(state)), { "clipboard" })
  eq(finish.state_sentence(state), "Copy to the clipboard")
end

T["local"]["should send to the agent prompt alone by default when opened from one"] = function()
  local state = local_state({ drafts = 1, has_prompt = true, agent = "Codex" })
  eq(state.send, { prompt = true, github = false, clipboard = false })
  eq(finish.state_sentence(state), "Send to Codex")
end

T["local"]["should never turn GitHub on, even when asked to"] = function()
  local state = local_state({ drafts = 1 })
  eq(finish.state_toggle(state, "github"), false)
  state.send.github = true -- even a forced flag is not a destination
  eq(vim.tbl_map(function(d) return d.id end, finish.state_destinations(state)), { "clipboard" })
end

T["local"]["should name only the keys it offers when nothing is chosen"] = function()
  local state = local_state({ drafts = 1 })
  finish.state_toggle(state, "clipboard")
  eq(finish.state_blocker(state), "Destination(s): <leader>y")
  local prompted = local_state({ drafts = 1, has_prompt = true })
  finish.state_toggle(prompted, "prompt")
  eq(finish.state_blocker(prompted), "Destination(s): <leader>p or <leader>y")
end

T["local"]["should refuse to make an issue without a pull request"] = function()
  local state = local_state({ drafts = 1 })
  eq({ finish.state_issue_begin(state, "d1") }, { nil, "issues are made from a pull request review" })
end

T["local"]["should send an empty review to the clipboard"] = function()
  eq(finish.state_blocker(local_state()), nil)
end

T["local"]["should head the screen with what is reviewed and leave GitHub out of the destinations"] = function()
  local state = local_state({ drafts = 2 })
  local header = finish.render_header(state, { title = "working tree of main", repo = "app", commit = "working tree", branch = "main" }, 84)
  expect_match(header.lines[1], "Local review working tree of main", true)
  expect_match(header.lines[2], "app  working tree ← main", true)
  expect_no_match(header.lines[4], "GitHub", true)
  expect_match(table.concat(header.lines, "\n"), "● Clipboard (<leader>y)", true)
end

T["render"] = MiniTest.new_set()

local INFO = { number = 18, title = "Run the fetch in the background", repo = "o/r", commit = "a1b2c3d4e5", branch = "feat/bg" }

T["render"]["should show each choice with its key after it, the destinations and the send line"] = function()
  local state = state_with({ has_prompt = true, agent = "pi", drafts = 2 })
  finish.state_decide(state, "changes")
  local header = finish.render_header(state, INFO, 84)
  expect_match(header.lines[1], "#18 Run the fetch in the background", true)
  expect_match(header.lines[2], "o/r  a1b2c3d ← feat/bg", true)
  expect_match(header.lines[4], "Comment (<leader>c)     Request Changes (<leader>r)     Approve (<leader>a)", true)
  expect_match(header.lines[5], "● Agent prompt (<leader>p)    ○ GitHub (<leader>g)    ○ Clipboard (<leader>y)", true)
  expect_match(header.lines[7], "<leader>⏎  Send to pi", true)
end

T["render"]["should hide the agent prompt when it is not offered"] = function()
  local header = finish.render_header(state_with({ drafts = 1 }), INFO, 84)
  expect_no_match(header.lines[4], "Agent prompt", true)
  expect_match(table.concat(header.lines, "\n"), "● GitHub (<leader>g)", true)
end

T["render"]["should put the decisions and destinations on one row where they fit, on two where they do not"] = function()
  local state = state_with({})
  local wide = finish.render_header(state, INFO, 140)
  expect_match(wide.lines[4], "Approve %(<leader>a%)%s+● GitHub %(<leader>g%)    ○ Clipboard %(<leader>y%)$")
  eq(#wide.lines, 6)
  local usual = finish.render_header(state, INFO, finish.WIDTH)
  expect_match(usual.lines[4], "Approve %(<leader>a%)%s*$")
  expect_match(usual.lines[5], "^  ● GitHub %(<leader>g%)    ○ Clipboard %(<leader>y%)$")
end

T["render"]["should fit every choice in an 80 column editor"] = function()
  local state = state_with({ has_prompt = true })
  for _, line in ipairs(finish.render_header(state, INFO, 76).lines) do
    eq(vim.fn.strdisplaywidth(line) <= 76, true)
  end
end

T["render"]["should keep the choices in place when the decision changes"] = function()
  local state = state_with({})
  local before = finish.render_header(state, INFO, finish.WIDTH).lines[4]
  finish.state_decide(state, "approve")
  eq(finish.render_header(state, INFO, finish.WIDTH).lines[4], before)
end

T["render"]["should not count the comments"] = function()
  for drafts = 0, 2 do
    local header = finish.render_header(state_with({ drafts = drafts }), INFO, finish.WIDTH)
    expect_no_match(table.concat(header.lines, "\n"), "%d comment")
  end
end

T["render"]["should turn the send line into statuses while sending and a retry after a failure"] = function()
  local state = state_with({ drafts = 1 })
  state.send.clipboard = true
  finish.state_send_begin(state)
  finish.state_send_settle(state, "clipboard", nil)
  local line = finish.render_header(state, INFO, finish.WIDTH).lines[7]
  expect_match(line, "comment on GitHub…", true)
  expect_match(line, "✓ copied", true)
  finish.state_send_settle(state, "github", "gh: offline")
  line = finish.render_header(state, INFO, finish.WIDTH).lines[7]
  expect_match(line, "Retry: comment on GitHub", true)
  expect_match(finish.render_header(state, INFO, finish.WIDTH).lines[8], "gh: offline", true)
end

T["render"]["should list the body first, then each draft's full text under its heading"] = function()
  local state = state_with({ drafts = 2, body = "The body." })
  state.review.drafts[2].body = "First line\nsecond line"
  state.review.drafts[2].anchor.line_end = 9
  eq(list_of(state).shown, {
    "The body.", "",
    "issue  a.lua:1", "", "Draft 1", "",
    "issue  a.lua:2–9", "", "First line", "second line", "",
  })
end

T["render"]["should draw the code a draft is about below its heading, numbered"] = function()
  local state = state_with({ drafts = 1 })
  local list = list_of(state, function()
    return { lines = { "local x = 1", "\treturn x" }, lang = "lua" }
  end)
  eq(list.below, { "1  local x = 1", "2    return x" })
end

T["render"]["should leave an empty body empty, with a hint that is not text"] = function()
  local list = list_of(state_with({}))
  eq(list.lines, { "" })
  eq(list.shown, { "  Summary (optional)" })
  expect_no_match(list_of(state_with({ body = "Written." })).shown[1], "optional", true)
  -- Also over drafts.
  expect_match(list_of(state_with({ drafts = 1 })).shown[1], "Summary (optional)", true)
end

T["render"]["should keep every line within the width when paths and titles are long"] = function()
  local state = state_with({ drafts = 1 })
  state.review.drafts[1].anchor.path = string.rep("very/long/directory/", 8) .. "file.lua"
  state.review.drafts[1].body = string.rep("word ", 60)
  local info = vim.tbl_extend("force", INFO, { title = string.rep("Title ", 30), branch = string.rep("b", 120) })
  for _, width in ipairs({ 84, finish.WIDTH }) do
    for _, line in ipairs(finish.render_header(state, info, width).lines) do
      eq(vim.fn.strdisplaywidth(line) <= width, true)
    end
  end
  eq(vim.fn.strdisplaywidth(finish.draft_label(state, state.review.drafts[1])) <= 84, true)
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
end

T["unpushed"]["should name the commit it submits against and how many drafts move to the body"] = function()
  local state = unpushed_state({ drafts = 3, to_body = { "d1", "d3" } })
  eq(finish.state_sentence(state), "Comment on GitHub at e4f5a6b (2 drafts move to the body)")
  local send_line = finish.render_header(state, INFO, finish.WIDTH).lines[7]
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
  local list = list_of(state)
  expect_no_match(list.heads.d1, "body", true)
  expect_match(list.heads.d2, "a.lua:2  unpushed → body$")
end

T["unpushed"]["should not mention the body when GitHub is off"] = function()
  local state = unpushed_state({ drafts = 2, to_body = { "d2" }, has_prompt = true, agent = "pi" })
  eq(state.send.github, false)
  eq(finish.state_sentence(state), "Send to pi")
  eq(finish.state_body_count(state), 0)
  expect_no_match(list_of(state).heads.d2, "body", true)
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
  for _, width in ipairs({ 84, finish.WIDTH }) do
    for _, line in ipairs(finish.render_header(state, info, width).lines) do
      eq(vim.fn.strdisplaywidth(line) <= width, true)
    end
  end
  eq(vim.fn.strdisplaywidth(finish.draft_label(state, state.review.drafts[1])) <= 84, true)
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
  expect_match(list_of(state, nil, 2).heads.d1, "⠹ creating issue", true)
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
  local text = table.concat(list_of(state).below, "\n")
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
  local list = list_of(state)
  expect_match(list.heads.d1, "issue not created", true)
  eq(list.below, { "✗ not created: HTTP 410: Issues are disabled, <leader>i to retry" })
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

T["edit"] = MiniTest.new_set()

-- Apply the list's lines after `change`, as the screen does.
local function edit(state, change, opts)
  opts = opts or {}
  local list = opts.list or list_of(state)
  local lines = vim.deepcopy(opts.from or list.lines)
  change(lines)
  local archived = {}
  local blocks, removed = finish_list.edit_read(opts.from or list.lines, lines, list.headings, {
    inserting = opts.inserting == true,
    texts = vim.tbl_map(function(taken) return taken.draft.body end, state.taken),
  })
  if not blocks then
    return { refused = true }
  end
  local ok, err = finish.state_edit_apply(state, blocks, removed, function(draft)
    table.insert(archived, draft.id)
    if opts.archive_fails then
      return nil, "disk full"
    end
    return vim.fn.tempname()
  end)
  return { ok = ok, err = err, archived = archived, lines = finish_list.compose(blocks, list.headings), list = list }
end

local function draft_ids(state)
  return vim.tbl_map(function(draft) return draft.id end, state.review.drafts)
end

T["edit"]["should take text typed in the body and under a heading"] = function()
  local state = state_with({ drafts = 1 })
  local result = edit(state, function(lines)
    lines[1] = "Looks good."
    table.insert(lines, 6, "More.")
  end)
  eq(result.ok, true)
  eq(state.review.body, "Looks good.")
  eq(state.review.drafts[1].body, "Draft 1\nMore.")
end

T["edit"]["should delete the draft and its text when its heading line is deleted, and archive it first"] = function()
  local state = state_with({ drafts = 2, body = "Body." })
  local result = edit(state, function(lines)
    table.remove(lines, 3)
  end)
  eq(result.archived, { "d1" })
  eq(draft_ids(state), { "d2" })
  eq(state.review.body, "Body.")
  eq(result.lines, { "Body.", "", result.list.headings.d2, "", "Draft 2", "" })
end

T["edit"]["should delete every draft whose heading goes when scattered lines are deleted at once"] = function()
  local state = state_with({ drafts = 3, body = "Body." })
  local result = edit(state, function(lines) -- :g/a.lua/d
    for i = #lines, 1, -1 do
      if finish_list.heading_id(lines[i]) then
        table.remove(lines, i)
      end
    end
  end)
  eq(draft_ids(state), {})
  eq(state.review.body, "Body.")
  eq(result.lines, { "Body.", "" })
end

T["edit"]["should keep the draft when the archive cannot take it"] = function()
  local state = state_with({ drafts = 1 })
  local result = edit(state, function(lines) table.remove(lines, 3) end, { archive_fails = true })
  expect_match(result.err, "disk full", true)
  eq(draft_ids(state), { "d1" })
end

T["edit"]["should bring a deleted draft back, with its id, when its lines come back"] = function()
  local state = state_with({ drafts = 2 })
  local before = list_of(state)
  local result = edit(state, function(lines) table.remove(lines, 3) end)
  eq(draft_ids(state), { "d2" })
  edit(state, function(lines)
    for i = #lines, 1, -1 do lines[i] = nil end
    vim.list_extend(lines, before.lines)
  end, { list = before, from = result.lines })
  eq(draft_ids(state), { "d1", "d2" })
  eq(state.review.drafts[1].body, "Draft 1")
  eq(state.taken, {})
end

T["edit"]["should move a draft, text and all, when its heading is pasted elsewhere"] = function()
  local state = state_with({ drafts = 2 })
  local result = edit(state, function(lines) table.remove(lines, 3) end)
  edit(state, function(lines) table.insert(lines, result.list.headings.d1) end, { list = result.list, from = result.lines })
  eq(draft_ids(state), { "d2", "d1" })
  eq(state.review.drafts[2].body, "Draft 1")
end

T["edit"]["should refuse an edit that damages a heading"] = function()
  local cases = {
    { "typed into", function(lines) lines[3] = lines[3] .. "x" end },
    { "joined to the line above", function(lines) lines[2] = lines[2] .. " " .. table.remove(lines, 3) end },
    { "its id cut", function(lines) lines[3] = lines[3]:sub(4) end },
    { "copied", function(lines) table.insert(lines, lines[3]) end },
    { "replaced", function(lines) lines[3] = "something else" end },
  }
  for _, case in ipairs(cases) do
    local state = state_with({ drafts = 1 })
    eq({ case[1], edit(state, case[2]).refused }, { case[1], true })
    eq(draft_ids(state), { "d1" })
  end
  -- cc empties the line, or takes several lines, in insert mode.
  eq(edit(state_with({ drafts = 1 }), function(lines) table.remove(lines, 3) end, { inserting = true }).refused, true)
end

T["edit"]["should keep a draft's last text and hold back sending while its text is empty"] = function()
  local state = state_with({ drafts = 1 })
  edit(state, function(lines) lines[5] = "" end)
  eq(state.review.drafts[1].body, "Draft 1")
  expect_match(finish.state_blocker(state), "A comment has no text", true)
  edit(state, function(lines) lines[5] = "Again" end)
  eq(state.review.drafts[1].body, "Again")
  eq(finish.state_blocker(state), nil)
end

T["edit"]["should take the body but not the drafts while a submit is interrupted"] = function()
  local state = state_with({ drafts = 2 })
  state.review.submission = { state = "submitting", commit = "A", at = 1 }
  eq(edit(state, function(lines) lines[1] = "Summary" end).ok, true)
  eq(state.review.body, "Summary")
  expect_match(edit(state, function(lines) lines[5] = "changed" end).err, "frozen", true)
  expect_match(edit(state, function(lines) table.remove(lines, 3) end).err, "frozen", true)
  eq(state.review.drafts[1].body, "Draft 1")
  eq(draft_ids(state), { "d1", "d2" })
end

T["edit"]["should not delete a draft while an issue is made from it"] = function()
  local state = state_with({ drafts = 1 })
  finish.state_issue_begin(state, "d1")
  expect_match(edit(state, function(lines) table.remove(lines, 3) end).err, "an issue is being created", true)
  eq(draft_ids(state), { "d1" })
end

T["edit"]["should bring a comment's own text along when its heading is pasted between another's heading and text"] = function()
  local state = state_with({ drafts = 2, body = "Body." })
  local result = edit(state, function(lines) table.remove(lines, 3) end)
  -- p right after dd: the cursor is on the next heading (ddp).
  result = edit(state, function(lines) table.insert(lines, 4, result.list.headings.d1) end, { list = result.list, from = result.lines })
  eq(vim.tbl_map(function(d) return d.id .. " " .. d.body end, state.review.drafts), { "d2 Draft 2", "d1 Draft 1" })
  eq(state.review.body, "Body.")
end

T["edit"]["should leave the body whole when a heading is pasted above it"] = function()
  local state = state_with({ drafts = 2, body = "Body." })
  local result = edit(state, function(lines) table.remove(lines, 3) end)
  edit(state, function(lines) table.insert(lines, 1, result.list.headings.d1) end, { list = result.list, from = result.lines })
  eq(state.review.body, "Body.")
  eq(vim.tbl_map(function(d) return d.id .. " " .. d.body end, state.review.drafts), { "d1 Draft 1", "d2 Draft 2" })
end

T["edit"]["should take an earlier state as it is when undo removes a pasted heading"] = function()
  local headings = { d1 = finish_list.heading("d1", "one"), d2 = finish_list.heading("d2", "two") }
  local lines = { headings.d1, "body", headings.d2, "beta" }
  local blocks, removed = finish_list.edit_read(lines, { "body", headings.d2, "beta" }, headings, { history = true })
  eq(removed, { "d1" })
  eq(blocks, { body = { "body" }, drafts = { { id = "d2", lines = { "beta" } } } })
end

T["edit"]["should refuse to move a heading away from its text"] = function()
  local state = state_with({ drafts = 2 })
  eq(edit(state, function(lines) table.insert(lines, table.remove(lines, 3)) end).refused, true)
  eq(edit(state, function(lines) table.sort(lines) end).refused, true)
end

T["edit"]["should move a whole comment with its text"] = function()
  local state = state_with({ drafts = 2 })
  local result = edit(state, function(lines)
    for _ = 1, 4 do table.insert(lines, table.remove(lines, 3)) end
  end)
  eq(result.ok, true)
  eq(vim.tbl_map(function(d) return d.id .. " " .. d.body end, state.review.drafts), { "d2 Draft 2", "d1 Draft 1" })
end

T["edit"]["should allow a lone separator character in a comment"] = function()
  local state = state_with({ drafts = 1 })
  state.review.drafts[1].body = "x" .. finish_list.SEPARATOR .. "y"
  eq(edit(state, function(lines) lines[1] = "Summary" end).ok, true)
  eq(state.review.body, "Summary")
end

T["edit"]["should keep the first line's indentation"] = function()
  local state = state_with({ drafts = 1 })
  state.review.drafts[1].body = "    code()\n    more()"
  edit(state, function(lines) table.insert(lines, 7, "    last()") end)
  eq(state.review.drafts[1].body, "    code()\n    more()\n    last()")
end

T["edit"]["should keep the whole text, not its last letter, when a comment is backspaced away"] = function()
  local state = state_with({ drafts = 1 })
  state.text_before.d1 = "Draft 1"
  edit(state, function(lines) lines[5] = "D" end, { inserting = true })
  eq(state.review.drafts[1].body, "D")
  edit(state, function(lines) lines[5] = "" end, { inserting = true })
  eq(state.review.drafts[1].body, "Draft 1")
  expect_match(finish.state_blocker(state), "no text", true)
end

T["edit"]["should not send a comment's deleted text as an issue or into the body"] = function()
  local state = state_with({ drafts = 1 })
  edit(state, function(lines) lines[5] = "" end)
  expect_match(select(2, finish.state_issue_begin(state, "d1")), "no text", true)
  expect_match(select(2, finish.state_draft_body_move(state, "d1")), "no text", true)
  eq(state.review.body, "")
end

T["edit"]["should freeze a comment while an issue is made from it"] = function()
  local state = state_with({ drafts = 2 })
  finish.state_issue_begin(state, "d1")
  expect_match(edit(state, function(lines) lines[5] = "Draft 1 and more" end).err, "an issue is being created", true)
  expect_match(select(2, finish.state_draft_body_move(state, "d1")), "an issue is being created", true)
  eq(edit(state, function(lines) lines[9] = "Changed" end).ok, true)
end

T["edit"]["should delete none of several comments when one cannot be archived"] = function()
  local state = state_with({ drafts = 2 })
  local list = list_of(state)
  local blocks, removed = finish_list.edit_read(list.lines, { "" }, list.headings, {})
  local calls = 0
  local ok = finish.state_edit_apply(state, blocks, removed, function()
    calls = calls + 1
    if calls == 2 then return nil, "disk full" end
    return vim.fn.tempname()
  end)
  eq(ok, nil)
  eq(draft_ids(state), { "d1", "d2" })
end

T["unpushed"]["should use what the check found while sending once the send failed"] = function()
  local state = unpushed_state({ drafts = 1 })
  local found = state.unpushed
  state.unpushed = nil
  assert(finish.state_send_begin(state))
  eq(finish.state_unpushed_set(state, found), false)
  eq(state.unpushed, nil)
  finish.state_send_settle(state, "github", "offline")
  eq(state.unpushed, found)
end

T["render"]["should show the whole reason of a failure, wrapped"] = function()
  local state = state_with({ drafts = 1 })
  assert(finish.state_send_begin(state))
  local reason = "you already have a pending review on #18 (2 comments) that fathom did not start; GitHub allows one, so submit or discard it on GitHub, then retry"
  finish.state_send_settle(state, "github", reason)
  local lines = finish.render_header(state, INFO, finish.WIDTH).lines
  local text = vim.trim(table.concat(vim.list_slice(lines, 8), " "):gsub("%s+", " "))
  eq(text, "✗ " .. reason)
  for _, line in ipairs(lines) do
    eq(vim.fn.strdisplaywidth(line) <= finish.WIDTH, true)
  end
end

T["resume"] = MiniTest.new_set()

local function resumable(fields)
  local state = state_with({ drafts = 3 })
  state.review.body = "Now this"
  state.review.decision = "approve"
  interrupted(state, vim.tbl_extend("force", {
    review_id = "PRR_1",
    plan = {
      commit = "OLD",
      threads = { { key = "d1", path = "a.lua", line = 40, side = "RIGHT", body = "as sent" } },
      files = { { key = "d2", path = "a.lua", body = "`a.lua:35` far away" } },
      replies = {},
      in_body = { "d3" },
      body_entries = "- **[NOTE]** `c.lua:1` - kept",
    },
  }, fields or {}))
  return state
end

T["resume"]["should keep the recorded commit and places, with the body and decision of now"] = function()
  local plan = finish.state_submit_resumed(resumable())
  eq(plan.commit, "OLD")
  eq(plan.threads[1].line, 40)
  eq(plan.files[1].body, "`a.lua:35` far away")
  eq(plan.event, "APPROVE")
  eq(plan.body, "Now this\n\n- **[NOTE]** `c.lua:1` - kept")
end

T["resume"]["should not send a refused draft again after it moved into the body"] = function()
  local state = resumable()
  state.refused = { d2 = "GitHub did not place it" }
  assert(finish.state_draft_body_move(state, "d2"))
  local plan = finish.state_submit_resumed(state)
  eq(plan.files, {})
  eq(#plan.threads, 1)
  expect_match(plan.body, "^Now this\n\n%- .*%- %*%*%[NOTE%]%*%* `c.lua:1`")
end

T["resume"]["should give no plan when none is recorded, it is damaged, or it lacks a draft"] = function()
  eq(finish.state_submit_resumed(state_with({ drafts = 1 })), nil)
  local state = resumable()
  state.review.submission.plan = nil
  eq(finish.state_submit_resumed(state), nil)
  state = resumable()
  state.review.submission.plan.files = nil
  eq(finish.state_submit_resumed(state), nil)
  state = resumable()
  state.review.submission.plan.in_body = {}
  eq(finish.state_submit_resumed(state), nil)
end

T["resume"]["should leave the record alone when another submit of the PR is running"] = function()
  local state = resumable()
  state.review.submission.review_id = nil
  eq(finish.state_submit_failed(state, { in_flight = true }), false)
  eq(state.review.submission.state, "submitting")
end

T["resume"]["should mark a review submitted without some comments as done, keeping the drafts and what it lacks"] = function()
  local state = resumable()
  eq(finish.state_submit_failed(state, { submitted = { review_id = "PRR_1", lacks = "1 comment is not in it (b.lua)" } }), true)
  eq(state.review.submission.state, "done")
  eq(state.review.submission.lacks, "1 comment is not in it (b.lua)")
  eq(#state.review.drafts, 3)
  eq(finish.state_archive_blocker(state), nil)
end

return T
