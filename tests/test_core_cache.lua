local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_truthy = H.eq, H.expect_match, H.expect_truthy

local storage = require("fathom.core.storage")
local cache = require("fathom.core.cache")

local root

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

local function snapshot()
  return {
    head_oid = "abc123",
    title = "Add the thing",
    body = "Does the thing.",
    state = "OPEN",
    author = "someone",
    base = "main",
    head = "feat/thing",
    checks = { { name = "test", conclusion = "SUCCESS" } },
    reviews = {},
    threads = {
      { id = "T1", path = "a.lua", line = 3, side = "RIGHT", resolved = false, outdated = false, comments = { { author = "x", body = "hm" } } },
    },
    timeline = { { kind = "comment", author = "x", body = "hi" } },
    files = { { path = "a.lua", additions = 2, deletions = 1 } },
  }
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

T["cache_replace"] = MiniTest.new_set()

T["cache_replace"]["should store the snapshot with fetched_at and read it back"] = function()
  local stored = assert(cache.cache_replace("o/r", 18, snapshot(), 1234))
  eq(stored.fetched_at, 1234)
  local read = assert(cache.cache_read("o/r", 18))
  local expected = vim.tbl_extend("force", snapshot(), { repo = "o/r", pr = 18, fetched_at = 1234 })
  eq(read, expected)
end

T["cache_replace"]["should write under the cache root with a version"] = function()
  cache.cache_replace("o/r", 18, snapshot())
  local path = storage.cache_pr_path("o/r", 18)
  expect_match(path, root .. "/cache/", true)
  eq(vim.json.decode(file_read_raw(path)).version, cache.VERSION)
end

T["cache_replace"]["should replace the whole snapshot, not merge it"] = function()
  cache.cache_replace("o/r", 18, snapshot(), 1)
  cache.cache_replace("o/r", 18, { head_oid = "def456", title = "Renamed" }, 2)
  local read = assert(cache.cache_read("o/r", 18))
  eq({ read.head_oid, read.title, read.body, read.threads, read.fetched_at }, { "def456", "Renamed", "", {}, 2 })
end

T["cache_replace"]["should default missing text to empty and missing lists to empty"] = function()
  local stored = assert(cache.cache_replace("o/r", 1, { head_oid = "x" }))
  eq({ stored.title, stored.author, stored.files, stored.timeline }, { "", "", {}, {} })
end

T["cache_replace"]["should default fetched_at to now"] = function()
  local before = os.time()
  local stored = cache.cache_replace("o/r", 1, { head_oid = "x" })
  expect_truthy(stored.fetched_at >= before and stored.fetched_at <= os.time())
end

T["cache_replace"]["should not change the caller's snapshot"] = function()
  local given = { head_oid = "x" }
  cache.cache_replace("o/r", 1, given)
  eq(given, { head_oid = "x" })
end

T["cache_replace"]["should refuse a snapshot without head_oid or with wrong types"] = function()
  local cases = {
    { nil, "table" },
    { {}, "head_oid" },
    { { head_oid = "" }, "head_oid" },
    { { head_oid = "x", title = 3 }, "title" },
    { { head_oid = "x", threads = "many" }, "threads" },
  }
  for _, case in ipairs(cases) do
    local stored, err = cache.cache_replace("o/r", 1, case[1])
    eq(stored, nil)
    expect_match(err, case[2], true)
  end
  eq(storage.file_exists(storage.cache_pr_path("o/r", 1)), false)
end

T["cache_replace"]["should keep the old snapshot when the new one is refused"] = function()
  cache.cache_replace("o/r", 1, snapshot(), 5)
  cache.cache_replace("o/r", 1, { title = "no head" })
  eq(cache.cache_read("o/r", 1).head_oid, "abc123")
end

T["cache_replace"]["should refuse a bad repo or pr number"] = function()
  eq(cache.cache_replace("bad", 1, snapshot()), nil)
  eq(cache.cache_replace("o/r", 0, snapshot()), nil)
end

T["cache_read"] = MiniTest.new_set()

T["cache_read"]["should return nil and no error when nothing is cached"] = function()
  local read, err = cache.cache_read("o/r", 18)
  eq(read, nil)
  eq(err, nil)
end

T["cache_read"]["should return an error and keep the file when it is corrupt"] = function()
  local path = storage.cache_pr_path("o/r", 18)
  file_write_raw(path, "[1,2")
  local read, err = cache.cache_read("o/r", 18)
  eq(read, nil)
  expect_match(err, "corrupt")
  eq(file_read_raw(path), "[1,2")
end

T["cache_read"]["should return an error when the file is from a newer version"] = function()
  local path = storage.cache_pr_path("o/r", 18)
  file_write_raw(path, vim.json.encode({ version = cache.VERSION + 1, head_oid = "x", fetched_at = 1 }))
  local read, err = cache.cache_read("o/r", 18)
  eq(read, nil)
  expect_match(err, "newer")
end

T["cache_read"]["should return an error when fetched_at or head_oid is missing"] = function()
  local path = storage.cache_pr_path("o/r", 18)
  file_write_raw(path, vim.json.encode({ version = 1, head_oid = "x" }))
  expect_match(select(2, cache.cache_read("o/r", 18)), "fetched_at")
  file_write_raw(path, vim.json.encode({ version = 1, fetched_at = 1 }))
  expect_match(select(2, cache.cache_read("o/r", 18)), "head_oid")
end

T["cache_read"]["should return an error when a list field has the wrong type"] = function()
  local path = storage.cache_pr_path("o/r", 18)
  file_write_raw(path, vim.json.encode({ version = 1, head_oid = "x", fetched_at = 1, files = "a.lua" }))
  expect_match(select(2, cache.cache_read("o/r", 18)), "files")
end

T["cache_read"]["should keep caches for different prs and repos apart"] = function()
  cache.cache_replace("o/r", 1, { head_oid = "one" })
  cache.cache_replace("o/r", 2, { head_oid = "two" })
  cache.cache_replace("o/other", 1, { head_oid = "three" })
  eq(cache.cache_read("o/r", 1).head_oid, "one")
  eq(cache.cache_read("o/r", 2).head_oid, "two")
  eq(cache.cache_read("o/other", 1).head_oid, "three")
end

T["cache_timeline_append"] = MiniTest.new_set()

local POSTED = { kind = "comment", id = "IC_new", body = "Looks right.", created_at = "2026-12-10T12:00:00Z", author = "me", url = "u" }

T["cache_timeline_append"]["should add a posted comment to the end of the timeline, keeping fetched_at"] = function()
  assert(cache.cache_replace("o/r", 18, snapshot(), 1234))
  local stored = assert(cache.cache_timeline_append("o/r", 18, POSTED))
  eq(#stored.timeline, 2)
  eq(stored.timeline[2], POSTED)
  local read = assert(cache.cache_read("o/r", 18))
  eq(read.fetched_at, 1234)
  eq(read.timeline[2], POSTED)
  eq(read.title, "Add the thing")
end

T["cache_timeline_append"]["should not add the same entry twice"] = function()
  assert(cache.cache_replace("o/r", 18, snapshot(), 1234))
  assert(cache.cache_timeline_append("o/r", 18, POSTED))
  assert(cache.cache_timeline_append("o/r", 18, vim.tbl_extend("force", POSTED, { body = "changed" })))
  local read = assert(cache.cache_read("o/r", 18))
  eq(#read.timeline, 2)
  eq(read.timeline[2].body, "Looks right.")
end

T["cache_timeline_append"]["should be replaced by the next pull like the rest of the snapshot"] = function()
  assert(cache.cache_replace("o/r", 18, snapshot(), 1234))
  assert(cache.cache_timeline_append("o/r", 18, POSTED))
  assert(cache.cache_replace("o/r", 18, snapshot(), 2000))
  eq(#assert(cache.cache_read("o/r", 18)).timeline, 1)
end

T["cache_timeline_append"]["should refuse an entry without an id, and write nothing without a snapshot"] = function()
  assert(cache.cache_replace("o/r", 18, snapshot(), 1234))
  eq({ cache.cache_timeline_append("o/r", 18, { body = "no id" }) }, { nil, "a timeline entry needs an id" })
  eq({ cache.cache_timeline_append("o/r", 18, { id = "" }) }, { nil, "a timeline entry needs an id" })
  eq({ cache.cache_timeline_append("o/r", 18, nil) }, { nil, "a timeline entry needs an id" })
  eq(#assert(cache.cache_read("o/r", 18)).timeline, 1)
  eq({ cache.cache_timeline_append("o/r", 7, POSTED) }, { nil, "no cached snapshot" })
  eq(storage.file_exists(assert(storage.cache_pr_path("o/r", 7))), false)
  local _, err = cache.cache_timeline_append("bad", 18, POSTED)
  expect_match(err, "owner/name")
end

T["cache_timeline_append"]["should leave a cache it cannot read alone"] = function()
  local path = assert(storage.cache_pr_path("o/r", 18))
  file_write_raw(path, "{ not json")
  local stored, err = cache.cache_timeline_append("o/r", 18, POSTED)
  eq(stored, nil)
  expect_match(err, "corrupt")
  eq(file_read_raw(path), "{ not json")
end

T["cache_age"] = MiniTest.new_set()

T["cache_age"]["should give seconds since the fetch"] = function()
  eq(cache.cache_age({ fetched_at = 100 }, 340), 240)
end

T["cache_age"]["should never be negative when the clock went back"] = function()
  eq(cache.cache_age({ fetched_at = 500 }, 100), 0)
end

T["cache_replace"]["should replace a corrupt file when a pull lands"] = function()
  file_write_raw(storage.cache_pr_path("o/r", 18), "{oops")
  assert(cache.cache_replace("o/r", 18, snapshot(), 100))
  eq(cache.cache_read("o/r", 18).title, "Add the thing")
end

return T
