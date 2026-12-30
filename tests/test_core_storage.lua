local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_truthy = H.eq, H.expect_match, H.expect_truthy

local storage = require("fathom.core.storage")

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

T["paths"] = MiniTest.new_set()

T["paths"]["should use stdpath data and cache when no roots are set"] = function()
  storage.roots_set(nil, nil)
  eq(storage.data_root(), vim.fn.stdpath("data") .. "/fathom")
  eq(storage.cache_root(), vim.fn.stdpath("cache") .. "/fathom")
end

T["paths"]["should put a pr review under the repo dir when given owner/name"] = function()
  eq(storage.review_pr_path("tjmisko/fathom-sandbox", 18), root .. "/data/tjmisko%2Ffathom-sandbox/pr-18.json")
end

T["paths"]["should put a local review under the repo dir with the branch encoded"] = function()
  eq(storage.review_local_path("o/r", "feat/new-core"), root .. "/data/o%2Fr/local-feat%2Fnew-core.json")
end

T["paths"]["should put the archive beside the reviews"] = function()
  eq(storage.archive_dir("o/r"), root .. "/data/o%2Fr/archive")
end

T["paths"]["should put the cache under the cache root"] = function()
  eq(storage.cache_pr_path("o/r", 7), root .. "/cache/o%2Fr/pr-7.json")
end

T["paths"]["should keep repo names with dots and underscores readable"] = function()
  eq(storage.repo_slug("a-b/c_d.nvim"), "a-b%2Fc_d.nvim")
end

T["paths"]["should give distinct slugs when names differ only in unsafe characters"] = function()
  local a = storage.branch_slug("feat/x")
  local b = storage.branch_slug("feat_x")
  local c = storage.branch_slug("feat%2Fx")
  expect_truthy(a ~= b and b ~= c and a ~= c)
end

T["paths"]["should encode a leading dot so a slug is never a hidden or parent dir"] = function()
  eq(storage.branch_slug(".."), "%2E.")
  eq(storage.branch_slug(".hidden"), "%2Ehidden")
end

T["paths"]["should encode non-ascii and spaces in a branch"] = function()
  eq(storage.branch_slug("café fix"), "caf%C3%A9%20fix")
end

T["paths"]["should refuse a repo that is not owner/name"] = function()
  for _, bad in ipairs({ "", "noslash", "a/b/c", "/name", "owner/", "../x", "./x", "x/..", 42 }) do
    local slug, err = storage.repo_slug(bad)
    eq(slug, nil)
    expect_match(err, "repo")
  end
end

T["paths"]["should refuse a pr number that is not a positive integer"] = function()
  for _, bad in ipairs({ 0, -1, 1.5, "18" }) do
    eq(storage.review_pr_path("o/r", bad), nil)
    eq(storage.cache_pr_path("o/r", bad), nil)
  end
end

T["paths"]["should refuse an empty branch"] = function()
  local path, err = storage.review_local_path("o/r", "")
  eq(path, nil)
  expect_match(err, "branch")
end

T["json"] = MiniTest.new_set()

T["json"]["should round-trip data with the version stamped when written"] = function()
  local path = root .. "/data/x/a.json"
  eq(storage.json_write(path, { a = 1, list = { "x", "y" } }, 3), true)
  local data = storage.json_read(path, 3)
  eq(data, { a = 1, list = { "x", "y" }, version = 3 })
  eq(vim.json.decode(file_read_raw(path)).version, 3)
end

T["json"]["should not change the caller's table when writing"] = function()
  local data = { a = 1 }
  storage.json_write(root .. "/a.json", data, 1)
  eq(data, { a = 1 })
end

T["json"]["should create missing directories when writing"] = function()
  local path = root .. "/deep/er/still/a.json"
  eq(storage.json_write(path, {}, 1), true)
  eq(storage.file_exists(path), true)
end

T["json"]["should leave no temp file behind when writing"] = function()
  local dir = root .. "/t"
  storage.json_write(dir .. "/a.json", { a = 1 }, 1)
  storage.json_write(dir .. "/a.json", { a = 2 }, 1)
  eq(vim.fn.readdir(dir), { "a.json" })
  eq(storage.json_read(dir .. "/a.json", 1).a, 2)
end

T["json"]["should return nil and no error when the file is missing"] = function()
  local data, err = storage.json_read(root .. "/nope.json", 1)
  eq(data, nil)
  eq(err, nil)
end

T["json"]["should return an error and keep the file when it is corrupt"] = function()
  local path = root .. "/bad.json"
  file_write_raw(path, "{not json")
  local data, err = storage.json_read(path, 1)
  eq(data, nil)
  expect_match(err, "corrupt")
  eq(file_read_raw(path), "{not json")
end

T["json"]["should return an error when the file is empty"] = function()
  local path = root .. "/empty.json"
  file_write_raw(path, "")
  local data, err = storage.json_read(path, 1)
  eq(data, nil)
  expect_match(err, "corrupt")
end

T["json"]["should return an error when the json is not an object"] = function()
  local path = root .. "/scalar.json"
  file_write_raw(path, "42")
  local data, err = storage.json_read(path, 1)
  eq(data, nil)
  expect_match(err, "corrupt")
end

T["json"]["should return an error when the version is missing or invalid"] = function()
  for _, content in ipairs({ '{"a":1}', '{"version":"1"}', '{"version":0}', '{"version":1.5}' }) do
    local path = root .. "/nov.json"
    file_write_raw(path, content)
    local data, err = storage.json_read(path, 1)
    eq(data, nil)
    expect_match(err, "version")
  end
end

T["json"]["should return an error and keep the file when it is from a newer version"] = function()
  local path = root .. "/new.json"
  file_write_raw(path, '{"version":9,"a":1}')
  local data, err = storage.json_read(path, 1)
  eq(data, nil)
  expect_match(err, "newer")
  eq(file_read_raw(path), '{"version":9,"a":1}')
end

T["json"]["should read an older version when it is still supported"] = function()
  local path = root .. "/old.json"
  file_write_raw(path, '{"version":1,"a":1}')
  eq(storage.json_read(path, 2).a, 1)
end

T["json"]["should refuse to overwrite a file from a newer version"] = function()
  local path = root .. "/new.json"
  file_write_raw(path, '{"version":9,"a":1}')
  local ok, err = storage.json_write(path, { a = 2 }, 1)
  eq(ok, nil)
  expect_match(err, "newer")
  eq(file_read_raw(path), '{"version":9,"a":1}')
end

T["json"]["should overwrite a corrupt file when asked to"] = function()
  local path = root .. "/bad.json"
  file_write_raw(path, "garbage")
  eq(storage.json_write(path, { a = 1 }, 1, { corrupt_replace = true }), true)
  eq(storage.json_read(path, 1).a, 1)
end

T["json"]["should decode json null as nil"] = function()
  local path = root .. "/null.json"
  file_write_raw(path, '{"version":1,"a":null,"b":[1]}')
  local data = storage.json_read(path, 1)
  eq(data.a, nil)
  eq(data.b, { 1 })
end

T["json"]["should refuse to write a non-table"] = function()
  local ok, err = storage.json_write(root .. "/a.json", "x", 1)
  eq(ok, nil)
  expect_match(err, "table")
end

T["json"]["should report an error when the directory cannot be created"] = function()
  file_write_raw(root .. "/blocker", "x")
  local ok, err = storage.json_write(root .. "/blocker/a.json", {}, 1)
  eq(ok, nil)
  expect_truthy(err)
end

T["json"]["should keep the old file intact when encoding fails"] = function()
  local path = root .. "/a.json"
  storage.json_write(path, { a = 1 }, 1)
  local ok = storage.json_write(path, { f = function() end }, 1)
  eq(ok, nil)
  eq(storage.json_read(path, 1).a, 1)
end

T["files"] = MiniTest.new_set()

T["files"]["should delete a file and succeed when it is already gone"] = function()
  local path = root .. "/a.json"
  storage.json_write(path, {}, 1)
  eq(storage.file_delete(path), true)
  eq(storage.file_exists(path), false)
  eq(storage.file_delete(path), true)
end

T["unreadable"] = MiniTest.new_set()

---A file that is there and cannot be opened.
local function file_blocked(path, content)
  file_write_raw(path, content)
  assert(vim.uv.fs_chmod(path, 0))
  if io.open(path, "rb") then
    MiniTest.skip("this user can read any file")
  end
end

T["unreadable"]["should give an error, not a missing file, when the file cannot be opened"] = function()
  local path = root .. "/locked.json"
  file_blocked(path, '{"version":1,"a":1}')
  local data, err = storage.json_read(path, 1)
  eq(data, nil)
  expect_match(err, "could not open")
end

T["unreadable"]["should keep a file when it cannot be opened or is corrupt"] = function()
  local locked, corrupt = root .. "/locked.json", root .. "/bad.json"
  file_blocked(locked, '{"version":1,"a":1}')
  file_write_raw(corrupt, "garbage")
  local ok, err = storage.json_write(locked, { a = 2 }, 1)
  eq(ok, nil)
  expect_match(err, "could not open")
  assert(vim.uv.fs_chmod(locked, 384))
  eq(file_read_raw(locked), '{"version":1,"a":1}')
  ok, err = storage.json_write(corrupt, { a = 2 }, 1)
  eq(ok, nil)
  expect_match(err, "corrupt")
  eq(file_read_raw(corrupt), "garbage")
end

T["claim"] = MiniTest.new_set()

T["claim"]["should give a path to one owner at a time, until it is let go"] = function()
  local path = vim.fn.tempname()
  local release = assert(storage.claim_take(path))
  local again, err = storage.claim_take(path)
  eq({ again, err }, { nil, "another Neovim has it" })
  release()
  local second = assert(storage.claim_take(path))
  release() -- the first owner's: not the second's claim
  eq(storage.claim_take(path), nil)
  second()
end

T["claim"]["should take over from a Neovim that died, and outlast a slow request"] = function()
  local path = vim.fn.tempname()
  local gone = vim.system({ "true" })
  gone:wait()
  vim.fn.writefile({ string.format("%d %s 1", gone.pid, vim.uv.os_gethostname()) }, path .. ".claim", "b")
  assert(storage.claim_take(path))()
  -- Two minutes old, its owner alive: still a submit on its way.
  vim.fn.writefile({ string.format("%d %s 1", vim.uv.os_getpid(), vim.uv.os_gethostname()) }, path .. ".claim", "b")
  vim.uv.fs_utime(path .. ".claim", os.time() - 120, os.time() - 120)
  eq(storage.claim_take(path), nil)
end

return T
