local H = dofile("tests/helpers.lua")
local eq, neq, expect_match, expect_truthy = H.eq, H.neq, H.expect_match, H.expect_truthy

local storage = require("fathom.core.storage")
local review = require("fathom.core.review")
local cache = require("fathom.core.cache")

local root

local function pr_review(fields)
  return assert(review.review_new(vim.tbl_extend("force", { repo = "o/r", pr = 18, commit = "A", head = "feat" }, fields or {}), 100))
end

local function line_anchor(line, line_end)
  return { path = "a.lua", side = "RIGHT", line = line, line_end = line_end }
end

local function file_write_raw(path, content)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local file = assert(io.open(path, "wb"))
  file:write(content)
  file:close()
end

local function file_read_raw(path)
  local file = assert(io.open(path, "rb"))
  local content = file:read("*a")
  file:close()
  return content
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

T["review_new"] = MiniTest.new_set()

T["review_new"]["should start empty and pinned when given a pr and a commit"] = function()
  local r = pr_review()
  eq(r.kind, "pr")
  eq(r.commit, "A")
  eq(r.body, "")
  eq(r.decision, "comment")
  eq(r.drafts, {})
  eq(r.submission, nil)
  eq({ r.created, r.updated }, { 100, 100 })
end

T["review_new"]["should make a local review when given a branch and no pr"] = function()
  local r = assert(review.review_new({ repo = "o/r", branch = "feat/x", commit = "A" }))
  eq(r.kind, "local")
  eq(r.branch, "feat/x")
end

T["review_new"]["should refuse missing or bad fields"] = function()
  local cases = {
    { nil, "table" },
    { { pr = 1, commit = "A" }, "repo" },
    { { repo = "bad", pr = 1, commit = "A" }, "repo" },
    { { repo = "o/r", pr = 1 }, "commit" },
    { { repo = "o/r", pr = 1, commit = "" }, "commit" },
    { { repo = "o/r", commit = "A" }, "pr number or a branch" },
    { { repo = "o/r", pr = 0, commit = "A" }, "pr" },
    { { repo = "o/r", pr = "18", commit = "A" }, "pr" },
    { { repo = "o/r", branch = "", commit = "A" }, "pr number or a branch" },
  }
  for _, case in ipairs(cases) do
    local r, err = review.review_new(case[1])
    eq(r, nil)
    expect_match(err, case[2], true)
  end
end

T["drafts"] = MiniTest.new_set()

T["drafts"]["should give drafts stable ids that are never reused after a delete"] = function()
  local r = pr_review()
  local a = assert(review.review_draft_add(r, { body = "a", anchor = line_anchor(1) }))
  local b = assert(review.review_draft_add(r, { body = "b", anchor = line_anchor(2) }))
  eq({ a.id, b.id }, { "d1", "d2" })
  assert(review.review_draft_delete(r, "d2"))
  local c = assert(review.review_draft_add(r, { body = "c", anchor = line_anchor(3) }))
  eq(c.id, "d3")
end

T["drafts"]["should pin the anchor to the review's commit when the anchor names none"] = function()
  local r = pr_review()
  local draft = assert(review.review_draft_add(r, { body = "x", anchor = line_anchor(4, 6) }, 200))
  eq(draft.anchor, { commit = "A", path = "a.lua", side = "RIGHT", line = 4, line_end = 6 })
  eq(draft.type, "note")
  eq({ draft.created, draft.updated, r.updated }, { 200, 200, 200 })
end

T["drafts"]["should refuse an anchor on another commit"] = function()
  local r = pr_review()
  local draft, err = review.review_draft_add(r, { body = "x", anchor = { commit = "B", path = "a.lua" } })
  eq(draft, nil)
  expect_match(err, "pinned to A")
  eq(#r.drafts, 0)
end

T["drafts"]["should add a file-level draft when the anchor has only a path"] = function()
  local r = pr_review()
  local draft = assert(review.review_draft_add(r, { type = "issue", body = "x", anchor = { path = "a.lua" } }))
  eq(draft.anchor, { commit = "A", path = "a.lua" })
end

T["drafts"]["should add a reply draft without an anchor when it replies to a thread"] = function()
  local r = pr_review()
  local draft = assert(review.review_draft_add(r, { body = "agreed", reply_to = "PRRT_1" }))
  eq(draft.reply_to, "PRRT_1")
  eq(draft.anchor, nil)
end

T["drafts"]["should keep an anchor on a reply when one is given"] = function()
  local r = pr_review()
  local draft = assert(review.review_draft_add(r, { body = "x", reply_to = "PRRT_1", anchor = line_anchor(3) }))
  eq(draft.anchor.line, 3)
end

T["drafts"]["should refuse bad draft input"] = function()
  local r = pr_review()
  local cases = {
    { { body = "x" }, "anchor" },
    { { body = "", anchor = line_anchor(1) }, "body" },
    { { body = "   \n", anchor = line_anchor(1) }, "body" },
    { { anchor = line_anchor(1) }, "body" },
    { { type = "rant", body = "x", anchor = line_anchor(1) }, "type" },
    { { body = "x", anchor = { path = "" } }, "path" },
    { { body = "x", anchor = { path = "a.lua", line = 3 } }, "side" },
    { { body = "x", anchor = { path = "a.lua", side = "UP", line = 3 } }, "side" },
    { { body = "x", anchor = { path = "a.lua", side = "RIGHT", line = 0 } }, "line" },
    { { body = "x", anchor = { path = "a.lua", side = "RIGHT", line = 1.5 } }, "line" },
    { { body = "x", anchor = { path = "a.lua", side = "RIGHT", line = 5, line_end = 4 } }, "line_end" },
    { { body = "x", reply_to = "" }, "reply_to" },
    { "nope", "table" },
  }
  for _, case in ipairs(cases) do
    local draft, err = review.review_draft_add(r, case[1])
    eq(draft, nil)
    expect_match(err, case[2], true)
  end
  eq(#r.drafts, 0)
  eq(r.draft_id_next, 1)
end

T["drafts"]["should not keep a reference to the caller's anchor table"] = function()
  local r = pr_review()
  local given = line_anchor(1)
  review.review_draft_add(r, { body = "x", anchor = given })
  given.line = 99
  eq(r.drafts[1].anchor.line, 1)
end

T["drafts"]["should edit body and type and bump updated"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(1) }, 100)
  local draft = assert(review.review_draft_edit(r, "d1", { body = "y", type = "question" }, 300))
  eq({ draft.body, draft.type, draft.created, draft.updated }, { "y", "question", 100, 300 })
end

T["drafts"]["should refuse an edit to a missing draft, an empty body or an unknown type"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(1) })
  expect_match(select(2, review.review_draft_edit(r, "d9", { body = "y" })), "no draft")
  expect_match(select(2, review.review_draft_edit(r, "d1", { body = "" })), "body")
  expect_match(select(2, review.review_draft_edit(r, "d1", { type = "rant" })), "type")
  expect_match(select(2, review.review_draft_edit(r, "d1", nil)), "table")
  eq(r.drafts[1].body, "x")
end

T["drafts"]["should refuse to delete a missing draft"] = function()
  local r = pr_review()
  local ok, err = review.review_draft_delete(r, "d1")
  eq(ok, nil)
  expect_match(err, "no draft")
end

T["drafts"]["should move a draft to a new line on the same commit and clear outdated"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(1) })
  r.drafts[1].outdated = true
  local draft = assert(review.review_draft_move(r, "d1", { path = "b.lua", side = "LEFT", line = 9 }))
  eq(draft.anchor, { commit = "A", path = "b.lua", side = "LEFT", line = 9 })
  eq(draft.outdated, nil)
end

T["drafts"]["should refuse to move a draft to another commit or a bad anchor"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(1) })
  expect_match(select(2, review.review_draft_move(r, "d1", { commit = "B", path = "a.lua" })), "pinned")
  expect_match(select(2, review.review_draft_move(r, "d1", { path = "a.lua", line = 2 })), "side")
  expect_match(select(2, review.review_draft_move(r, "d2", { path = "a.lua" })), "no draft")
  eq(r.drafts[1].anchor.line, 1)
end

T["draft to body"] = MiniTest.new_set()

T["draft to body"]["should append a draft to the body as path:line and drop it"] = function()
  local r = pr_review()
  r.body = "Summary."
  assert(review.review_draft_add(r, { type = "issue", anchor = line_anchor(4, 6), body = "first\nsecond  " }))
  local entry = assert(review.review_draft_to_body(r, "d1", nil, 300))
  eq(entry, "- **[ISSUE]** `a.lua:4-6` - first\n  second")
  eq(r.body, "Summary.\n\n" .. entry)
  eq(r.drafts, {})
  eq(r.updated, 300)
end

T["draft to body"]["should list a second moved draft right under the first"] = function()
  local r = pr_review()
  assert(review.review_draft_add(r, { anchor = line_anchor(1), body = "one" }))
  assert(review.review_draft_add(r, { type = "question", anchor = { path = "b.lua" }, body = "two" }))
  assert(review.review_draft_add(r, { reply_to = "PRRT_1", body = "three" }))
  review.review_draft_to_body(r, "d1")
  review.review_draft_to_body(r, "d2")
  review.review_draft_to_body(r, "d3")
  eq(r.body, "- **[NOTE]** `a.lua:1` - one\n- **[QUESTION]** `b.lua` - two\n- **[NOTE]** three")
end

T["draft to body"]["should name the commit of an outdated draft's lines"] = function()
  local r = pr_review()
  assert(review.review_draft_add(r, { anchor = line_anchor(2), body = "stale" }))
  r.drafts[1].outdated = true
  r.commit = "B0000000000"
  assert(review.review_draft_add(r, { anchor = { commit = "B0000000000", path = "c.lua", side = "LEFT", line = 3 }, body = "fresh" }))
  review.review_draft_to_body(r, "d1")
  review.review_draft_to_body(r, "d2")
  eq(r.body, "- **[NOTE]** `a.lua:2` at A - stale\n- **[NOTE]** `c.lua:~3` - fresh")
end

T["draft to body"]["should refuse while a submit is recorded unless GitHub refused the draft"] = function()
  local r = pr_review()
  assert(review.review_draft_add(r, { anchor = line_anchor(1), body = "one" }))
  assert(review.review_submission_begin(r))
  expect_match(select(2, review.review_draft_to_body(r, "d1")), "frozen")
  assert(review.review_draft_to_body(r, "d1", { refused = true }))
  eq(r.drafts, {})
end

T["draft to body"]["should refuse after the review was submitted and for a missing draft"] = function()
  local r = pr_review()
  assert(review.review_draft_add(r, { anchor = line_anchor(1), body = "one" }))
  expect_match(select(2, review.review_draft_to_body(r, "d9")), "no draft")
  assert(review.review_submission_begin(r))
  assert(review.review_submission_finish(r, "PRR_1"))
  expect_match(select(2, review.review_draft_to_body(r, "d1", { refused = true })), "submitted")
  eq(#r.drafts, 1)
end

T["body and decision"] = MiniTest.new_set()

T["body and decision"]["should set the body and decision"] = function()
  local r = pr_review()
  assert(review.review_body_set(r, "Looks good overall."))
  assert(review.review_decision_set(r, "approve"))
  eq({ r.body, r.decision }, { "Looks good overall.", "approve" })
end

T["body and decision"]["should allow an empty body"] = function()
  local r = pr_review()
  review.review_body_set(r, "x")
  eq(review.review_body_set(r, ""), true)
end

T["body and decision"]["should refuse an unknown decision or a non-string body"] = function()
  local r = pr_review()
  eq(review.review_decision_set(r, "reject"), nil)
  eq(review.review_body_set(r, 3), nil)
  eq({ r.body, r.decision }, { "", "comment" })
end

T["carry"] = MiniTest.new_set()

local DIFF_A_B = table.concat({
  "diff --git a/a.lua b/a.lua",
  "--- a/a.lua",
  "+++ b/a.lua",
  "@@ -1,3 +1,4 @@",
  " one",
  "+inserted",
  " two",
  "-three",
  "diff --git a/old.lua b/new.lua",
  "similarity index 100%",
  "rename from old.lua",
  "rename to new.lua",
}, "\n") .. "\n"

T["carry"]["should move the review forward, follow movable drafts and mark the rest outdated"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "on two", anchor = line_anchor(2) })
  review.review_draft_add(r, { body = "on three", anchor = line_anchor(3) })
  review.review_draft_add(r, { body = "on file", anchor = { path = "old.lua" } })
  review.review_draft_add(r, { body = "reply", reply_to = "T1" })
  local result = assert(review.review_carry(r, "B", DIFF_A_B))
  eq(result, { carried = { "d1", "d3" }, outdated = { "d2" } })
  eq(r.commit, "B")
  eq(r.drafts[1].anchor, { commit = "B", path = "a.lua", side = "RIGHT", line = 3 })
  eq(r.drafts[2].outdated, true)
  eq(r.drafts[2].anchor.commit, "A")
  eq(r.drafts[3].anchor, { commit = "B", path = "new.lua" })
  eq(r.drafts[4].anchor, nil)
end

T["carry"]["should keep a draft outdated when the review moves again"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "on three", anchor = line_anchor(3) })
  review.review_carry(r, "B", DIFF_A_B)
  local result = review.review_carry(r, "C", "")
  eq(result.outdated, { "d1" })
  eq(r.drafts[1].anchor.commit, "A")
end

T["carry"]["should carry old-side drafts with the base diff and leave them when there is none"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "base two", anchor = { path = "a.lua", side = "LEFT", line = 2 } })
  review.review_draft_add(r, { body = "base three", anchor = { path = "a.lua", side = "LEFT", line = 3 } })
  review.review_draft_add(r, { body = "head two", anchor = line_anchor(2) })
  local result = assert(review.review_carry(r, "B", DIFF_A_B, nil, { base_diff = DIFF_A_B }))
  eq(result, { carried = { "d1", "d3" }, outdated = { "d2" } })
  eq(r.drafts[1].anchor, { commit = "B", path = "a.lua", side = "LEFT", line = 3 })
  eq(r.drafts[2].anchor.commit, "A")
  -- Without a base diff the base did not move: old-side lines stay put.
  r = pr_review()
  review.review_draft_add(r, { body = "base three", anchor = { path = "a.lua", side = "LEFT", line = 3 } })
  result = assert(review.review_carry(r, "B", DIFF_A_B))
  eq(result, { carried = { "d1" }, outdated = {} })
  eq(r.drafts[1].anchor, { commit = "B", path = "a.lua", side = "LEFT", line = 3 })
end

T["carry"]["should refuse to move without a target commit"] = function()
  local r = pr_review()
  eq(review.review_carry(r, "", DIFF_A_B), nil)
  eq(r.commit, "A")
end

T["unpushed"] = MiniTest.new_set()

-- `git diff A P`: A is the review's commit with an unpushed commit on top of
-- the PR head P. That commit added two lines to a.lua after line 2 and added
-- local.lua, so from A to P they are removed.
local DIFF_A_P = table.concat({
  "diff --git a/a.lua b/a.lua",
  "index 1111111..2222222 100644",
  "--- a/a.lua",
  "+++ b/a.lua",
  "@@ -1,6 +1,4 @@",
  " l1",
  " l2",
  "-NEW1",
  "-NEW2",
  " l3",
  " l4",
  "diff --git a/local.lua b/local.lua",
  "deleted file mode 100644",
  "index 3333333..0000000",
  "--- a/local.lua",
  "+++ /dev/null",
  "@@ -1,2 +0,0 @@",
  "-x",
  "-y",
  "",
}, "\n")

T["unpushed"]["should carry a line that is also on the pr head to its line there"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "on l3", anchor = line_anchor(5) })
  review.review_draft_add(r, { body = "on l6", anchor = line_anchor(8) })
  local plan = assert(review.review_unpushed_plan(r, DIFF_A_P, "P"))
  eq(plan.commit, "P")
  eq(plan.body_count, 0)
  eq(plan.placements[1], { id = "d1", kind = "carried", anchor = { commit = "P", path = "a.lua", side = "RIGHT", line = 3 } })
  eq(plan.by_id.d2.anchor.line, 6)
end

T["unpushed"]["should move a line that exists only in the unpushed commits to the body"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "on NEW1", anchor = line_anchor(3) })
  review.review_draft_add(r, { body = "l2 to NEW1", anchor = line_anchor(2, 3) })
  local plan = assert(review.review_unpushed_plan(r, DIFF_A_P, "P"))
  eq(plan.body_count, 2)
  eq(plan.by_id.d1.kind, "body")
  eq(plan.by_id.d1.anchor, nil)
  expect_match(plan.by_id.d1.reason, "a.lua:3")
  eq(plan.by_id.d2.kind, "body")
end

T["unpushed"]["should move drafts on a file that exists only in the unpushed commits to the body"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "line", anchor = { path = "local.lua", side = "RIGHT", line = 1 } })
  review.review_draft_add(r, { body = "file", anchor = { path = "local.lua" } })
  local plan = assert(review.review_unpushed_plan(r, DIFF_A_P, "P"))
  eq(plan.body_count, 2)
  eq(vim.tbl_map(function(p) return p.kind end, plan.placements), { "body", "body" })
end

T["unpushed"]["should carry every draft unchanged to the pr head when there are no unpushed commits"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "a", anchor = line_anchor(3, 4) })
  review.review_draft_add(r, { body = "b", anchor = { path = "b.lua" } })
  local plan = assert(review.review_unpushed_plan(r, "", "P"))
  eq(plan.body_count, 0)
  eq(plan.by_id.d1.anchor, { commit = "P", path = "a.lua", side = "RIGHT", line = 3, line_end = 4 })
  eq(plan.by_id.d2.anchor, { commit = "P", path = "b.lua" })
end

T["unpushed"]["should keep old-side lines and replies, which the unpushed commits do not touch"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "old", anchor = { path = "a.lua", side = "LEFT", line = 3 } })
  local reply = assert(review.review_draft_add(r, { body = "reply", reply_to = "PRRT_1" }))
  local plan = assert(review.review_unpushed_plan(r, DIFF_A_P, "P"))
  eq(plan.by_id.d1, { id = "d1", kind = "carried", anchor = { commit = "P", path = "a.lua", side = "LEFT", line = 3 } })
  eq(plan.by_id[reply.id], { id = reply.id, kind = "carried" })
  eq(plan.body_count, 0)
end

T["unpushed"]["should place old-side lines on the PR's old side when the review compares against another commit"] = function()
  local r = pr_review()
  local left = function(line)
    return { path = "a.lua", side = "LEFT", line = line }
  end
  review.review_draft_add(r, { body = "kept", anchor = left(2) })
  review.review_draft_add(r, { body = "gone", anchor = left(1) })
  review.review_draft_add(r, { body = "new side", anchor = { path = "a.lua", side = "RIGHT", line = 1 } })
  -- From the commit compared against back to where the PR began: line 1 was
  -- not there yet.
  local base_diff = table.concat({
    "diff --git a/a.lua b/a.lua",
    "--- a/a.lua",
    "+++ b/a.lua",
    "@@ -1,3 +1,2 @@",
    "-added",
    " l1",
    " l2",
    "",
  }, "\n")
  local plan = review.review_base_plan(r, base_diff, "P")
  eq(plan.body_count, 1)
  eq({ plan.by_id.d1.kind, plan.by_id.d1.anchor.line }, { "carried", 1 })
  eq(plan.by_id.d2.kind, "body")
  eq({ plan.by_id.d3.kind, plan.by_id.d3.anchor.line }, { "carried", 1 })
  eq(r.drafts[1].anchor.line, 2)
end

T["unpushed"]["should not change the review's drafts or commit"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "on l3", anchor = line_anchor(5) })
  local before = vim.deepcopy(r)
  assert(review.review_unpushed_plan(r, DIFF_A_P, "P"))
  eq(r, before)
end

T["unpushed"]["should refuse bad input"] = function()
  eq(review.review_unpushed_plan(nil, "", "P"), nil)
  eq(review.review_unpushed_plan({}, "", "P"), nil)
  local r = pr_review()
  local plan, err = review.review_unpushed_plan(r, "", "")
  eq(plan, nil)
  expect_match(err, "PR head")
  eq(review.review_unpushed_plan(r, "", nil), nil)
  -- Text that is not a diff carries everything as is.
  review.review_draft_add(r, { body = "x", anchor = line_anchor(1) })
  eq(assert(review.review_unpushed_plan(r, "not a diff", "P")).body_count, 0)
end

T["submit plan"] = MiniTest.new_set()

-- `git diff base...A`: a.lua changed around lines 2-4 and 20-21 (two hunks),
-- old.lua lost a line, b.lua is new.
local DIFF_PR = table.concat({
  "diff --git a/a.lua b/a.lua",
  "--- a/a.lua",
  "+++ b/a.lua",
  "@@ -1,4 +1,4 @@",
  " l1",
  "-l2",
  "+L2",
  " l3",
  " l4",
  "@@ -20,2 +20,3 @@",
  " l20",
  "+new",
  " l21",
  "diff --git a/old.lua b/old.lua",
  "--- a/old.lua",
  "+++ b/old.lua",
  "@@ -5,3 +5,2 @@",
  " k5",
  "-k6",
  " k7",
  "diff --git a/b.lua b/b.lua",
  "new file mode 100644",
  "--- /dev/null",
  "+++ b/b.lua",
  "@@ -0,0 +1,2 @@",
  "+b1",
  "+b2",
  "",
}, "\n")

T["submit plan"]["should make line threads for lines inside a hunk, single and multi-line"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "one", anchor = line_anchor(2) })
  review.review_draft_add(r, { type = "issue", body = "range", anchor = line_anchor(2, 4) })
  review.review_draft_add(r, { body = "old side", anchor = { path = "old.lua", side = "LEFT", line = 6 } })
  local plan = assert(review.review_submit_plan(r, DIFF_PR))
  eq(plan.commit, "A")
  eq(plan.event, "COMMENT")
  eq(plan.threads, {
    { key = "d1", path = "a.lua", line = 2, side = "RIGHT", body = "one" },
    { key = "d2", path = "a.lua", line = 4, side = "RIGHT", start_line = 2, start_side = "RIGHT", body = "**[ISSUE]** range" },
    { key = "d3", path = "old.lua", line = 6, side = "LEFT", body = "old side" },
  })
  eq(plan.files, {})
  eq(plan.body, "")
end

T["submit plan"]["should make a FILE thread for a line outside the diff, a range across hunks, and a file draft"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "far away", anchor = line_anchor(10) })
  review.review_draft_add(r, { body = "across", anchor = line_anchor(3, 21) })
  review.review_draft_add(r, { body = "whole file", anchor = { path = "b.lua" } })
  local plan = assert(review.review_submit_plan(r, DIFF_PR))
  eq(plan.threads, {})
  eq(plan.files, {
    { key = "d1", path = "a.lua", body = "`a.lua:10` far away" },
    { key = "d2", path = "a.lua", body = "`a.lua:3-21` across" },
    { key = "d3", path = "b.lua", body = "whole file" },
  })
end

T["submit plan"]["should append drafts on files outside the diff to the body as path:line"] = function()
  local r = pr_review()
  review.review_body_set(r, "Overall fine.\n")
  review.review_draft_add(r, { type = "question", body = "why this?\nsecond line", anchor = { path = "c.lua", side = "LEFT", line = 7 } })
  review.review_draft_add(r, { body = "file only", anchor = { path = "c.lua" } })
  local plan = assert(review.review_submit_plan(r, DIFF_PR))
  eq(plan.in_body, { "d1", "d2" })
  eq(plan.body, table.concat({
    "Overall fine.",
    "",
    "- **[QUESTION]** `c.lua:~7` - why this?",
    "  second line",
    "- **[NOTE]** `c.lua` - file only",
  }, "\n"))
end

T["submit plan"]["should send replies to their thread whatever their anchor"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "agreed", reply_to = "PRRT_9" })
  review.review_draft_add(r, { body = "anchored reply", reply_to = "PRRT_8", anchor = { path = "nowhere.lua" } })
  local plan = assert(review.review_submit_plan(r, DIFF_PR))
  eq(plan.replies, {
    { key = "d1", thread_id = "PRRT_9", body = "agreed" },
    { key = "d2", thread_id = "PRRT_8", body = "anchored reply" },
  })
  eq(plan.body, "")
end

T["submit plan"]["should map decisions to GitHub's events"] = function()
  local r = pr_review()
  review.review_body_set(r, "x")
  for decision, event in pairs({ comment = "COMMENT", changes = "REQUEST_CHANGES", approve = "APPROVE" }) do
    review.review_decision_set(r, decision)
    eq(assert(review.review_submit_plan(r, "")).event, event)
  end
end

T["review_submit_body"] = MiniTest.new_set()

T["review_submit_body"]["should stand in with the decision only where GitHub refuses an empty body"] = function()
  local none = { threads = {}, files = {}, replies = {} }
  local thread = { threads = { {} }, files = {}, replies = {} }
  local function body(decision, plan, text)
    return review.review_submit_body({ decision = decision, body = text or " " }, plan)
  end
  eq(body("comment", none), "I have reviewed these changes and have no comments.")
  eq(body("comment", thread), "")
  eq(body("changes", none), "I am requesting changes.")
  eq(body("changes", thread), "I am requesting changes.")
  eq(body("approve", none), "")
  eq(body("changes", none, "Rename it."), "Rename it.")
  eq(body("changes", vim.tbl_extend("force", none, { body_entries = "- `a:1` - x" })), "- `a:1` - x")
end

T["submit plan"]["should never send a line outside the diff inline, even when the diff is empty or not a diff"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(2) })
  for _, diff in ipairs({ "", "not a diff", {} }) do
    local plan = assert(review.review_submit_plan(r, diff))
    eq(plan.threads, {})
    eq(plan.files, {})
    eq(plan.in_body, { "d1" })
  end
end

T["submit plan"]["should carry drafts to the pr head and send unpushed-only lines to the body"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "on l3", anchor = line_anchor(5) })
  review.review_draft_add(r, { body = "on NEW1", anchor = line_anchor(3) })
  local unpushed = assert(review.review_unpushed_plan(r, DIFF_A_P, "P"))
  -- The PR's diff at P touches a.lua lines 1-4.
  local plan = assert(review.review_submit_plan(r, DIFF_PR, unpushed))
  eq(plan.commit, "P")
  eq(plan.threads, { { key = "d1", path = "a.lua", line = 3, side = "RIGHT", body = "on l3" } })
  eq(plan.in_body, { "d2" })
  eq(plan.body, "- **[NOTE]** `a.lua:3` - on NEW1")
end

T["submit plan"]["should refuse bad input"] = function()
  eq(review.review_submit_plan(nil, ""), nil)
  local r = pr_review()
  r.decision = "merge"
  expect_match(select(2, review.review_submit_plan(r, "")), "decision")
  r.decision = "comment"
  r.commit = ""
  expect_match(select(2, review.review_submit_plan(r, "")), "commit")
end

T["submission"] = MiniTest.new_set()

T["submission"]["should record submitting before the request and done after"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(1) })
  local submission = assert(review.review_submission_begin(r, 500))
  eq(submission, { state = "submitting", commit = "A", at = 500 })
  assert(review.review_submission_review_id_set(r, "PRR_1"))
  assert(review.review_submission_finish(r, nil, 600))
  eq(r.submission, { state = "done", commit = "A", at = 600, review_id = "PRR_1" })
end

T["submission"]["should mark the create as sent only while submitting"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(1) })
  local ok, err = review.review_submission_create_sent_set(r)
  eq(ok, nil)
  expect_match(err, "no submit in progress")
  review.review_submission_begin(r, 500)
  eq(r.submission.create_sent, nil)
  eq(review.review_submission_create_sent_set(r), true)
  eq(r.submission.create_sent, true)
  review.review_submission_finish(r, "PRR_1", 600)
  eq(review.review_submission_create_sent_set(r), nil)
end

T["submission"]["should refuse a second begin when one is recorded"] = function()
  local r = pr_review()
  review.review_submission_begin(r)
  local again, err = review.review_submission_begin(r)
  eq(again, nil)
  expect_match(err, "already submitting")
  review.review_submission_finish(r, "PRR_1")
  expect_match(select(2, review.review_submission_begin(r)), "already done")
end

T["submission"]["should freeze drafts while a submit is recorded"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(1) })
  review.review_submission_begin(r)
  expect_match(select(2, review.review_draft_add(r, { body = "y", anchor = line_anchor(2) })), "frozen")
  expect_match(select(2, review.review_draft_edit(r, "d1", { body = "z" })), "frozen")
  expect_match(select(2, review.review_draft_delete(r, "d1")), "frozen")
  expect_match(select(2, review.review_draft_move(r, "d1", line_anchor(5))), "frozen")
  expect_match(select(2, review.review_carry(r, "B", "")), "frozen")
  eq(#r.drafts, 1)
  eq(r.drafts[1].body, "x")
end

T["submission"]["should let the body and decision change while a submit is interrupted, not after it is done"] = function()
  local r = pr_review()
  review.review_submission_begin(r)
  -- An approve GitHub refused can become a comment: only the last request sends them.
  eq(review.review_body_set(r, "b"), true)
  eq(review.review_decision_set(r, "approve"), true)
  review.review_submission_finish(r, "PRR_1")
  expect_match(select(2, review.review_body_set(r, "c")), "frozen")
  expect_match(select(2, review.review_decision_set(r, "comment")), "frozen")
  eq({ r.body, r.decision }, { "b", "approve" })
end

T["submission"]["should refuse to begin while a draft is outdated"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(3) })
  review.review_carry(r, "B", DIFF_A_B)
  local submission, err = review.review_submission_begin(r)
  eq(submission, nil)
  expect_match(err, "d1")
  eq(r.submission, nil)
end

T["submission"]["should allow begin again after an outdated draft is moved"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(3) })
  review.review_carry(r, "B", DIFF_A_B)
  review.review_draft_move(r, "d1", line_anchor(4))
  expect_truthy(review.review_submission_begin(r))
end

T["submission"]["should clear an interrupted submit and unfreeze drafts"] = function()
  local r = pr_review()
  review.review_submission_begin(r)
  eq(review.review_submission_clear(r), true)
  eq(r.submission, nil)
  expect_truthy(review.review_draft_add(r, { body = "y", anchor = line_anchor(2) }))
end

T["submission"]["should refuse to clear a finished submit"] = function()
  local r = pr_review()
  review.review_submission_begin(r)
  review.review_submission_finish(r, "PRR_1")
  eq(review.review_submission_clear(r), nil)
  eq(r.submission.state, "done")
end

T["submission"]["should refuse finish or review id without a submit in progress"] = function()
  local r = pr_review()
  eq(review.review_submission_finish(r, "PRR_1"), nil)
  eq(review.review_submission_review_id_set(r, "PRR_1"), nil)
  review.review_submission_begin(r)
  eq(review.review_submission_review_id_set(r, ""), nil)
  eq(review.review_submission_finish(r, ""), nil)
end

T["persistence"] = MiniTest.new_set()

T["persistence"]["should round-trip a review with drafts and a submission"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(1, 2) })
  review.review_draft_add(r, { body = "file", anchor = { path = "b.lua" } })
  review.review_draft_add(r, { body = "reply", reply_to = "T1" })
  review.review_body_set(r, "body")
  review.review_submission_begin(r)
  eq(review.review_save(r), true)
  local loaded = assert(review.review_load_pr("o/r", 18))
  eq(loaded, r)
end

T["persistence"]["should write a version field and use the pr path"] = function()
  local r = pr_review()
  review.review_save(r)
  local raw = vim.json.decode(file_read_raw(storage.review_pr_path("o/r", 18)))
  eq(raw.version, review.VERSION)
end

T["persistence"]["should round-trip a local review under its branch path"] = function()
  local r = assert(review.review_new({ repo = "o/r", branch = "feat/x", commit = "A" }))
  review.review_save(r)
  eq(storage.file_exists(storage.review_local_path("o/r", "feat/x")), true)
  eq(review.review_load_local("o/r", "feat/x"), r)
end

T["persistence"]["should keep ids stable across a save and load"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(1) })
  review.review_draft_delete(r, "d1")
  review.review_save(r)
  local loaded = review.review_load_pr("o/r", 18)
  eq(review.review_draft_add(loaded, { body = "y", anchor = line_anchor(1) }).id, "d2")
end

T["persistence"]["should return nil and no error when there is no review"] = function()
  local loaded, err = review.review_load_pr("o/r", 18)
  eq(loaded, nil)
  eq(err, nil)
end

T["persistence"]["should return an error and leave the file when it is corrupt"] = function()
  local path = storage.review_pr_path("o/r", 18)
  file_write_raw(path, "{oops")
  local loaded, err = review.review_load_pr("o/r", 18)
  eq(loaded, nil)
  expect_match(err, "corrupt")
  eq(file_read_raw(path), "{oops")
end

T["persistence"]["should return an error and not overwrite when the file is from a newer version"] = function()
  local path = storage.review_pr_path("o/r", 18)
  local newer = vim.json.encode({ version = review.VERSION + 1, kind = "pr" })
  file_write_raw(path, newer)
  local loaded, err = review.review_load_pr("o/r", 18)
  eq(loaded, nil)
  expect_match(err, "newer")
  local ok = review.review_save(pr_review())
  eq(ok, nil)
  eq(file_read_raw(path), newer)
end

T["persistence"]["should return an error when the file has the wrong shape"] = function()
  local path = storage.review_pr_path("o/r", 18)
  local base = vim.json.decode(vim.json.encode(pr_review()))
  base.version = 1
  local function variant(change)
    local copy = vim.deepcopy(base)
    change(copy)
    return copy
  end
  local cases = {
    variant(function(d) d.drafts = "x" end),
    variant(function(d) d.kind = "weird" end),
    variant(function(d) d.commit = "" end),
    variant(function(d) d.decision = "maybe" end),
    variant(function(d) d.draft_id_next = nil end),
    variant(function(d) d.drafts = { { id = "d1", type = "note", body = "x" } } end),
    variant(function(d) d.drafts = { { type = "note", body = "x", anchor = { commit = "A", path = "a" } } } end),
    variant(function(d)
      d.drafts = {
        { id = "d1", type = "note", body = "x", anchor = { commit = "A", path = "a" } },
        { id = "d1", type = "note", body = "y", anchor = { commit = "A", path = "a" } },
      }
    end),
    variant(function(d) d.submission = { state = "maybe" } end),
    variant(function(d) d.pr = nil end),
  }
  for _, data in ipairs(cases) do
    file_write_raw(path, vim.json.encode(data))
    local loaded, err = review.review_load_pr("o/r", 18)
    eq(loaded, nil)
    expect_truthy(err)
  end
end

T["persistence"]["should refuse to save an invalid review"] = function()
  local r = pr_review()
  r.decision = "maybe"
  eq(review.review_save(r), nil)
  eq(storage.file_exists(storage.review_pr_path("o/r", 18)), false)
end

T["persistence"]["should refuse to load with a bad repo or pr"] = function()
  eq(review.review_load_pr("bad", 18), nil)
  eq(review.review_load_pr("o/r", -1), nil)
  eq(review.review_load_local("o/r", ""), nil)
end

T["archive"] = MiniTest.new_set()

T["archive"]["should move the review into the archive and remove the live file"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "x", anchor = line_anchor(1) })
  review.review_save(r)
  local archived = assert(review.review_archive(r, os.time({ year = 2026, month = 12, day = 10, hour = 15, min = 30, sec = 0 })))
  expect_match(archived, "/o%2Fr/archive/pr-18-20261210-153000.json", true)
  eq(storage.file_exists(storage.review_pr_path("o/r", 18)), false)
  eq(review.review_load_pr("o/r", 18), nil)
end

T["archive"]["should archive a review that was never saved"] = function()
  local archived = assert(review.review_archive(pr_review()))
  eq(storage.file_exists(archived), true)
end

T["archive"]["should not overwrite an archive made in the same second"] = function()
  local now = 1000
  local first = review.review_archive(pr_review(), now)
  local second = review.review_archive(pr_review(), now)
  neq(first, second)
  expect_match(second, "%-1%.json$")
  eq(#review.review_archive_list("o/r"), 2)
end

T["archive"]["should list archives newest first across prs"] = function()
  review.review_archive(pr_review({ pr = 7 }), 1000)
  review.review_archive(pr_review({ pr = 18 }), 3000)
  review.review_archive(pr_review({ pr = 9 }), 2000)
  local names = vim.tbl_map(vim.fs.basename, review.review_archive_list("o/r"))
  expect_match(names[1], "^pr%-18%-")
  expect_match(names[2], "^pr%-9%-")
  expect_match(names[3], "^pr%-7%-")
end

T["archive"]["should list nothing when there is no archive or the repo is bad"] = function()
  eq(review.review_archive_list("o/r"), {})
  eq(review.review_archive_list("bad"), {})
end

T["archive"]["should restore an archived review as the live one"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "keep me", anchor = line_anchor(1) })
  local archived = review.review_archive(r)
  local restored = assert(review.review_restore(archived))
  eq(restored.drafts[1].body, "keep me")
  eq(review.review_load_pr("o/r", 18).drafts[1].body, "keep me")
  eq(storage.file_exists(archived), false)
end

T["archive"]["should refuse to restore over a live review"] = function()
  local archived = review.review_archive(pr_review())
  local live = pr_review()
  review.review_draft_add(live, { body = "live", anchor = line_anchor(1) })
  review.review_save(live)
  local restored, err = review.review_restore(archived)
  eq(restored, nil)
  expect_match(err, "already")
  eq(review.review_load_pr("o/r", 18).drafts[1].body, "live")
  eq(storage.file_exists(archived), true)
end

T["archive"]["should archive a deleted draft alone, without its comment store link"] = function()
  local r = pr_review()
  r.body = "the body stays live"
  local draft = assert(review.review_draft_add(r, { type = "issue", body = "gone", anchor = line_anchor(4) }, 200))
  draft.source, draft.store_id = "store", "c1"
  local stamp = os.time({ year = 2026, month = 12, day = 11, hour = 9, min = 0, sec = 0 })
  local archived = assert(review.review_draft_archive(r, draft, stamp))
  expect_match(archived, "/o%2Fr/archive/pr-18-draft-20261211-090000.json", true)
  local read = assert(review.review_archive_read(archived))
  eq(read.archived_draft, true)
  eq(read.body, "")
  eq(#read.drafts, 1)
  eq({ read.drafts[1].body, read.drafts[1].type, read.drafts[1].source, read.drafts[1].store_id }, { "gone", "issue", nil, nil })
  eq(read.drafts[1].anchor, { commit = "A", path = "a.lua", side = "RIGHT", line = 4 })
  eq(review.review_archive_list("o/r"), { archived })
  -- The review itself is not touched.
  eq(#r.drafts, 1)
end

T["archive"]["should not overwrite a draft archived in the same second"] = function()
  local r = pr_review()
  local one = assert(review.review_draft_add(r, { body = "one", anchor = line_anchor(1) }))
  local two = assert(review.review_draft_add(r, { body = "two", anchor = line_anchor(2) }))
  local first = assert(review.review_draft_archive(r, one, 5000))
  local second = assert(review.review_draft_archive(r, two, 5000))
  neq(first, second)
  eq(#review.review_archive_list("o/r"), 2)
end

T["archive"]["should refuse to archive a damaged draft or a review without a repo"] = function()
  local r = pr_review()
  eq({ review.review_draft_archive(r, { id = "d9", type = "note", body = "no anchor" }) }, { nil, "draft d9 has no anchor" })
  eq({ review.review_draft_archive(r, nil) }, { nil, "no draft" })
  eq({ review.review_draft_archive(nil, { id = "d1" }) }, { nil, "no review" })
  local bad = vim.deepcopy(r)
  bad.repo = "not-a-slug"
  local draft = assert(review.review_draft_add(r, { body = "x", anchor = line_anchor(1) }))
  local path, err = review.review_draft_archive(bad, draft)
  eq(path, nil)
  expect_match(err, "owner/name")
  eq(review.review_archive_list("o/r"), {})
end

T["archive"]["should restore a deleted draft into the live review under a new id, keeping the body and decision"] = function()
  local r = pr_review()
  local deleted = assert(review.review_draft_add(r, { type = "question", body = "back", anchor = line_anchor(3) }))
  local archived = assert(review.review_draft_archive(r, deleted))
  assert(review.review_draft_delete(r, deleted.id))
  assert(review.review_draft_add(r, { body = "stays", anchor = line_anchor(1) }))
  r.body, r.decision = "live body", "changes"
  assert(review.review_save(r))
  local live = assert(review.review_restore(archived, 700))
  eq(vim.tbl_map(function(d) return d.body end, live.drafts), { "stays", "back" })
  eq(live.drafts[2].id, "d3")
  eq(live.drafts[2].type, "question")
  eq(live.drafts[2].updated, 700)
  eq(live.draft_id_next, 4)
  eq({ live.body, live.decision, live.archived_draft }, { "live body", "changes", nil })
  local saved = review.review_load_pr("o/r", 18)
  eq(#saved.drafts, 2)
  eq(saved.archived_draft, nil)
  eq(storage.file_exists(archived), false)
end

T["archive"]["should restore a deleted draft as the live review when there is none"] = function()
  local r = pr_review()
  local deleted = assert(review.review_draft_add(r, { body = "alone", anchor = line_anchor(2) }))
  local archived = assert(review.review_draft_archive(r, deleted))
  local live = assert(review.review_restore(archived))
  eq(live.drafts[1].body, "alone")
  eq(live.archived_draft, nil)
  eq(review.review_load_pr("o/r", 18).drafts[1].body, "alone")
  eq(storage.file_exists(archived), false)
end

T["archive"]["should restore a deleted draft as outdated when the review moved past its commit"] = function()
  local r = pr_review()
  local deleted = assert(review.review_draft_add(r, { body = "old line", anchor = line_anchor(2) }))
  local archived = assert(review.review_draft_archive(r, deleted))
  local moved = pr_review({ commit = "B" })
  assert(review.review_save(moved))
  local live = assert(review.review_restore(archived))
  eq(live.drafts[1].anchor.commit, "A")
  local ok, err = review.review_submittable(live)
  eq(ok, nil)
  expect_match(err, "outdated")
end

T["archive"]["should refuse to restore a deleted draft into a review being submitted, keeping the archive"] = function()
  local r = pr_review()
  local deleted = assert(review.review_draft_add(r, { body = "late", anchor = line_anchor(2) }))
  local archived = assert(review.review_draft_archive(r, deleted))
  assert(review.review_draft_delete(r, deleted.id))
  assert(review.review_draft_add(r, { body = "sent", anchor = line_anchor(1) }))
  assert(review.review_submission_begin(r))
  assert(review.review_save(r))
  local live, err = review.review_restore(archived)
  eq(live, nil)
  expect_match(err, "frozen")
  eq(#review.review_load_pr("o/r", 18).drafts, 1)
  eq(storage.file_exists(archived), true)
end

T["archive"]["should refuse to restore a draft that is not one"] = function()
  local r = pr_review()
  eq({ review.review_draft_restore(r, nil) }, { nil, "not a draft" })
  eq({ review.review_draft_restore(r, { type = "rant", body = "x", anchor = line_anchor(1) }) }, { nil, "not a draft" })
  eq({ review.review_draft_restore(r, { type = "note", body = "x" }) }, { nil, "the draft has no anchor" })
  local _, err = review.review_draft_restore(r, { type = "note", body = "x", anchor = { commit = "A", path = "a.lua", side = "UP", line = 1 } })
  expect_match(err, "side")
  eq(#r.drafts, 0)
  local reply = assert(review.review_draft_restore(r, { type = "note", body = "x", reply_to = "PRRT_1" }))
  eq(reply.reply_to, "PRRT_1")
end

T["archive"]["should keep a done submission and refuse a second submit when restoring a submitted review"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "sent", anchor = line_anchor(1) })
  review.review_submission_begin(r, 1000)
  review.review_submission_finish(r, "PRR_1", 1001)
  local restored = assert(review.review_restore(review.review_archive(r)))
  eq(restored.submission, { state = "done", review_id = "PRR_1", commit = r.commit, at = 1001 })
  eq(review.review_load_pr("o/r", 18).submission.state, "done")
  local ok, err = review.review_submission_begin(restored)
  eq(ok, nil)
  expect_match(err, "already done")
  local added, add_err = review.review_draft_add(restored, { body = "more", anchor = line_anchor(2) })
  eq(added, nil)
  expect_match(add_err, "frozen")
  local cleared, clear_err = review.review_submission_clear(restored)
  eq(cleared, nil)
  expect_match(clear_err, "submitted")
end

T["archive"]["should keep an interrupted submission so it is checked against github when restoring"] = function()
  local r = pr_review()
  review.review_submission_begin(r, 1000)
  review.review_submission_review_id_set(r, "PRR_2")
  local restored = assert(review.review_restore(review.review_archive(r)))
  eq(restored.submission.state, "submitting")
  eq(restored.submission.review_id, "PRR_2")
  eq(review.review_load_pr("o/r", 18).submission.state, "submitting")
  local ok, err = review.review_submission_begin(restored)
  eq(ok, nil)
  expect_match(err, "already submitting")
  eq(review.review_submission_clear(restored), true)
  eq(review.review_submittable(restored), true)
end

T["archive"]["should report an error when restoring a missing or corrupt archive"] = function()
  local missing, missing_err = review.review_restore(root .. "/nope.json")
  eq(missing, nil)
  expect_match(missing_err, "no archived review")
  local path = root .. "/bad.json"
  file_write_raw(path, "nope")
  local corrupt, corrupt_err = review.review_restore(path)
  eq(corrupt, nil)
  expect_match(corrupt_err, "corrupt")
end

T["rules"] = MiniTest.new_set()

T["rules"]["should leave drafts untouched when the cache is replaced"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "mine", anchor = line_anchor(1) })
  review.review_save(r)
  local before = file_read_raw(storage.review_pr_path("o/r", 18))
  cache.cache_replace("o/r", 18, { head_oid = "B", threads = { { id = "T1", path = "a.lua", line = 1 } } })
  cache.cache_replace("o/r", 18, { head_oid = "C" })
  eq(file_read_raw(storage.review_pr_path("o/r", 18)), before)
  eq(review.review_load_pr("o/r", 18).commit, "A")
end

T["rules"]["should keep every draft anchored to the pinned commit"] = function()
  local r = pr_review()
  review.review_draft_add(r, { body = "a", anchor = line_anchor(1) })
  review.review_draft_add(r, { body = "b", anchor = { path = "x" } })
  review.review_carry(r, "B", "")
  for _, draft in ipairs(r.drafts) do
    eq(draft.anchor.commit, r.commit)
  end
  eq(review.review_submittable(r), true)
end

T["archive"]["should take new drafts when a deleted draft was restored with no live review"] = function()
  for _, count in ipairs({ 1, 3 }) do
    local r = pr_review({ pr = count })
    for index = 1, count do
      assert(review.review_draft_add(r, { body = "draft " .. index, anchor = line_anchor(index) }))
    end
    local deleted = r.drafts[count]
    local archived = assert(review.review_draft_archive(r, deleted))
    assert(review.review_draft_delete(r, deleted.id))
    assert(review.review_archive(r))
    local restored = assert(review.review_restore(archived))
    assert(review.review_draft_add(restored, { body = "right away", anchor = line_anchor(9) }))
    assert(review.review_save(restored))
    for index = 1, 3 do
      local live = assert(review.review_load_pr("o/r", count))
      assert(review.review_draft_add(live, { body = "more " .. index, anchor = line_anchor(9) }))
      assert(review.review_save(live))
    end
    local live = assert(review.review_load_pr("o/r", count))
    eq({ #live.drafts, live.drafts[1].body, live.commit }, { 5, "draft " .. count, "A" })
  end
end

T["persistence"]["should take new drafts when a saved file counts behind the ids it holds"] = function()
  local r = pr_review()
  assert(review.review_draft_add(r, { body = "x", anchor = line_anchor(1) }))
  r.drafts[1].id, r.draft_id_next = "d7", 1
  assert(storage.json_write(storage.review_pr_path("o/r", 18), r, 1))
  local live = assert(review.review_load_pr("o/r", 18))
  eq(assert(review.review_draft_add(live, { body = "y", anchor = line_anchor(2) })).id, "d8")
end

T["archive"]["should keep a restored draft outdated through the next move when the review had moved past its commit"] = function()
  local r = pr_review()
  local deleted = assert(review.review_draft_add(r, { body = "line 5", anchor = line_anchor(5) }))
  local archived = assert(review.review_draft_archive(r, deleted))
  assert(review.review_draft_delete(r, deleted.id))
  assert(review.review_carry(r, "B", "diff --git a/a.lua b/a.lua\n--- a/a.lua\n+++ b/a.lua\n@@ -0,0 +1,2 @@\n+x\n+y\n"))
  assert(review.review_save(r))
  local live = assert(review.review_restore(archived))
  eq(live.drafts[1].outdated, true)
  eq(assert(review.review_carry(live, "C", "")).outdated, { live.drafts[1].id })
  eq({ live.drafts[1].anchor.commit, live.drafts[1].anchor.line, live.drafts[1].outdated }, { "A", 5, true })
  eq(review.review_submittable(live), nil)
end

T["archive"]["should restore an old-side draft as outdated when the base moved"] = function()
  local r = pr_review({ base = "base1" })
  local left = assert(review.review_draft_add(r, { body = "old", anchor = { path = "a.lua", side = "LEFT", line = 2 } }))
  local right = assert(review.review_draft_add(r, { body = "new", anchor = line_anchor(2) }))
  local paths = { assert(review.review_draft_archive(r, left)), assert(review.review_draft_archive(r, right)) }
  assert(review.review_save(pr_review({ base = "base2" })))
  assert(review.review_restore(paths[1]))
  local live = assert(review.review_restore(paths[2]))
  eq({ live.drafts[1].outdated, live.drafts[2].outdated }, { true, nil })
end

T["carry"]["should mark a draft outdated when it is on another commit than the review"] = function()
  local r = pr_review()
  local draft = assert(review.review_draft_add(r, { body = "x", anchor = line_anchor(5) }))
  draft.anchor.commit = "older"
  local result = assert(review.review_carry(r, "B", ""))
  eq({ result.carried, result.outdated }, { {}, { "d1" } })
  eq({ draft.outdated, draft.anchor.commit }, { true, "older" })
end

T["persistence"]["should save, archive and restore when the branch name is very long"] = function()
  local long = string.rep("\195\169", 60)
  local paths = {}
  for _, branch in ipairs({ long .. "a...main", long .. "b...main", string.rep("x", 240) }) do
    local r = assert(review.review_new({ repo = "o/r", branch = branch, commit = "A" }))
    local draft = assert(review.review_draft_add(r, { body = branch, anchor = line_anchor(1) }))
    assert(review.review_save(r))
    eq(assert(review.review_load_local("o/r", branch)).drafts[1].body, branch)
    assert(review.review_draft_archive(r, draft))
    paths[storage.review_local_path("o/r", branch)] = true
    assert(review.review_restore(assert(review.review_archive(r))))
  end
  eq(vim.tbl_count(paths), 3)
  -- Names that fit stay as they were.
  eq(storage.branch_slug(string.rep("x", 200)), string.rep("x", 200))
end

T["renamed file"] = MiniTest.new_set()

T["renamed file"]["should send comments on the old side under the name the pull request lists"] = function()
  local diff = table.concat({
    "diff --git a/old.lua b/new.lua", "similarity index 80%", "rename from old.lua", "rename to new.lua",
    "--- a/old.lua", "+++ b/new.lua", "@@ -1,3 +1,3 @@", " one", "-two", "+TWO", " three",
    -- Another file took the old name.
    "diff --git a/other.lua b/old.lua", "similarity index 90%", "rename from other.lua", "rename to old.lua",
    "--- a/other.lua", "+++ b/old.lua", "@@ -1,2 +1,2 @@", "-x", "+y", " z", "",
  }, "\n")
  local r = assert(review.review_new({ repo = "o/r", pr = 1, commit = "A" }))
  local function add(anchor)
    assert(review.review_draft_add(r, { type = "note", body = "b", anchor = anchor }))
  end
  add({ path = "old.lua", side = "LEFT", line = 2 })
  add({ path = "old.lua", side = "LEFT", line = 90 })
  add({ path = "old.lua", side = "RIGHT", line = 1 })
  add({ path = "new.lua", side = "RIGHT", line = 2 })
  local plan = assert(review.review_submit_plan(r, diff))
  eq(vim.tbl_map(function(t) return { t.path, t.side, t.line } end, plan.threads), {
    { "new.lua", "LEFT", 2 }, { "old.lua", "RIGHT", 1 }, { "new.lua", "RIGHT", 2 },
  })
  eq({ plan.files[1].path, plan.files[1].body }, { "new.lua", "`old.lua:~90` b" })
end

return T
