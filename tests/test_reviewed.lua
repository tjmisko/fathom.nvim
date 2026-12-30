-- reviewed.lua without a diff open: which two blobs a reviewed mark is for,
-- where marks are saved and how they are read back, and which file "next
-- unreviewed" lands on.
local helpers = dofile("tests/helpers.lua")
local eq = helpers.eq

local reviewed = require("fathom.reviewed")
local storage = require("fathom.core.storage")

---file_sides' two results as a list (a nil new side drops out).
---@param panel_data table
---@param file table
---@return string[]
local function sides_of(panel_data, file)
  return { reviewed.file_sides(panel_data, file) }
end

---A `reviewed` predicate for unreviewed_neighbor from the 1-based indexes
---that are marked.
---@param indexes_marked integer[]
---@return fun(index: integer): boolean
local function marked_at(indexes_marked)
  local marked = {}
  for _, index in ipairs(indexes_marked) do
    marked[index] = true
  end
  return function(index)
    return marked[index] == true
  end
end

local T = MiniTest.new_set()

T["file_sides"] = MiniTest.new_set()

T["file_sides"]["should compare the index with the disk when the file has unstaged changes"] = function()
  eq(sides_of({}, { path = "lua/x.lua", group = "unstaged" }), { ":0:lua/x.lua" })
end

T["file_sides"]["should compare HEAD at the old path with the index when the file is staged"] = function()
  eq(sides_of({}, { path = "lua/new.lua", old_path = "lua/old.lua", group = "staged" }), { "HEAD:lua/old.lua", ":0:lua/new.lua" })
end

T["file_sides"]["should compare ours with theirs when the file is in conflict, whatever the revisions"] = function()
  local panel_data = { base_revision = "1111111", target_revision = "2222222" }
  eq(sides_of(panel_data, { path = "x.lua", old_path = "w.lua", group = "conflicts" }), { ":2:x.lua", ":3:x.lua" })
end

T["file_sides"]["should compare the two revisions, the old path on the base side, when both are commits"] = function()
  local panel_data = { base_revision = "1111111", target_revision = "2222222" }
  eq(sides_of(panel_data, { path = "x.lua", old_path = "w.lua", group = "unstaged" }), { "1111111:w.lua", "2222222:x.lua" })
  eq(sides_of(panel_data, { path = "x.lua", group = "staged" }), { "1111111:x.lua", "2222222:x.lua" })
end

T["file_sides"]["should leave the new side to the disk when the target is the working tree or not given"] = function()
  local file = { path = "x.lua", old_path = "w.lua", group = "unstaged" }
  eq(sides_of({ base_revision = "1111111", target_revision = "WORKING" }, file), { "1111111:w.lua" })
  eq(sides_of({ base_revision = "1111111" }, file), { "1111111:w.lua" })
end

---@type string
local marks_dir

T["marks_load"] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      marks_dir = vim.fn.tempname()
      vim.fn.mkdir(marks_dir, "p")
    end,
    post_case = function()
      vim.fn.delete(marks_dir, "rf")
    end,
  },
})

T["marks_load"]["should give the saved marks when the file has this version"] = function()
  local path = marks_dir .. "/marks.json"
  vim.fn.writefile({ vim.json.encode({ version = reviewed.VERSION, marks = { ["x.lua\t:0:x.lua\t"] = 1700000000 } }) }, path)
  eq(reviewed.marks_load(path), { ["x.lua\t:0:x.lua\t"] = 1700000000 })
end

T["marks_load"]["should give no marks when there is no path or no file"] = function()
  eq(reviewed.marks_load(nil), {})
  eq(reviewed.marks_load(marks_dir .. "/not_written.json"), {})
end

T["marks_load"]["should give no marks and keep the file when it is not JSON"] = function()
  local path = marks_dir .. "/broken.json"
  vim.fn.writefile({ '{"version": 1, "marks": ' }, path)
  eq(reviewed.marks_load(path), {})
  eq(vim.fn.filereadable(path), 1)
end

T["marks_load"]["should give no marks when the file has no version, as an earlier fathom wrote it"] = function()
  local path = marks_dir .. "/unversioned.json"
  vim.fn.writefile({ vim.json.encode({ ["x.lua"] = 1700000000 }) }, path)
  eq(reviewed.marks_load(path), {})
end

T["marks_load"]["should give no marks when marks is not a table"] = function()
  local path = marks_dir .. "/odd.json"
  vim.fn.writefile({ vim.json.encode({ version = reviewed.VERSION, marks = "x.lua" }) }, path)
  eq(reviewed.marks_load(path), {})
end

---@type string
local storage_dir

T["marks_path"] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      storage_dir = vim.fn.tempname()
      storage.roots_set(storage_dir .. "/data", storage_dir .. "/cache")
    end,
    post_case = function()
      storage.roots_set(nil, nil)
      vim.fn.delete(storage_dir, "rf")
    end,
  },
})

T["marks_path"]["should put the marks beside the PR's review file when a PR review is open"] = function()
  local pr = require("fathom.pr")
  local session_before = pr.session
  pr.session = { repo = { slug = "octo/widgets" }, number = 42, pr_oid = "abc1234" }
  local path = reviewed.marks_path()
  pr.session = session_before
  eq(path, storage_dir .. "/data/octo%2Fwidgets/pr-42.reviewed.json")
end

T["marks_path"]["should put the marks beside the local review file when no PR review is open"] = function()
  require("fathom.review_local").target_cache_clear()
  local target = assert(require("fathom.drafts").target_current())
  local review_path = storage.review_local_path(target.repo, target.key)
  eq(reviewed.marks_path(), (review_path:gsub("%.json$", ".reviewed.json")))
end

T["unreviewed_neighbor"] = MiniTest.new_set()

T["unreviewed_neighbor"]["should skip marked files when going forward"] = function()
  eq(reviewed.unreviewed_neighbor(5, 1, 1, marked_at({ 2, 3 })), 4)
end

T["unreviewed_neighbor"]["should skip marked files when going back"] = function()
  eq(reviewed.unreviewed_neighbor(5, 5, -1, marked_at({ 3, 4 })), 2)
end

T["unreviewed_neighbor"]["should wrap past the last file going forward and the first going back"] = function()
  eq(reviewed.unreviewed_neighbor(4, 4, 1, marked_at({})), 1)
  eq(reviewed.unreviewed_neighbor(4, 1, -1, marked_at({})), 4)
  eq(reviewed.unreviewed_neighbor(4, 3, 1, marked_at({ 4 })), 1)
end

T["unreviewed_neighbor"]["should give nil and not land on the open file when every other file is marked"] = function()
  eq(reviewed.unreviewed_neighbor(3, 2, 1, marked_at({ 1, 3 })), nil)
  eq(reviewed.unreviewed_neighbor(3, 2, -1, marked_at({ 1, 3 })), nil)
  eq(reviewed.unreviewed_neighbor(1, 1, 1, marked_at({})), nil)
end

T["unreviewed_neighbor"]["should start from the first file going forward and the last going back when no file is open"] = function()
  eq(reviewed.unreviewed_neighbor(4, nil, 1, marked_at({})), 1)
  eq(reviewed.unreviewed_neighbor(4, nil, -1, marked_at({})), 4)
  eq(reviewed.unreviewed_neighbor(4, nil, 1, marked_at({ 1, 2 })), 3)
  eq(reviewed.unreviewed_neighbor(4, nil, -1, marked_at({ 4 })), 3)
end

T["unreviewed_neighbor"]["should give nil when there are no files or all of them are marked"] = function()
  eq(reviewed.unreviewed_neighbor(0, nil, 1, marked_at({})), nil)
  eq(reviewed.unreviewed_neighbor(3, nil, 1, marked_at({ 1, 2, 3 })), nil)
  eq(reviewed.unreviewed_neighbor(3, nil, -1, marked_at({ 1, 2, 3 })), nil)
end

-- Marks on a real repository, with a table standing in for codediff's panel.
local repo, data_root, notified
local notify_real, target_real, panel_real

local function git(...)
  return vim.trim(helpers.git(repo, ...))
end

local function file_write(name, lines)
  vim.fn.writefile(lines, repo .. "/" .. name)
end

---A panel comparing `revision` with the disk, listing `names`.
local function panel(revision, names)
  local files = vim.tbl_map(function(name)
    return { path = name }
  end, names)
  return { data = { git_root = repo, base_revision = revision, target_revision = "WORKING", status_result = { unstaged = files } } }
end

local function is_reviewed(explorer, name)
  -- The keys are worked out once per tick; let the last tick's go.
  vim.wait(20, function() return false end, 5)
  return reviewed.file_is_reviewed(explorer, { path = name, group = "unstaged" })
end

local function mark(explorer, name)
  vim.wait(20, function() return false end, 5)
  reviewed.mark_toggle(explorer, { file = { path = name, group = "unstaged" }, stay = true, mark_only = true })
end

T["marks on disk"] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      data_root = vim.fn.tempname()
      storage.roots_set(data_root .. "/data", data_root .. "/cache")
      repo = vim.fn.tempname()
      vim.fn.mkdir(repo, "p")
      git("init", "-q", "--initial-branch=main")
      notified = {}
      notify_real = vim.notify
      vim.notify = function(message)
        table.insert(notified, message)
      end
      local drafts = require("fathom.drafts")
      target_real = drafts.target_current
      drafts.target_current = function()
        return { kind = "local", repo = "o/r", key = "main", commit = "WORKTREE" }
      end
      panel_real = package.loaded["fathom.ui.panel"]
      package.loaded["fathom.ui.panel"] = { redraw = function() end }
      reviewed.reset()
    end,
    post_case = function()
      vim.notify = notify_real
      require("fathom.drafts").target_current = target_real
      package.loaded["fathom.ui.panel"] = panel_real
      storage.roots_set(nil, nil)
      vim.fn.delete(data_root, "rf")
      vim.fn.delete(repo, "rf")
      reviewed.reset()
    end,
  },
})

T["marks on disk"]["should say so and keep the file when the marks file is corrupt"] = function()
  file_write("a.lua", { "one" })
  git("add", ".")
  git("commit", "-q", "-m", "one")
  file_write("a.lua", { "two" })
  local path = reviewed.marks_path()
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile({ "{oops" }, path)
  mark(panel("HEAD", { "a.lua" }), "a.lua")
  helpers.expect_match(notified[1], "Could not save the reviewed marks: corrupt file")
  eq(vim.fn.readfile(path), { "{oops" })
end

T["marks on disk"]["should drop a mark on a rewritten file when git cannot hash the file before it"] = function()
  local names = { "a.bin", "b.lua", "c.lua" }
  for _, name in ipairs(names) do
    file_write(name, { "one" })
  end
  git("add", ".")
  git("commit", "-q", "-m", "one")
  for _, name in ipairs(names) do
    file_write(name, { "two" })
  end
  -- As git-lfs leaves it when it is not installed.
  file_write(".gitattributes", { "*.bin filter=gone" })
  git("config", "filter.gone.clean", "no-such-filter-here")
  git("config", "filter.gone.required", "true")
  local explorer = panel("HEAD", names)
  for _, name in ipairs(names) do
    mark(explorer, name)
    eq({ name, is_reviewed(explorer, name) }, { name, true })
  end
  for key in pairs(reviewed.marks_load(reviewed.marks_path())) do
    helpers.expect_no_match(key, "missing")
  end
  for _, name in ipairs({ "a.bin", "c.lua" }) do
    file_write(name, { "rewritten " .. name })
  end
  reviewed.reset() -- as another Neovim: marks read from the file
  eq({ is_reviewed(explorer, "a.bin"), is_reviewed(explorer, "b.lua"), is_reviewed(explorer, "c.lua") }, { false, true, false })
end

T["marks on disk"]["should refuse to mark a file when it cannot be read"] = function()
  file_write("a.lua", { "one" })
  file_write("b.lua", { "one" })
  git("add", ".")
  git("commit", "-q", "-m", "one")
  file_write("a.lua", { "two" })
  file_write("b.lua", { "two" })
  assert(vim.uv.fs_chmod(repo .. "/a.lua", 0))
  if io.open(repo .. "/a.lua", "rb") then
    MiniTest.skip("this user can read any file")
  end
  local explorer = panel("HEAD", { "a.lua", "b.lua" })
  mark(explorer, "a.lua")
  helpers.expect_match(notified[1], "Cannot mark a.lua reviewed")
  mark(explorer, "b.lua")
  eq({ is_reviewed(explorer, "a.lua"), is_reviewed(explorer, "b.lua") }, { false, true })
end

T["marks on disk"]["should keep the marks of another comparison and drop those of changed content when marking"] = function()
  file_write("a.lua", { "one" })
  file_write("b.lua", { "one" })
  git("add", ".")
  git("commit", "-q", "-m", "one")
  file_write("a.lua", { "two" })
  file_write("b.lua", { "two" })
  git("commit", "-q", "-am", "two")
  file_write("a.lua", { "three" })
  file_write("b.lua", { "three" })
  local names = { "a.lua", "b.lua" }
  local since_first, since_second = panel("HEAD^", names), panel("HEAD", names)
  mark(since_first, "a.lua")
  mark(since_second, "b.lua")
  mark(since_second, "a.lua")
  eq({ is_reviewed(since_first, "a.lua"), is_reviewed(since_second, "a.lua") }, { true, true })
  eq(reviewed.count(), 3)
  file_write("a.lua", { "changed again" })
  mark(since_second, "a.lua")
  eq(is_reviewed(since_first, "a.lua"), false)
  -- The old mark against HEAD went; the one against HEAD^ goes when seen there.
  eq(reviewed.count(), 3)
  mark(since_first, "b.lua")
  eq(reviewed.count(), 3)
end

T["marks on disk"]["should keep its marks apart from the review of a branch when that branch is named like them"] = function()
  local marks_path = reviewed.marks_path()
  local review_path = storage.review_local_path("o/r", "main.reviewed")
  eq(marks_path ~= review_path, true)
  eq(vim.fs.basename(marks_path), "local-main.reviewed.json")
  eq(vim.fs.basename(review_path), "local-main%2Ereviewed.json")
  -- Nor does the encoding meet another branch's name.
  eq(storage.review_local_path("o/r", "main%2Ereviewed") ~= review_path, true)
end

return T
