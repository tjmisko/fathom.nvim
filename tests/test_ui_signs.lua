local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = H.eq, H.expect_match, H.expect_no_match

local signs = require("fathom.ui.signs")
local config = require("fathom.config")

local function thread(fields)
  return vim.tbl_extend("force", {
    id = "T1",
    path = "a.lua",
    line = 4,
    side = "RIGHT",
    resolved = false,
    outdated = false,
    comments = { { id = "C1", author = "octocat", body = "Why?", created_at = "2026-12-10T10:00:00Z", state = "SUBMITTED" } },
  }, fields or {})
end

-- anchor = false: a draft without an anchor (a reply).
local function draft(fields)
  local out = vim.tbl_extend("force", {
    id = "d1",
    type = "note",
    anchor = { commit = "A", path = "a.lua", side = "RIGHT", line = 2 },
    body = "mine",
  }, fields or {})
  if out.anchor == false then
    out.anchor = nil
  end
  return out
end

local function keys(items)
  return vim.tbl_map(function(item)
    return item.key
  end, items)
end

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      config.setup({})
    end,
  },
})

T["thread_location"] = MiniTest.new_set()

T["thread_location"]["should span start_line to line on the thread's side when both are given"] = function()
  eq(signs.thread_location({ line = 7, start_line = 5, side = "LEFT" }), { line = 5, line_end = 7, side = "LEFT" })
end

T["thread_location"]["should use the original lines when GitHub dropped line for an outdated thread"] = function()
  eq(signs.thread_location({ line = vim.NIL, original_line = 9, original_start_line = 8 }), { line = 8, line_end = 9, side = "RIGHT" })
end

T["thread_location"]["should have no lines when the thread is file-level"] = function()
  eq(signs.thread_location({ subject_type = "FILE" }), { side = "RIGHT" })
end

T["thread_location"]["should ignore a start line after the line and lines that are not positive integers"] = function()
  eq(signs.thread_location({ line = 3, start_line = 6 }), { line = 3, line_end = 3, side = "RIGHT" })
  eq(signs.thread_location({ line = 0 }), { side = "RIGHT" })
  eq(signs.thread_location({ line = 2.5 }), { side = "RIGHT" })
  eq(signs.thread_location({ line = "4" }), { side = "RIGHT" })
  eq(signs.thread_location({ line = 4, side = "middle" }).side, "RIGHT")
end

T["state"] = MiniTest.new_set()

T["state"]["should be open, resolved or outdated by the thread's flags with resolved first"] = function()
  eq(signs.thread_state({}), "open")
  eq(signs.thread_state({ outdated = true }), "outdated")
  eq(signs.thread_state({ resolved = true }), "resolved")
  eq(signs.thread_state({ resolved = true, outdated = true }), "resolved")
end

T["state"]["should mark a draft outdated when flagged or anchored off the review's commit"] = function()
  eq(signs.draft_state(draft(), "A"), "draft")
  eq(signs.draft_state(draft({ outdated = true }), "A"), "outdated")
  eq(signs.draft_state(draft(), "B"), "outdated")
  eq(signs.draft_state(draft({ anchor = false, reply_to = "T1" }), "B"), "draft")
  eq(signs.draft_state(draft(), nil), "draft")
end

T["items_build"] = MiniTest.new_set()

T["items_build"]["should build one item per thread and per anchored draft, sorted by path and line"] = function()
  local items = signs.items_build({
    threads = {
      thread({ id = "T2", path = "b.lua", line = 1 }),
      thread({ id = "T1", line = 4 }),
    },
  }, { draft({ id = "d1" }), draft({ id = "d2", anchor = { commit = "A", path = "b.lua", side = "LEFT", line = 9 } }) }, { commit = "A" })
  eq(keys(items), { "d:d1", "t:T1", "t:T2", "d:d2" })
  eq({ items[2].kind, items[2].state, items[2].line, items[2].line_end, items[2].side }, { "thread", "open", 4, 4, "RIGHT" })
  eq({ items[4].kind, items[4].state, items[4].side }, { "draft", "draft", "LEFT" })
end

T["items_build"]["should put a reply draft into its thread instead of an item of its own"] = function()
  local reply = draft({ id = "d3", anchor = false, reply_to = "T1", body = "agreed" })
  local items = signs.items_build({ threads = { thread() } }, { reply }, { commit = "A" })
  eq(keys(items), { "t:T1" })
  eq(items[1].drafts, { reply })
end

T["items_build"]["should skip a reply whose thread is not cached unless it has an anchor"] = function()
  local items = signs.items_build({ threads = {} }, {
    draft({ id = "d1", anchor = false, reply_to = "GONE" }),
    draft({ id = "d2", reply_to = "GONE" }),
  }, { commit = "A" })
  eq(keys(items), { "d:d2" })
end

T["items_build"]["should leave out pending comments and threads that have nothing else"] = function()
  local items = signs.items_build({
    threads = {
      thread({ id = "T1", comments = { { author = "me", body = "pending", state = "PENDING" } } }),
      thread({ id = "T2", comments = { { author = "octocat", body = "seen" }, { author = "me", body = "pending", state = "PENDING" } } }),
    },
  }, {})
  eq(keys(items), { "t:T2" })
  eq(#items[1].comments, 1)
end

T["items_build"]["should draw file-level threads and drafts on line 1 marked as file"] = function()
  local items = signs.items_build({ threads = { thread({ line = vim.NIL, subject_type = "FILE" }) } }, {
    draft({ anchor = { commit = "A", path = "a.lua" } }),
  }, { commit = "A" })
  eq(vim.tbl_map(function(item)
    return { item.key, item.line, item.line_end, item.file }
  end, items), { { "t:T1", 1, 1, true }, { "d:d1", 1, 1, true } })
end

T["items_build"]["should mark outdated and resolved threads and outdated drafts"] = function()
  local items = signs.items_build({
    threads = { thread({ id = "T1", outdated = true, line = vim.NIL, original_line = 3 }), thread({ id = "T2", resolved = true, line = 8 }) },
  }, { draft({ id = "d1", outdated = true, anchor = { commit = "A", path = "a.lua", side = "RIGHT", line = 5 } }) }, { commit = "A" })
  eq(vim.tbl_map(function(item)
    return { item.key, item.state }
  end, items), { { "t:T1", "outdated" }, { "d:d1", "outdated" }, { "t:T2", "resolved" } })
end

T["items_build"]["should survive a missing snapshot and damaged entries"] = function()
  eq(signs.items_build(nil, nil), {})
  eq(signs.items_build({ threads = "nope" }, "nope"), {})
  local items = signs.items_build({
    threads = { "x", thread({ id = "" }), thread({ path = "" }), thread({ comments = "x" }), thread({ id = "T9" }), thread({ id = "T9", line = 1 }) },
  }, { draft({ id = "" }), draft({ anchor = { path = "" } }), draft({ id = "d5", anchor = { commit = "A", path = "a.lua", side = "RIGHT", line = 6, line_end = 2 } }) })
  eq(keys(items), { "t:T9", "d:d5" })
  eq({ items[2].line, items[2].line_end }, { 6, 6 })
end

T["items_at"] = MiniTest.new_set()

T["items_at"]["should find the items covering a line on one side, threads first"] = function()
  local items = signs.items_build({ threads = { thread({ line = 6, start_line = 4 }) } }, {
    draft({ anchor = { commit = "A", path = "a.lua", side = "RIGHT", line = 5 } }),
    draft({ id = "d2", anchor = { commit = "A", path = "a.lua", side = "LEFT", line = 5 } }),
  }, { commit = "A" })
  eq(keys(signs.items_at(items, "a.lua", "RIGHT", 5)), { "t:T1", "d:d1" })
  eq(keys(signs.items_at(items, "a.lua", "LEFT", 5)), { "d:d2" })
  eq(keys(signs.items_at(items, "a.lua", "RIGHT", 7)), {})
  eq(keys(signs.items_at(items, "b.lua", "RIGHT", 5)), {})
end

T["navigation"] = MiniTest.new_set()

local function nav_items()
  return signs.items_build({
    threads = { thread({ id = "T1", path = "z.lua", line = 3 }), thread({ id = "T2", path = "a.lua", line = 10 }) },
  }, {
    draft({ id = "d1", anchor = { commit = "A", path = "z.lua", side = "RIGHT", line = 3 } }),
    draft({ id = "d2", anchor = { commit = "A", path = "a.lua", side = "RIGHT", line = 2 } }),
    draft({ id = "d3", anchor = { commit = "A", path = "notes.md", side = "RIGHT", line = 1 } }),
  }, { commit = "A" })
end

T["navigation"]["should order items by the file panel, then line, leaving out files not in it"] = function()
  local ordered = signs.nav_order(nav_items(), { "z.lua", "a.lua" })
  eq(keys(ordered), { "t:T1", "d:d1", "d:d2", "t:T2" })
end

T["navigation"]["should order files by path when there is no file panel"] = function()
  eq(keys(signs.nav_order(nav_items(), nil)), { "d:d2", "t:T2", "d:d3", "t:T1", "d:d1" })
end

T["navigation"]["should go to the next item across files from the cursor"] = function()
  local order = { "z.lua", "a.lua" }
  local ordered = signs.nav_order(nav_items(), order)
  eq(signs.nav_target(ordered, order, { path = "z.lua", side = "RIGHT", line = 1 }, 1).key, "t:T1")
  eq(signs.nav_target(ordered, order, { path = "z.lua", side = "RIGHT", line = 3 }, 1).key, "d:d2")
  eq(signs.nav_target(ordered, order, { path = "a.lua", side = "RIGHT", line = 5 }, 1).key, "t:T2")
  eq(signs.nav_target(ordered, order, { path = "a.lua", side = "RIGHT", line = 10 }, 1), nil)
end

T["navigation"]["should go to the previous item across files from the cursor"] = function()
  local order = { "z.lua", "a.lua" }
  local ordered = signs.nav_order(nav_items(), order)
  eq(signs.nav_target(ordered, order, { path = "a.lua", side = "RIGHT", line = 1 }, -1).key, "d:d1")
  eq(signs.nav_target(ordered, order, { path = "a.lua", side = "RIGHT", line = 10 }, -1).key, "d:d2")
  eq(signs.nav_target(ordered, order, { path = "z.lua", side = "RIGHT", line = 3 }, -1), nil)
end

T["navigation"]["should reach both items on one line when moving from an item"] = function()
  local order = { "z.lua", "a.lua" }
  local ordered = signs.nav_order(nav_items(), order)
  local here = { path = "z.lua", side = "RIGHT", line = 3 }
  eq(signs.nav_target(ordered, order, here, 1, "t:T1").key, "d:d1")
  eq(signs.nav_target(ordered, order, here, -1, "d:d1").key, "t:T1")
  eq(signs.nav_target(ordered, order, here, 1, "t:T2"), nil)
end

T["navigation"]["should fall back to the cursor when the current item is gone"] = function()
  local order = { "z.lua", "a.lua" }
  local ordered = signs.nav_order(nav_items(), order)
  eq(signs.nav_target(ordered, order, { path = "a.lua", side = "RIGHT", line = 5 }, 1, "t:GONE").key, "t:T2")
end

T["navigation"]["should start from either end when the cursor is not on a file of the review"] = function()
  local order = { "z.lua", "a.lua" }
  local ordered = signs.nav_order(nav_items(), order)
  eq(signs.nav_target(ordered, order, { path = "elsewhere.lua", line = 4 }, 1).key, "t:T1")
  eq(signs.nav_target(ordered, order, { path = nil }, -1).key, "t:T2")
end

T["navigation"]["should find nothing when there are no items"] = function()
  eq(signs.nav_target({}, { "a.lua" }, { path = "a.lua", line = 1 }, 1), nil)
  eq(signs.nav_order({}, { "a.lua" }), {})
end

T["navigation"]["should put the new side before the old on the same line"] = function()
  local items = signs.items_build({}, {
    draft({ id = "d1", anchor = { commit = "A", path = "a.lua", side = "LEFT", line = 4 } }),
    draft({ id = "d2", anchor = { commit = "A", path = "a.lua", side = "RIGHT", line = 4 } }),
  }, { commit = "A" })
  local ordered = signs.nav_order(items, { "a.lua" })
  eq(keys(ordered), { "d:d2", "d:d1" })
  eq(signs.nav_target(ordered, { "a.lua" }, { path = "a.lua", side = "RIGHT", line = 4 }, 1).key, "d:d1")
end

T["entries"] = MiniTest.new_set()

T["entries"]["should list the thread's comments, then your drafts under your login"] = function()
  local items = signs.items_build({ threads = { thread() } }, {
    draft({ id = "d2", anchor = false, reply_to = "T1", type = "issue", body = "Fix it" }),
  })
  local entries = signs.item_entries(items[1], "tjm")
  eq(#entries, 2)
  eq({ entries[1].author, entries[1].body, entries[1].draft }, { "octocat", "Why?", nil })
  eq({ entries[2].author, entries[2].type, entries[2].body }, { "tjm", "issue", "Fix it" })
  eq(signs.item_entries(items[1], nil)[2].author, "you")
end

T["entries"]["should name a comment without an author ghost and give notes no type"] = function()
  local items = signs.items_build({ threads = { thread({ comments = { { body = "x" } } }) } }, {
    draft({ id = "d2", anchor = false, reply_to = "T1", body = "y" }),
  })
  local entries = signs.item_entries(items[1], "me")
  eq(entries[1].author, "ghost")
  eq(entries[2].type, nil)
end

T["virt_lines"] = MiniTest.new_set()

T["virt_lines"]["should show each comment's author, time and text, apart by a rule, drafts labelled"] = function()
  local items = signs.items_build({ threads = { thread() } }, {
    draft({ id = "d2", anchor = false, reply_to = "T1", body = "agreed" }),
  })
  local now = require("fathom.ui.overview").iso_time("2026-12-10T12:00:00Z")
  local lines = signs.item_virt_lines(items[1], 60, now, "me")
  local text = table.concat(vim.tbl_map(function(chunks)
    return table.concat(vim.tbl_map(function(chunk)
      return chunk[1]
    end, chunks))
  end, lines), "\n")
  expect_match(text, "@octocat  2 hours ago", true)
  expect_match(text, "Why?", true)
  expect_match(text, "╌", true)
  expect_match(text, "@me  draft, sent with the review", true)
  expect_match(text, "agreed", true)
end

T["virt_lines"]["should dim a resolved thread's text"] = function()
  local items = signs.items_build({ threads = { thread({ resolved = true }) } }, {})
  local lines = signs.item_virt_lines(items[1], 60, 0, nil)
  eq(lines[2][2], { "Why?", "FathomMuted" })
end

T["draw"] = MiniTest.new_set()

local function marks_of(buf)
  return vim.api.nvim_buf_get_extmarks(buf, signs.namespace, 0, -1, { details = true })
end

T["draw"]["should place a sign per item of the file and side, each with its state's glyph"] = function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "1", "2", "3", "4", "5" })
  local items = signs.items_build({ threads = { thread({ resolved = true }) } }, {
    draft(),
    draft({ id = "d9", anchor = { commit = "A", path = "a.lua", side = "LEFT", line = 1 } }),
    draft({ id = "d8", anchor = { commit = "A", path = "b.lua", side = "RIGHT", line = 1 } }),
  }, { commit = "A" })
  signs.draw(buf, items, "a.lua", "RIGHT", { virtual_text = false, width = 60 })
  local seen = vim.tbl_map(function(mark)
    return { mark[2], vim.trim(mark[4].sign_text), mark[4].sign_hl_group, mark[4].virt_lines ~= nil }
  end, marks_of(buf))
  table.sort(seen, function(a, b)
    return a[1] < b[1]
  end)
  eq(seen, { { 1, "●", "FathomSignDraft", false }, { 3, "◇", "FathomSignResolved", false } })
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["draw"]["should add a thread's and a draft's virtual lines only with virtual text, and report their height"] = function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "1", "2", "3", "4", "5" })
  local items = signs.items_build({ threads = { thread() } }, { draft() }, { commit = "A" })
  local heights = signs.draw(buf, items, "a.lua", "RIGHT", { virtual_text = true, width = 60, draft_label = "draft" })
  eq(heights, { [1] = 2, [3] = 2 })
  local with_lines = vim.tbl_filter(function(mark)
    return mark[4].virt_lines ~= nil
  end, marks_of(buf))
  eq(#with_lines, 2)
  local draft_text = table.concat(vim.tbl_map(function(chunk)
    return chunk[1]
  end, with_lines[1][2] == 1 and with_lines[1][4].virt_lines[1] or with_lines[2][4].virt_lines[1]))
  expect_match(draft_text, "draft", true)
  expect_no_match(draft_text, "sent with the review", true)
  heights = signs.draw(buf, items, "a.lua", "RIGHT", { virtual_text = false, width = 60 })
  eq(heights, {})
  eq(#marks_of(buf), 2)
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["draw"]["should clamp an item past the end of the buffer to its last line and clear with no path"] = function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "only" })
  local items = signs.items_build({ threads = { thread({ line = 40 }) } }, {})
  signs.draw(buf, items, "a.lua", "RIGHT", { virtual_text = false, width = 60 })
  eq(marks_of(buf)[1][2], 0)
  signs.draw(buf, items, nil, "RIGHT", { virtual_text = false, width = 60 })
  eq(#marks_of(buf), 0)
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["draw"]["should follow ui.virtual_text, off by default"] = function()
  config.setup({})
  eq(signs.virtual_text_enabled(), false)
  config.setup({ ui = { virtual_text = true } })
  eq(signs.virtual_text_enabled(), true)
end

T["pad_plan"] = MiniTest.new_set()

T["pad_plan"]["should pad the side with fewer virtual lines under a row by the difference"] = function()
  eq(signs.pad_plan({ [3] = 4, [7] = 1 }, { [3] = 1, [9] = 2 }), {
    { side = "RIGHT", row = 3, count = 3 },
    { side = "RIGHT", row = 7, count = 1 },
    { side = "LEFT", row = 9, count = 2 },
  })
end

T["pad_plan"]["should pad nothing when both sides match or neither has virtual lines"] = function()
  eq(signs.pad_plan({ [2] = 3 }, { [2] = 3 }), {})
  eq(signs.pad_plan({}, {}), {})
end

T["pad"] = MiniTest.new_set()

T["pad"]["should draw the padding on the shorter pane and clear it on the next pad"] = function()
  local left, right = vim.api.nvim_create_buf(false, true), vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(left, 0, -1, false, { "1", "2", "3" })
  vim.api.nvim_buf_set_lines(right, 0, -1, false, { "1", "2", "3" })
  signs.pad(left, right, { [1] = 2 }, {})
  local marks = vim.api.nvim_buf_get_extmarks(right, signs.namespace_padding, 0, -1, { details = true })
  eq(#marks, 1)
  eq({ marks[1][2], #marks[1][4].virt_lines }, { 1, 2 })
  eq(#vim.api.nvim_buf_get_extmarks(left, signs.namespace_padding, 0, -1, {}), 0)
  signs.pad(left, right, {}, {})
  eq(#vim.api.nvim_buf_get_extmarks(right, signs.namespace_padding, 0, -1, {}), 0)
  -- A pane that is gone pads nothing and does not fail.
  vim.api.nvim_buf_delete(left, { force = true })
  signs.pad(left, right, { [1] = 2 }, {})
  eq(#vim.api.nvim_buf_get_extmarks(right, signs.namespace_padding, 0, -1, {}), 0)
  vim.api.nvim_buf_delete(right, { force = true })
end

T["items_build"]["should show old-side threads on their file when the old side is not GitHub's"] = function()
  local snapshot = {
    threads = {
      { id = "T1", path = "a.lua", side = "LEFT", line = 4, comments = { { body = "old" } } },
      { id = "T2", path = "a.lua", side = "RIGHT", line = 4, comments = { { body = "new" } } },
    },
  }
  local by_id = {}
  for _, item in ipairs(signs.items_build(snapshot, {}, { old_side_other = true })) do
    by_id[item.thread.id] = { item.side, item.line, item.file }
  end
  eq(by_id, { T1 = { "LEFT", 1, true }, T2 = { "RIGHT", 4, false } })
end

return T
