-- Drafts in core review files: lookups at the cursor, and add / edit / delete
-- / move through a target, including what must never happen to a file that
-- cannot be read.
local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match

local drafts = require("fathom.drafts")
local core_review = require("fathom.core.review")
local storage = require("fathom.core.storage")

local root

local PR = { kind = "pr", repo = "o/r", pr = 7, commit = "abc" }
local WORKTREE = { kind = "local", repo = "local/app-1234abcd", key = "main", commit = "WORKTREE", base = "HEAD" }
local PINNED = { kind = "local", repo = "local/app-1234abcd", key = "a..b", commit = "b", base = "a" }

local function review_of(list)
  local review = assert(core_review.review_new({ repo = "o/r", pr = 7, commit = "abc" }))
  for _, fields in ipairs(list) do
    assert(core_review.review_draft_add(review, fields))
  end
  return review
end

local function line(path, side, first, last)
  return { anchor = { path = path, side = side, line = first, line_end = last }, body = path .. ":" .. first }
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

T["lookups"] = MiniTest.new_set()

T["lookups"]["should find the draft whose lines cover the cursor on its side"] = function()
  local review = review_of({ line("a.lua", "RIGHT", 3, 5), line("a.lua", "LEFT", 4) })
  eq(drafts.draft_at_line(review, "a.lua", "new", 3).id, "d1")
  eq(drafts.draft_at_line(review, "a.lua", "new", 5).id, "d1")
  eq(drafts.draft_at_line(review, "a.lua", "RIGHT", 4).id, "d1")
  eq(drafts.draft_at_line(review, "a.lua", "old", 4).id, "d2")
  eq(drafts.draft_at_line(review, "a.lua", "new", 6), nil)
  eq(drafts.draft_at_line(review, "a.lua", "old", 3), nil)
  eq(drafts.draft_at_line(review, "b.lua", "new", 3), nil)
end

T["lookups"]["should find nothing in a missing review or for a reply"] = function()
  eq(drafts.draft_at_line(nil, "a.lua", "new", 1), nil)
  local review = review_of({ { reply_to = "PRRT_1", body = "a reply" } })
  eq(drafts.draft_at_line(review, "a.lua", "new", 1), nil)
  eq(drafts.draft_file(review, "a.lua"), nil)
  eq(drafts.drafts_sorted(review), {})
end

T["lookups"]["should find overlapping ranges, touching ones included, in either order"] = function()
  local review = review_of({ line("a.lua", "RIGHT", 4, 6) })
  eq(drafts.draft_overlapping(review, "a.lua", "new", 1, 4).id, "d1")
  eq(drafts.draft_overlapping(review, "a.lua", "new", 6, 9).id, "d1")
  eq(drafts.draft_overlapping(review, "a.lua", "new", 9, 5).id, "d1")
  eq(drafts.draft_overlapping(review, "a.lua", "new", 1, 3), nil)
  eq(drafts.draft_overlapping(review, "a.lua", "new", 7, 9), nil)
  eq(drafts.draft_overlapping(review, "a.lua", "old", 4, 6), nil)
end

T["lookups"]["should keep a file draft off line 1 except as the cursor's fallback"] = function()
  local review = review_of({ { anchor = { path = "a.lua" }, body = "whole file" } })
  eq(drafts.draft_at_line(review, "a.lua", "new", 1), nil)
  eq(drafts.draft_overlapping(review, "a.lua", "new", 1, 9), nil)
  eq(drafts.draft_file(review, "a.lua").id, "d1")
  eq(drafts.draft_at_cursor(review, "a.lua", "new", 1).id, "d1")
  eq(drafts.draft_at_cursor(review, "a.lua", "new", 2), nil)
end

T["lookups"]["should prefer the line draft over the file draft on line 1"] = function()
  local review = review_of({ { anchor = { path = "a.lua" }, body = "whole file" }, line("a.lua", "RIGHT", 1) })
  eq(drafts.draft_at_cursor(review, "a.lua", "new", 1).id, "d2")
end

T["lookups"]["should sort by path, then line, with file drafts first"] = function()
  local review = review_of({ line("b.lua", "RIGHT", 2), line("a.lua", "RIGHT", 9), { anchor = { path = "a.lua" }, body = "file" }, line("a.lua", "LEFT", 3) })
  eq(vim.tbl_map(function(d) return d.id end, drafts.drafts_sorted(review)), { "d3", "d4", "d2", "d1" })
end

T["lookups"]["should describe a draft's location like the export does"] = function()
  local review = review_of({ line("a.lua", "RIGHT", 4), line("a.lua", "LEFT", 4, 6), { anchor = { path = "a.lua" }, body = "file" }, { reply_to = "T", body = "r" } })
  eq(vim.tbl_map(drafts.draft_location, review.drafts), { "a.lua:4", "a.lua:~4-~6", "a.lua", "reply" })
end

T["anchor_of"] = MiniTest.new_set()

T["anchor_of"]["should map sides, order the lines and drop a one-line range"] = function()
  eq(drafts.anchor_of("a.lua", "old", 5, 3), { path = "a.lua", side = "LEFT", line = 3, line_end = 5 })
  eq(drafts.anchor_of("a.lua", "new", 4, 4), { path = "a.lua", side = "RIGHT", line = 4 })
  eq(drafts.anchor_of("a.lua", nil, 2), { path = "a.lua", side = "RIGHT", line = 2 })
  eq(drafts.anchor_of("a.lua", "new", nil), { path = "a.lua" })
end

T["target_of"] = MiniTest.new_set()

T["target_of"]["should name a PR session's file by its number and a local session's by its target"] = function()
  eq(drafts.target_of({ repo = { slug = "o/r" }, number = 7, pr_oid = "abc", base = "origin/main", head = "feat" }), {
    kind = "pr", repo = "o/r", pr = 7, commit = "abc", base = "origin/main", head = "feat",
  })
  eq(drafts.target_of({ kind = "local", target = WORKTREE }), WORKTREE)
  eq(drafts.target_of(nil), nil)
  eq(drafts.target_of({ number = 7 }), nil)
end

T["changes"] = MiniTest.new_set()

T["changes"]["should start the review file with the first draft, pinned to the target's commit"] = function()
  local draft = assert(drafts.draft_add({ path = "a.lua", line = 2, type = "issue", body = "wrong" }, PR))
  eq(draft.anchor, { commit = "abc", path = "a.lua", side = "RIGHT", line = 2 })
  local saved = assert(core_review.review_load_pr("o/r", 7))
  eq(#saved.drafts, 1)
  eq(saved.drafts[1].body, "wrong")
end

T["changes"]["should keep a local review per key, on the working tree"] = function()
  assert(drafts.draft_add({ path = "a.lua", line = 1, body = "on main" }, WORKTREE))
  assert(drafts.draft_add({ path = "a.lua", line = 1, body = "on the range" }, PINNED))
  local main = assert(core_review.review_load_local(WORKTREE.repo, "main"))
  local range = assert(core_review.review_load_local(PINNED.repo, "a..b"))
  eq({ main.commit, main.drafts[1].anchor.commit, main.drafts[1].body }, { "WORKTREE", "WORKTREE", "on main" })
  eq({ range.commit, range.drafts[1].body }, { "b", "on the range" })
end

T["changes"]["should refuse a draft without a file or text and write nothing"] = function()
  eq({ drafts.draft_add({ line = 1, body = "x" }, PR) }, { nil, "a draft needs a file" })
  eq({ drafts.draft_add({ path = "", body = "x" }, PR) }, { nil, "a draft needs a file" })
  eq({ drafts.draft_add({ path = "a.lua", body = "  " }, PR) }, { nil, "a draft needs a body" })
  eq({ drafts.draft_add("nope", PR) }, { nil, "a draft needs a file" })
  eq(core_review.review_load_pr("o/r", 7), nil)
end

T["changes"]["should edit the type and text, and refuse to empty a draft"] = function()
  local draft = assert(drafts.draft_add({ path = "a.lua", line = 2, body = "first" }, PR))
  assert(drafts.draft_edit(draft.id, { type = "question", body = "second" }, PR))
  local saved = assert(core_review.review_load_pr("o/r", 7))
  eq({ saved.drafts[1].type, saved.drafts[1].body }, { "question", "second" })
  local edited, err = drafts.draft_edit(draft.id, { body = " " }, PR)
  eq(edited, nil)
  expect_match(err, "delete it instead", true)
  eq({ drafts.draft_edit("d9", { body = "x" }, PR) }, { nil, "no draft d9" })
end

T["changes"]["should delete into the archive, from where restore brings the draft back"] = function()
  local draft = assert(drafts.draft_add({ path = "a.lua", line = 2, body = "keep me somewhere" }, WORKTREE))
  assert(drafts.draft_delete(draft.id, WORKTREE))
  eq(#assert(core_review.review_load_local(WORKTREE.repo, "main")).drafts, 0)
  local archived = core_review.review_archive_list(WORKTREE.repo)
  eq(#archived, 1)
  local restored = assert(core_review.review_restore(archived[1]))
  eq(restored.drafts[1].body, "keep me somewhere")
end

T["changes"]["should not delete a draft that is not there, or while a submit is recorded"] = function()
  eq({ drafts.draft_delete("d1", PR) }, { nil, "no draft d1" })
  local draft = assert(drafts.draft_add({ path = "a.lua", line = 2, body = "frozen" }, PR))
  local review = assert(core_review.review_load_pr("o/r", 7))
  assert(core_review.review_submission_begin(review))
  assert(core_review.review_save(review))
  eq({ drafts.draft_delete(draft.id, PR) }, { nil, "the review is being submitted; drafts are frozen" })
  eq(core_review.review_archive_list("o/r"), {})
end

T["changes"]["should move a draft and clear its outdated mark"] = function()
  local draft = assert(drafts.draft_add({ path = "a.lua", line = 2, body = "here" }, PR))
  local review = assert(core_review.review_load_pr("o/r", 7))
  review.drafts[1].outdated = true
  assert(core_review.review_save(review))
  assert(drafts.draft_move(draft.id, { path = "b.lua", side = "LEFT", line = 7 }, PR))
  local moved = assert(core_review.review_load_pr("o/r", 7)).drafts[1]
  eq({ moved.anchor.path, moved.anchor.side, moved.anchor.line, moved.outdated }, { "b.lua", "LEFT", 7, nil })
end

T["changes"]["should leave a review file it cannot read alone"] = function()
  local path = storage.review_pr_path("o/r", 7)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile({ "{ not json" }, path)
  local draft, err = drafts.draft_add({ path = "a.lua", line = 1, body = "x" }, PR)
  eq(draft, nil)
  expect_match(err, "corrupt", true)
  eq(vim.fn.readfile(path), { "{ not json" })
end

T["relocate"] = MiniTest.new_set()

T["relocate"]["should move working-tree drafts to the lines their file put them on"] = function()
  local one = assert(drafts.draft_add({ path = "a.lua", line = 2, body = "one" }, WORKTREE))
  local two = assert(drafts.draft_add({ path = "a.lua", line = 4, line_end = 6, body = "two" }, WORKTREE))
  eq(drafts.drafts_relocate({ [one.id] = { line = 3 }, [two.id] = { line = 5, line_end = 7 } }, WORKTREE), 2)
  local saved = assert(core_review.review_load_local(WORKTREE.repo, "main"))
  eq({ saved.drafts[1].anchor.line, saved.drafts[2].anchor.line, saved.drafts[2].anchor.line_end }, { 3, 5, 7 })
end

T["relocate"]["should never move drafts pinned to a commit, or move nothing"] = function()
  local draft = assert(drafts.draft_add({ path = "a.lua", line = 2, body = "pinned" }, PINNED))
  eq(drafts.drafts_relocate({ [draft.id] = { line = 9 } }, PINNED), 0)
  eq(assert(core_review.review_load_local(PINNED.repo, "a..b")).drafts[1].anchor.line, 2)
  eq(drafts.drafts_relocate({}, WORKTREE), 0)
  eq(drafts.drafts_relocate({ d9 = { line = 1 } }, WORKTREE), 0)
end

T["relocate"]["should leave an outdated draft outdated when the lines above it change"] = function()
  local kept = assert(drafts.draft_add({ path = "a.lua", line = 3, body = "fine" }, WORKTREE))
  local stale = assert(drafts.draft_add({ path = "a.lua", line = 5, body = "stale" }, WORKTREE))
  local review = assert(drafts.review_load(WORKTREE))
  core_review.review_draft_find(review, stale.id).outdated = true
  assert(core_review.review_save(review))
  eq(drafts.drafts_relocate({ [kept.id] = { line = 4 }, [stale.id] = { line = 6 } }, WORKTREE), 1)
  review = assert(drafts.review_load(WORKTREE))
  eq(core_review.review_draft_find(review, kept.id).anchor.line, 4)
  local after = core_review.review_draft_find(review, stale.id)
  eq({ after.anchor.line, after.outdated }, { 5, true })
end

T["drafts_relocate"] = MiniTest.new_set()

T["drafts_relocate"]["should leave an outdated draft alone, so a write never calls it fixed"] = function()
  local one = assert(drafts.draft_add({ path = "a.lua", line = 2, body = "one" }, WORKTREE))
  local review = assert(drafts.review_load(WORKTREE))
  review.drafts[1].outdated = true
  assert(core_review.review_save(review))
  eq(drafts.drafts_relocate({ [one.id] = { line = 5 } }, WORKTREE), 0)
  local draft = assert(drafts.review_load(WORKTREE)).drafts[1]
  eq({ draft.outdated, draft.anchor.line }, { true, 2 })
end

T["drafts_relocate"]["should give the reason when the moved lines cannot be saved"] = function()
  local one = assert(drafts.draft_add({ path = "a.lua", line = 2, body = "one" }, WORKTREE))
  local save = core_review.review_save
  core_review.review_save = function()
    return nil, "disk full"
  end
  local moved, err = drafts.drafts_relocate({ [one.id] = { line = 5 } }, WORKTREE)
  core_review.review_save = save
  eq({ moved, err }, { 0, "disk full" })
end

T["review_archive_current"] = MiniTest.new_set()

T["review_archive_current"]["should name the finish screen's send key when a submit was interrupted"] = function()
  local review = review_of({ line("a.lua", "RIGHT", 1) })
  assert(core_review.review_submission_begin(review))
  assert(core_review.review_save(review))
  local target_current = drafts.target_current
  drafts.target_current = function()
    return PR
  end
  local archived, err = drafts.review_archive_current()
  drafts.target_current = target_current
  eq(archived, nil)
  expect_match(err, "resume it (<leader>Enter on the finish screen)", true)
end

T["moved elsewhere"] = MiniTest.new_set()

T["moved elsewhere"]["should refuse a comment when another Neovim moved the review to another commit"] = function()
  local one = assert(drafts.draft_add({ path = "a.lua", line = 2, body = "one" }, PR))
  local review = assert(drafts.review_load(PR))
  review.commit = "ffffff1234"
  review.drafts[1].anchor.commit = "ffffff1234"
  assert(core_review.review_save(review))
  local added, err = drafts.draft_add({ path = "a.lua", line = 9, body = "lines of the old commit" }, PR)
  eq(added, nil)
  expect_match(err, "moved to ffffff1 in another Neovim", true)
  eq(drafts.draft_move(one.id, { path = "a.lua", side = "RIGHT", line = 9 }, PR), nil)
  eq(#assert(drafts.review_load(PR)).drafts, 1)
end

return T
