local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = H.eq, H.expect_match, H.expect_no_match

local thread_view = require("fathom.ui.thread")
local signs = require("fathom.ui.signs")
local finish = require("fathom.ui.finish")
local core_review = require("fathom.core.review")
local storage = require("fathom.core.storage")

local root

local SESSION = {
  repo = { slug = "o/r" },
  number = 18,
  pr_oid = "abc123",
  base = "origin/main",
  head = "feat",
}

local NOW = require("fathom.ui.overview").iso_time("2026-12-10T12:00:00Z")

local function item_with(thread_fields, drafts)
  local thread = vim.tbl_extend("force", {
    id = "T1",
    path = "a.lua",
    line = 4,
    side = "RIGHT",
    comments = {
      { author = "octocat", body = "Every module has its own notify. Could this live in one place?", created_at = "2026-12-10T10:00:00Z" },
      { author = "claude", body = "Moved to util.notify.", created_at = "2026-12-10T11:22:00Z" },
    },
  }, thread_fields or {})
  return signs.items_build({ threads = { thread } }, drafts or {}, { commit = "abc123" })[1]
end

local function text_of(canvas)
  return table.concat(canvas.lines, "\n")
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      root = vim.fn.tempname()
      storage.roots_set(root .. "/data", root .. "/cache")
    end,
    post_case = function()
      storage.roots_set(nil, nil)
      vim.fn.delete(root, "rf")
    end,
  },
})

T["render"] = MiniTest.new_set()

T["render"]["should show each comment's @author and time, apart by a dashed rule"] = function()
  local canvas = thread_view.render(item_with(), 60, { now = NOW })
  local text = text_of(canvas)
  expect_match(canvas.lines[1], "^ @octocat%s+2 hours ago$")
  expect_match(text, "Every module has its own notify.", true)
  expect_match(text, " " .. string.rep("╌", 58), true)
  expect_match(text, "@claude%s+38 min ago")
  eq(#canvas.entries, 2)
  eq(canvas.entries[1].first, 0)
  eq(canvas.entries[2].first, canvas.entries[1].last + 2)
end

T["render"]["should label your draft as sent with the review, with its type when not a note"] = function()
  local reply = { id = "d1", type = "issue", reply_to = "T1", body = "Check the health title." }
  local canvas = thread_view.render(item_with(nil, { reply }), 60, { now = NOW, viewer = "tjmisko" })
  local last = canvas.entries[3]
  expect_match(canvas.lines[last.first + 1], "^ @tjmisko  issue%s+draft, sent with the review$")
  eq(last.entry.draft, reply)
  expect_match(text_of(canvas), "Check the health title.", true)
end

T["render"]["should dim a resolved thread's text but not its authors"] = function()
  local canvas = thread_view.render(item_with({ resolved = true }), 60, { now = NOW })
  local muted_rows = {}
  for _, span in ipairs(canvas.spans) do
    if span[4] == "FathomMuted" and span[2] == 1 then
      muted_rows[span[1]] = true
    end
  end
  eq(muted_rows[1], true) -- the first comment's text
  eq(muted_rows[0], nil) -- its author line starts with the author
end

T["render"]["should wrap long text to the width and drop the time when the head does not fit"] = function()
  local canvas = thread_view.render(item_with({
    comments = { { author = "a-very-long-login-name", body = string.rep("word ", 30), created_at = "2026-12-10T10:00:00Z" } },
  }), 30, { now = NOW })
  for _, line in ipairs(canvas.lines) do
    eq(vim.fn.strdisplaywidth(line) <= 30, true)
  end
  expect_no_match(canvas.lines[1], "ago")
end

T["render"]["should render a draft of yours on its own lines as the only comment"] = function()
  local item = signs.items_build({}, {
    { id = "d1", type = "note", anchor = { commit = "abc123", path = "a.lua", side = "RIGHT", line = 2 }, body = "mine" },
  }, { commit = "abc123" })[1]
  local canvas = thread_view.render(item, 50, { viewer = nil })
  expect_match(canvas.lines[1], "^ @you%s+draft, sent with the review$")
  eq(canvas.lines[2], " mine")
end

T["title"] = MiniTest.new_set()

T["title"]["should name the line and the state with its sign"] = function()
  eq(thread_view.title(item_with()), { { " ◆ ", "FathomSignOpen" }, { "line 4  open ", "FathomMuted" } })
  eq(thread_view.title(item_with({ start_line = 2, resolved = true }))[2][1], "lines 2–4  resolved ")
  eq(thread_view.title(item_with({ line = vim.NIL, outdated = true }))[1][1], " ◌ ")
  eq(thread_view.title(item_with({ line = vim.NIL }))[2][1], "file  open ")
end

T["placement"] = MiniTest.new_set()

T["placement"]["should open under the line when it fits below"] = function()
  eq({ thread_view.placement(5, 40, 8) }, { "below", 8 })
end

T["placement"]["should open above the line near the bottom of the window"] = function()
  eq({ thread_view.placement(36, 40, 8) }, { "above", 8 })
end

T["placement"]["should cap the height and shorten it on the roomier side when neither fits"] = function()
  eq({ thread_view.placement(1, 60, 30) }, { "below", thread_view.HEIGHT_MAX })
  eq({ thread_view.placement(6, 12, 10) }, { "below", 4 })
  eq({ thread_view.placement(9, 12, 10) }, { "above", 6 })
  eq({ thread_view.placement(1, 2, 5) }, { "below", 1 })
  eq({ thread_view.placement(3, 40, 0) }, { "below", 1 })
end

T["reply_add"] = MiniTest.new_set()

T["reply_add"]["should start the review file with a reply draft when there is none"] = function()
  local draft = assert(thread_view.reply_add(SESSION, "PRRT_1", "  agreed  \n", 100))
  eq({ draft.id, draft.type, draft.reply_to, draft.body, draft.anchor }, { "d1", "note", "PRRT_1", "agreed", nil })
  local saved = assert(core_review.review_load_pr("o/r", 18))
  eq(saved.commit, "abc123")
  eq(#saved.drafts, 1)
  eq(saved.drafts[1].reply_to, "PRRT_1")
end

T["reply_add"]["should add to the review file it finds, keeping its drafts and body"] = function()
  local review = assert(core_review.review_new({ repo = "o/r", pr = 18, commit = "abc123" }))
  core_review.review_body_set(review, "Body")
  assert(core_review.review_draft_add(review, { reply_to = "PRRT_0", body = "earlier" }))
  assert(core_review.review_save(review))
  local draft = assert(thread_view.reply_add(SESSION, "PRRT_1", "second"))
  eq(draft.id, "d2")
  local saved = assert(core_review.review_load_pr("o/r", 18))
  eq(saved.body, "Body")
  eq(vim.tbl_map(function(d) return d.reply_to end, saved.drafts), { "PRRT_0", "PRRT_1" })
end

T["reply_add"]["should refuse a reply without text or without a thread"] = function()
  eq({ thread_view.reply_add(SESSION, "PRRT_1", "  \n ") }, { nil, "a reply needs text" })
  eq({ thread_view.reply_add(SESSION, "", "x") }, { nil, "no thread to reply to" })
  eq({ thread_view.reply_add(SESSION, nil, "x") }, { nil, "no thread to reply to" })
  eq(core_review.review_load_pr("o/r", 18), nil)
end

T["reply_add"]["should leave a review file it cannot read alone"] = function()
  local path = assert(storage.review_pr_path("o/r", 18))
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile({ "{ not json" }, path)
  local draft, err = thread_view.reply_add(SESSION, "PRRT_1", "x")
  eq(draft, nil)
  eq(type(err), "string")
  eq(vim.fn.readfile(path), { "{ not json" })
end

T["reply_add"]["should refuse while a submit is recorded, since drafts are frozen"] = function()
  local review = assert(core_review.review_new({ repo = "o/r", pr = 18, commit = "abc123" }))
  assert(core_review.review_submission_begin(review))
  assert(core_review.review_save(review))
  local draft, err = thread_view.reply_add(SESSION, "PRRT_1", "x")
  eq(draft, nil)
  expect_match(err, "frozen")
end

T["reply_add"]["should go into the submit plan as a reply, next to the line drafts in the same file"] = function()
  local drafts = require("fathom.drafts")
  assert(drafts.draft_add({ path = "a.lua", line = 2, type = "issue", body = "line two" }, drafts.target_of(SESSION)))
  assert(thread_view.reply_add(SESSION, "PRRT_7", "a reply from fathom"))
  local review = assert(core_review.review_load_pr("o/r", 18))
  local diff = table.concat({
    "diff --git a/a.lua b/a.lua",
    "--- a/a.lua",
    "+++ b/a.lua",
    "@@ -1,3 +1,3 @@",
    " one",
    "-two",
    "+TWO",
    " three",
    "",
  }, "\n")
  local plan = assert(core_review.review_submit_plan(review, diff))
  eq(plan.replies, { { key = "d2", thread_id = "PRRT_7", body = "a reply from fathom" } })
  eq(#plan.threads, 1)
  eq(plan.threads[1].body, "**[ISSUE]** line two")
end

T["reply_add"]["should refuse a second reply draft on the same thread, keeping the first"] = function()
  local first = assert(thread_view.reply_add(SESSION, "PRRT_1", "first"))
  local draft, err = thread_view.reply_add(SESSION, "PRRT_1", "second")
  eq(draft, nil)
  eq(err, "you have a reply draft on this thread; r edits it")
  local saved = assert(core_review.review_load_pr("o/r", 18))
  eq(vim.tbl_map(function(d) return d.body end, saved.drafts), { "first" })
  eq(saved.drafts[1].id, first.id)
  -- Another thread still takes one.
  assert(thread_view.reply_add(SESSION, "PRRT_2", "elsewhere"))
end

T["reply_draft_find"] = MiniTest.new_set()

T["reply_draft_find"]["should find your reply draft on a thread, the last when there are several"] = function()
  eq(thread_view.reply_draft_find(SESSION, "PRRT_1"), nil)
  local review = assert(core_review.review_new({ repo = "o/r", pr = 18, commit = "abc123" }))
  assert(core_review.review_draft_add(review, { reply_to = "PRRT_1", body = "older" }))
  assert(core_review.review_draft_add(review, { anchor = { path = "a.lua", side = "RIGHT", line = 1 }, body = "a line draft" }))
  assert(core_review.review_draft_add(review, { reply_to = "PRRT_1", body = "newer" }))
  assert(core_review.review_save(review))
  eq(thread_view.reply_draft_find(SESSION, "PRRT_1").body, "newer")
  eq(thread_view.reply_draft_find(SESSION, "PRRT_2"), nil)
  eq(thread_view.reply_draft_find(SESSION, ""), nil)
  eq(thread_view.reply_draft_find(SESSION, nil), nil)
end

T["reply_draft_find"]["should find nothing in a review file it cannot read"] = function()
  local path = assert(require("fathom.core.storage").review_pr_path("o/r", 18))
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile({ "{ not json" }, path)
  eq(thread_view.reply_draft_find(SESSION, "PRRT_1"), nil)
end

T["draft_edit"] = MiniTest.new_set()

T["draft_edit"]["should change a reply's text, and delete it when the text is empty"] = function()
  local draft = assert(thread_view.reply_add(SESSION, "PRRT_1", "first"))
  eq(thread_view.draft_edit(SESSION, draft.id, " changed "), "edited")
  eq(assert(core_review.review_load_pr("o/r", 18)).drafts[1].body, "changed")
  eq(thread_view.draft_edit(SESSION, draft.id, "   "), "deleted")
  eq(assert(core_review.review_load_pr("o/r", 18)).drafts, {})
end

T["draft_edit"]["should report a draft or review file that is not there"] = function()
  local result, err = thread_view.draft_edit(SESSION, "d1", "x")
  eq(result, nil)
  eq(err, "no review file")
  assert(thread_view.reply_add(SESSION, "PRRT_1", "first"))
  result, err = thread_view.draft_edit(SESSION, "d9", "x")
  eq(result, nil)
  expect_match(err, "no draft d9")
end

T["finish"] = MiniTest.new_set()

T["finish"]["should name the thread's author and place for a reply on the finish screen"] = function()
  local review = assert(core_review.review_new({ repo = "o/r", pr = 18, commit = "abc123" }))
  assert(core_review.review_draft_add(review, { reply_to = "PRRT_1", body = "agreed" }))
  assert(core_review.review_draft_add(review, { reply_to = "PRRT_GONE", body = "lost" }))
  local state = finish.state_new({
    review = review,
    threads = { { id = "PRRT_1", path = "lua/a.lua", line = 12, comments = { { author = "octocat", body = "?" } } }, "junk" },
  })
  eq(finish.state_reply_target(state, review.drafts[1]), { author = "octocat", location = "lua/a.lua:12" })
  eq(finish.state_reply_target(state, review.drafts[2]), {})
  eq(finish.draft_label(state, review.drafts[1]), "reply  to @octocat  lua/a.lua:12")
  eq(finish.draft_label(state, review.drafts[2]), "reply  to a thread")
end

T["finish"]["should treat a draft that is not a reply as before"] = function()
  local review = assert(core_review.review_new({ repo = "o/r", pr = 18, commit = "abc123" }))
  local draft = assert(core_review.review_draft_add(review, { type = "issue", anchor = { path = "a.lua", side = "RIGHT", line = 3 }, body = "x" }))
  local state = finish.state_new({ review = review })
  eq(finish.state_reply_target(state, draft), nil)
  eq(finish.draft_label(state, draft), "issue  a.lua:3")
end

T["markdown"] = MiniTest.new_set()

local FENCED = "Try:\n```lua\nif x then\n  y()\nend\n```\n- one\n- two"

T["markdown"]["should keep code and list items on their own lines in the float"] = function()
  local item = item_with({ comments = { { author = "octocat", body = FENCED } } })
  eq(vim.list_slice(thread_view.render(item, 60, { now = NOW }).lines, 2), {
    " Try:", " ▎ if x then", " ▎   y()", " ▎ end", " • one", " • two",
  })
end

T["markdown"]["should keep code and list items on their own lines in the virtual text, in one color when resolved"] = function()
  local function texts(fields)
    local item = item_with(vim.tbl_extend("force", { comments = { { author = "octocat", body = FENCED } } }, fields))
    local lines, groups = {}, {}
    for index, chunks in ipairs(signs.item_virt_lines(item, 60, NOW, nil)) do
      if index > 1 then
        table.insert(lines, table.concat(vim.tbl_map(function(chunk) return chunk[1] end, chunks)))
        for _, chunk in ipairs(vim.list_slice(chunks, 2)) do
          groups[chunk[2]] = true
        end
      end
    end
    return lines, groups
  end
  local lines, groups = texts({})
  eq(lines, { "  ▎ Try:", "  ▎ ▎ if x then", "  ▎ ▎   y()", "  ▎ ▎ end", "  ▎ • one", "  ▎ • two" })
  eq(groups.FathomCode, true)
  lines, groups = texts({ resolved = true })
  eq(#lines, 6)
  eq(groups, { FathomMuted = true })
end

return T
