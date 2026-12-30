-- Two Neovims on one review: what review_save merges, what it refuses, and
-- the lock that keeps their writes apart. "Theirs" is a second table loaded
-- from the same file, or another Neovim process.
local H = dofile("tests/helpers.lua")
local eq, neq, expect_match = H.eq, H.neq, H.expect_match

local storage = require("fathom.core.storage")
local review = require("fathom.core.review")

local root, wait_ms

local function line(number, side)
  return { path = "a.lua", side = side or "RIGHT", line = number }
end

local function add(r, body, number, side)
  return assert(review.review_draft_add(r, { body = body, anchor = line(number or 1, side) }))
end

local function load()
  return assert(review.review_load_pr("o/r", 18))
end

---A saved review with one draft per body, as two tables read from the file.
---@return fathom.Review ours
---@return fathom.Review theirs
local function two_copies(...)
  local r = assert(review.review_new({ repo = "o/r", pr = 18, commit = "A", base = "base1" }, 100))
  for index, body in ipairs({ ... }) do
    add(r, body, index)
  end
  assert(review.review_save(r))
  return load(), load()
end

local function bodies(r)
  return vim.tbl_map(function(draft)
    return draft.id .. " " .. draft.body
  end, r.drafts)
end

local function archived_bodies()
  local out = {}
  for _, path in ipairs(review.review_archive_list("o/r")) do
    for _, draft in ipairs(assert(review.review_archive_read(path)).drafts) do
      table.insert(out, draft.body)
    end
  end
  table.sort(out)
  return out
end

local function live_path()
  return assert(storage.review_pr_path("o/r", 18))
end

local function lock_write(path, content, age_s)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local file = assert(io.open(path, "wb"))
  file:write(content)
  file:close()
  if age_s then
    assert(vim.uv.fs_utime(path, os.time() - age_s, os.time() - age_s))
  end
end

---The id of a process that has ended.
local function pid_dead()
  local process = vim.system({ "true" })
  process:wait()
  return process.pid
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      root = vim.fn.tempname()
      storage.roots_set(root .. "/data", root .. "/cache")
      wait_ms = storage.LOCK_WAIT_MS
    end,
    post_case = function()
      storage.LOCK_WAIT_MS = wait_ms
      storage.roots_set(nil, nil)
      vim.fn.delete(root, "rf")
    end,
  },
})

T["merge"] = MiniTest.new_set()

T["merge"]["should count a revision and report no merge when nobody else saved"] = function()
  local r = two_copies("one")
  eq(r.revision, 1)
  add(r, "two", 2)
  eq({ review.review_save(r) }, { true, nil, false })
  eq({ r.revision, load().revision }, { 2, 2 })
end

T["merge"]["should take in a draft another copy added when saving a stale one"] = function()
  local ours, theirs = two_copies("one")
  add(theirs, "theirs", 5)
  assert(review.review_save(theirs))
  local drafts_table, first = ours.drafts, ours.drafts[1]
  ours.decision = "approve"
  eq({ review.review_save(ours) }, { true, nil, true })
  eq(bodies(ours), { "d1 one", "d2 theirs" })
  -- In place: whoever holds these tables sees the merge.
  eq({ rawequal(ours.drafts, drafts_table), rawequal(ours.drafts[1], first) }, { true, true })
  eq(load(), ours)
end

T["merge"]["should give our draft a new id when another copy used it for another draft"] = function()
  local ours, theirs = two_copies("one")
  add(theirs, "theirs", 5)
  assert(review.review_save(theirs))
  local draft = add(ours, "ours", 6)
  eq(draft.id, "d2")
  assert(review.review_save(ours))
  eq(draft.id, "d3")
  eq(bodies(load()), { "d1 one", "d3 ours", "d2 theirs" })
  eq(add(ours, "next").id, "d4")
end

T["merge"]["should keep both when two reviews were started at once"] = function()
  local ours = assert(review.review_new({ repo = "o/r", pr = 18, commit = "A" }, 100))
  local theirs = assert(review.review_new({ repo = "o/r", pr = 18, commit = "A" }, 101))
  add(theirs, "theirs")
  theirs.body = "their body"
  assert(review.review_save(theirs))
  add(ours, "ours")
  assert(review.review_save(ours))
  local saved = load()
  eq(bodies(saved), { "d2 ours", "d1 theirs" })
  eq({ saved.body, saved.uid }, { "their body", theirs.uid })
end

T["merge"]["should drop a draft another copy deleted and keep one it left when ours did not change it"] = function()
  local ours, theirs = two_copies("one", "two")
  assert(review.review_draft_delete(theirs, "d1"))
  assert(review.review_save(theirs))
  eq({ review.review_save(ours) }, { true, nil, true })
  eq(bodies(ours), { "d2 two" })
  eq(bodies(load()), { "d2 two" })
end

T["merge"]["should let the edit win when one copy edited a draft and the other deleted it"] = function()
  local ours, theirs = two_copies("one", "two")
  assert(review.review_draft_delete(theirs, "d1"))
  assert(review.review_draft_edit(theirs, "d2", { body = "two edited" }))
  assert(review.review_save(theirs))
  assert(review.review_draft_edit(ours, "d1", { body = "one edited" }))
  assert(review.review_draft_delete(ours, "d2"))
  assert(review.review_save(ours))
  eq(bodies(load()), { "d1 one edited", "d2 two edited" })
end

T["merge"]["should keep our deletion when the other copy only carried the draft along"] = function()
  local ours, theirs = two_copies("one", "two")
  assert(review.review_carry(theirs, "B", ""))
  assert(review.review_save(theirs))
  assert(review.review_draft_delete(ours, "d1"))
  assert(review.review_save(ours))
  eq({ bodies(ours), ours.commit, ours.drafts[1].anchor.commit }, { { "d2 two" }, "B", "B" })
end

T["merge"]["should archive the other text when both copies rewrote one draft"] = function()
  local ours, theirs = two_copies("one")
  assert(review.review_draft_edit(theirs, "d1", { body = "their words" }))
  assert(review.review_save(theirs))
  assert(review.review_draft_edit(ours, "d1", { body = "our words" }))
  assert(review.review_save(ours))
  eq(bodies(load()), { "d1 our words" })
  eq(archived_bodies(), { "their words" })
end

T["merge"]["should keep our body and take their decision when each changed one"] = function()
  local ours, theirs = two_copies("one")
  theirs.body, theirs.decision = "theirs", "approve"
  assert(review.review_save(theirs))
  ours.body = "ours"
  assert(review.review_save(ours))
  eq({ ours.body, ours.decision }, { "ours", "approve" })
end

T["merge"]["should mark a draft outdated when it was made on the commit the other copy moved past"] = function()
  local ours, theirs = two_copies("one")
  assert(review.review_carry(theirs, "B", ""))
  assert(review.review_save(theirs))
  add(ours, "on A", 7)
  assert(review.review_save(ours))
  eq({ ours.commit, ours.drafts[1].outdated, ours.drafts[2].outdated }, { "B", nil, true })
  eq(ours.drafts[2].anchor.commit, "A")
  -- The other way round: we moved, they added.
  add(theirs, "on B", 8)
  assert(review.review_save(theirs))
  assert(review.review_carry(ours, "C", ""))
  assert(review.review_save(ours))
  eq({ ours.commit, ours.drafts[3].body, ours.drafts[3].outdated }, { "C", "on B", true })
end

T["merge"]["should mark an old-side draft outdated when the other copy moved the base"] = function()
  local ours, theirs = two_copies("one")
  theirs.base = "base2"
  assert(review.review_save(theirs))
  add(ours, "old line", 3, "LEFT")
  add(ours, "new line", 3)
  assert(review.review_save(ours))
  eq({ ours.base, ours.drafts[2].outdated, ours.drafts[3].outdated }, { "base2", true, nil })
end

T["merge"]["should merge nothing twice when a save after a merge is repeated"] = function()
  local ours, theirs = two_copies("one")
  add(theirs, "theirs", 5)
  assert(review.review_save(theirs))
  add(ours, "ours", 6)
  assert(review.review_save(ours))
  eq({ review.review_save(ours) }, { true, nil, false })
  eq(#load().drafts, 3)
end

T["merge"]["should merge the edits when the file was written by a fathom without revisions"] = function()
  local ours, theirs = two_copies("one")
  add(theirs, "theirs", 5)
  -- Same revision, other content.
  assert(storage.json_write(live_path(), theirs, 1))
  ours.body = "ours"
  assert(review.review_save(ours))
  eq({ bodies(ours), ours.body }, { { "d1 one", "d2 theirs" }, "ours" })
end

T["merge"]["should save a copy of a loaded review only while the file is unchanged"] = function()
  local ours, theirs = two_copies("one")
  local copy = vim.deepcopy(ours)
  copy.body = "copied"
  assert(review.review_save(copy))
  add(theirs, "theirs")
  assert(review.review_save(theirs))
  local stale = vim.deepcopy(ours)
  local ok, err = review.review_save(stale)
  eq(ok, nil)
  expect_match(err, "changed on disk")
end

T["gone"] = MiniTest.new_set()

T["gone"]["should refuse to bring a review back when another copy archived it"] = function()
  local ours, theirs = two_copies("one")
  assert(review.review_archive(theirs))
  add(ours, "late")
  local ok, err, merged = review.review_save(ours)
  eq({ ok, merged }, { nil, false })
  expect_match(err, "archived in another Neovim")
  eq(review.review_load_pr("o/r", 18), nil)
  -- Nor may the table that was archived.
  eq((review.review_save(theirs)), nil)
end

T["gone"]["should not mix a stale copy into a later review of the same PR"] = function()
  local ours, theirs = two_copies("old")
  assert(review.review_archive(theirs))
  local later = assert(review.review_new({ repo = "o/r", pr = 18, commit = "A" }, 100))
  add(later, "new")
  assert(review.review_save(later))
  ours.body = "stale"
  local ok, err = review.review_save(ours)
  eq(ok, nil)
  expect_match(err, "archived in another Neovim")
  local archived, archive_err = review.review_archive(ours)
  eq(archived, nil)
  expect_match(archive_err, "archived in another Neovim")
  eq(bodies(load()), { "d1 new" })
end

T["gone"]["should save a stale copy again when the archived review was restored"] = function()
  local ours, theirs = two_copies("one")
  assert(review.review_restore(assert(review.review_archive(theirs))))
  add(ours, "two", 2)
  assert(review.review_save(ours))
  eq(bodies(load()), { "d1 one", "d2 two" })
end

T["submit"] = MiniTest.new_set()

T["submit"]["should let only one of two copies begin a submit"] = function()
  local ours, theirs = two_copies("one")
  -- The same second and commit: the two records read alike.
  assert(review.review_submission_begin(theirs, 500))
  assert(review.review_submission_begin(ours, 500))
  assert(review.review_save(theirs))
  local ok, err = review.review_save(ours)
  eq(ok, nil)
  expect_match(err, "submitting")
  -- What the finish screen does then, and a second try.
  assert(review.review_submission_clear(ours))
  assert(review.review_submission_begin(ours, 501))
  eq((review.review_save(ours)), nil)
end

T["submit"]["should refuse to begin when another copy submitted and archived the review"] = function()
  local ours, theirs = two_copies("one")
  assert(review.review_submission_begin(theirs))
  assert(review.review_save(theirs))
  assert(review.review_submission_finish(theirs, "PRR_1"))
  assert(review.review_save(theirs))
  assert(review.review_archive(theirs))
  assert(review.review_submission_begin(ours))
  local ok, err = review.review_save(ours)
  eq(ok, nil)
  expect_match(err, "archived")
  eq(review.review_load_pr("o/r", 18), nil)
end

T["submit"]["should not begin over drafts not seen yet, and begin once they are"] = function()
  local ours, theirs = two_copies("one")
  add(theirs, "unseen", 5)
  assert(review.review_save(theirs))
  assert(review.review_submission_begin(ours))
  local ok, err, merged = review.review_save(ours)
  eq({ ok, merged, ours.submission }, { nil, true, nil })
  expect_match(err, "look it over")
  eq({ bodies(load()), load().submission }, { { "d1 one", "d2 unseen" }, nil })
  assert(review.review_submission_begin(ours))
  eq((review.review_save(ours)), true)
  eq(load().submission.state, "submitting")
end

T["submit"]["should refuse new drafts and allow the decision when another copy is submitting"] = function()
  local ours, theirs = two_copies("one")
  local deciding = load()
  assert(review.review_submission_begin(theirs))
  assert(review.review_save(theirs))
  add(ours, "late")
  local ok, err = review.review_save(ours)
  eq(ok, nil)
  expect_match(err, "frozen")
  deciding.decision = "approve"
  eq({ review.review_save(deciding) }, { true, nil, true })
  eq({ load().decision, load().submission.state }, { "approve", "submitting" })
end

T["submit"]["should let only one of two copies record the create when both resume"] = function()
  local r = two_copies("one")
  assert(review.review_submission_begin(r))
  assert(review.review_save(r))
  local ours, theirs = load(), load()
  assert(review.review_submission_create_sent_set(theirs))
  assert(review.review_save(theirs))
  assert(review.review_submission_create_sent_set(ours))
  eq((review.review_save(ours)), nil)
end

T["archive"] = MiniTest.new_set()

T["archive"]["should take a draft it did not know of along when archiving a stale copy"] = function()
  local ours, theirs = two_copies("one")
  add(theirs, "unseen", 5)
  assert(review.review_save(theirs))
  local path, err, merged = review.review_archive(ours)
  eq({ err, merged }, { nil, true })
  eq(bodies(assert(review.review_archive_read(path))), { "d1 one", "d2 unseen" })
  eq(review.review_load_pr("o/r", 18), nil)
end

T["archive"]["should refuse to archive when another copy is submitting"] = function()
  local ours, theirs = two_copies("one")
  assert(review.review_submission_begin(theirs))
  assert(review.review_save(theirs))
  local path, err = review.review_archive(ours)
  eq(path, nil)
  expect_match(err, "submitting")
  eq(load().submission.state, "submitting")
  eq(review.review_archive_list("o/r"), {})
end

T["archive"]["should refuse to archive a second time when another copy did"] = function()
  local ours, theirs = two_copies("one")
  assert(review.review_archive(theirs))
  eq((review.review_archive(ours)), nil)
  eq(#review.review_archive_list("o/r"), 1)
end

T["lock"] = MiniTest.new_set()

T["lock"]["should leave no lock behind, also when the locked function errors"] = function()
  two_copies("one")
  local path = live_path()
  eq(vim.fn.readdir(vim.fs.dirname(path)), { "pr-18.json" })
  eq(pcall(storage.lock_with, path, function()
    error("boom")
  end), false)
  eq(storage.file_exists(path .. ".lock"), false)
end

T["lock"]["should give up soon and write nothing when a live Neovim holds the lock"] = function()
  local r = two_copies("one")
  storage.LOCK_WAIT_MS = 100
  -- This process is alive.
  local held = string.format("%d %s 999", vim.uv.os_getpid(), vim.uv.os_gethostname())
  lock_write(live_path() .. ".lock", held)
  add(r, "two")
  local started = vim.uv.hrtime()
  local ok, err = review.review_save(r)
  eq(ok, nil)
  expect_match(err, "another Neovim is writing")
  eq((vim.uv.hrtime() - started) / 1e6 < 1000, true)
  eq(#load().drafts, 1)
  -- Not ours to remove; once it goes, the same table saves.
  eq(storage.file_exists(live_path() .. ".lock"), true)
  vim.fn.delete(live_path() .. ".lock")
  eq((review.review_save(r)), true)
end

T["lock"]["should take over the lock when the Neovim that made it is gone"] = function()
  local r = two_copies("one")
  lock_write(live_path() .. ".lock", string.format("%d %s 1", pid_dead(), vim.uv.os_gethostname()))
  add(r, "two")
  eq((review.review_save(r)), true)
  eq(vim.fn.readdir(vim.fs.dirname(live_path())), { "pr-18.json" })
end

T["lock"]["should take over an old lock when its owner cannot be checked"] = function()
  local r = two_copies("one")
  for _, content in ipairs({ "", "123 elsewhere.invalid 1", string.format("%d %s 1", vim.uv.os_getpid(), vim.uv.os_gethostname()) }) do
    lock_write(live_path() .. ".lock", content, 60)
    eq((review.review_save(r)), true)
  end
end

T["lock"]["should take over when a Neovim died while removing a stale lock"] = function()
  local r = two_copies("one")
  lock_write(live_path() .. ".lock", "", 60)
  lock_write(live_path() .. ".lock.stale", "", 60)
  eq((review.review_save(r)), true)
  eq(vim.fn.readdir(vim.fs.dirname(live_path())), { "pr-18.json" })
end

T["processes"] = MiniTest.new_set()

---Start a Neovim that adds `count` drafts, each as drafts.lua does: read the
---file, add, save. It prints how many saves it was told worked.
local function adder_start(name, count)
  local script = root .. "/adder.lua"
  vim.fn.mkdir(root, "p")
  vim.fn.writefile(vim.split([[
    local name, count, data = arg[1], tonumber(arg[2]), arg[3]
    vim.opt.runtimepath:prepend(arg[4])
    local storage, review = require("fathom.core.storage"), require("fathom.core.review")
    storage.roots_set(data, data .. "-cache")
    -- Not the subject here, and a loaded machine may be slow.
    storage.LOCK_WAIT_MS = 20000
    while not vim.uv.fs_stat(data .. "/go") do vim.uv.sleep(1) end
    local saved = 0
    for index = 1, count do
      local r = review.review_load_pr("o/r", 18) or review.review_new({ repo = "o/r", pr = 18, commit = "A" })
      review.review_draft_add(r, { body = name .. index, anchor = { path = "a.lua", side = "RIGHT", line = index } })
      local ok, err = review.review_save(r)
      if not ok then io.stderr:write(tostring(err) .. "\n") end
      saved = saved + (ok and 1 or 0)
    end
    io.stdout:write(tostring(saved))
  ]], "\n"), script)
  return vim.system({ vim.v.progpath, "-l", script, name, tostring(count), root .. "/data", vim.fn.getcwd() }, { text = true })
end

T["processes"]["should keep every draft when two Neovims add at once"] = function()
  local count = 60
  local first, second = adder_start("a", count), adder_start("b", count)
  vim.fn.mkdir(root .. "/data", "p")
  vim.fn.writefile({}, root .. "/data/go")
  local out_first, out_second = first:wait(60000), second:wait(60000)
  eq({ out_first.stdout, out_first.stderr }, { tostring(count), "" })
  eq({ out_second.stdout, out_second.stderr }, { tostring(count), "" })
  local seen, ids = {}, {}
  for _, draft in ipairs(load().drafts) do
    seen[draft.body], ids[draft.id] = true, true
  end
  eq({ vim.tbl_count(seen), vim.tbl_count(ids) }, { 2 * count, 2 * count })
end

T["processes"]["should save when a Neovim was killed while it held the lock"] = function()
  local r = two_copies("one")
  local script = root .. "/holder.lua"
  vim.fn.writefile(vim.split([[
    vim.opt.runtimepath:prepend(arg[2])
    require("fathom.core.storage").lock_with(arg[1], function()
      io.stdout:write("held")
      io.stdout:flush()
      vim.uv.sleep(30000)
    end)
  ]], "\n"), script)
  local held = false
  local holder = vim.system({ vim.v.progpath, "-l", script, live_path(), vim.fn.getcwd() }, {
    stdout = function(_, data)
      held = held or data == "held"
    end,
  })
  eq(vim.wait(10000, function() return held end), true)
  storage.LOCK_WAIT_MS = 50
  add(r, "two")
  eq((review.review_save(r)), nil)
  holder:kill(9)
  holder:wait()
  storage.LOCK_WAIT_MS = wait_ms
  eq((review.review_save(r)), true)
  neq(load().revision, 1)
end

T["processes"]["should keep every deleted draft when two Neovims archive in the same second"] = function()
  local script = root .. "/archiver.lua"
  vim.fn.mkdir(root .. "/data", "p")
  vim.fn.writefile(vim.split([[
    vim.opt.runtimepath:prepend(arg[2])
    local storage, review = require("fathom.core.storage"), require("fathom.core.review")
    storage.roots_set(arg[1], arg[1] .. "-cache")
    storage.LOCK_WAIT_MS = 20000
    local r = review.review_new({ repo = "o/r", pr = 18, commit = "A" })
    local draft = review.review_draft_add(r, { body = "x", anchor = { path = "a.lua" } })
    while not vim.uv.fs_stat(arg[1] .. "/go") do vim.uv.sleep(1) end
    for _ = 1, 40 do
      assert(review.review_draft_archive(r, draft, 1000))
    end
  ]], "\n"), script)
  local processes = {}
  for index = 1, 2 do
    processes[index] = vim.system({ vim.v.progpath, "-l", script, root .. "/data", vim.fn.getcwd() }, { text = true })
  end
  vim.fn.writefile({}, root .. "/data/go")
  for _, process in ipairs(processes) do
    local out = process:wait(60000)
    eq({ out.code, out.stderr }, { 0, "" })
  end
  eq(#review.review_archive_list("o/r"), 80)
end

return T
