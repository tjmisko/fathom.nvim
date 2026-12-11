local H = dofile("tests/helpers.lua")
local eq = H.eq

local reviewed = require("fathom.reviewed")

local T = MiniTest.new_set()

local function sides(data, file)
  return { reviewed.file_sides(data, file) }
end

T["sides"] = MiniTest.new_set()

T["sides"]["working tree: unstaged compares the index with the file on disk"] = function()
  eq(sides({}, { path = "a.lua", group = "unstaged" }), { ":0:a.lua" })
end

T["sides"]["working tree: staged compares HEAD (old path) with the index"] = function()
  eq(sides({}, { path = "new.lua", old_path = "old.lua", group = "staged" }), { "HEAD:old.lua", ":0:new.lua" })
end

T["sides"]["conflicts compare the two stages"] = function()
  eq(sides({ base_revision = "abc" }, { path = "a.lua", group = "conflicts" }), { ":2:a.lua", ":3:a.lua" })
end

T["sides"]["revision mode uses the target, or the file on disk for WORKING"] = function()
  local file = { path = "new.lua", old_path = "old.lua", group = "unstaged" }
  eq(sides({ base_revision = "abc", target_revision = "def" }, file), { "abc:old.lua", "def:new.lua" })
  eq(sides({ base_revision = "abc", target_revision = "WORKING" }, file), { "abc:old.lua" })
  eq(sides({ base_revision = "abc" }, file), { "abc:old.lua" })
end

T["marks"] = MiniTest.new_set()

T["marks"]["should read nothing from a missing, damaged or foreign file"] = function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  eq(reviewed.marks_load(nil), {})
  eq(reviewed.marks_load(dir .. "/missing.json"), {})
  vim.fn.writefile({ "{" }, dir .. "/damaged.json")
  eq(reviewed.marks_load(dir .. "/damaged.json"), {})
  -- The earlier fathom's reviewed.json had no version: it is not read.
  vim.fn.writefile({ vim.json.encode({ ["a b c.lua"] = 1 }) }, dir .. "/old.json")
  eq(reviewed.marks_load(dir .. "/old.json"), {})
  vim.fn.writefile({ vim.json.encode({ version = 1, marks = { ["a b c.lua"] = 5 } }) }, dir .. "/ok.json")
  eq(reviewed.marks_load(dir .. "/ok.json"), { ["a b c.lua"] = 5 })
  vim.fn.delete(dir, "rf")
end

T["marks"]["should keep a review's marks next to its review file"] = function()
  local storage = require("fathom.core.storage")
  local root = vim.fn.tempname()
  storage.roots_set(root .. "/data", root .. "/cache")
  local pr = require("fathom.pr")
  local saved = pr.session
  pr.session = { repo = { slug = "o/r" }, number = 7, pr_oid = "abc" }
  local path = reviewed.marks_path()
  pr.session = saved
  storage.roots_set(nil, nil)
  vim.fn.delete(root, "rf")
  eq(path, root .. "/data/o%2Fr/pr-7.reviewed.json")
end

T["sides"]["should use the old path on the old side when the file was renamed"] = function()
  eq(sides({ base_revision = "abc", target_revision = "def" }, { path = "b.lua", old_path = "a.lua", group = "unstaged" }), { "abc:a.lua", "def:b.lua" })
end

T["unreviewed_neighbor"] = MiniTest.new_set()

---@param reviewed_flags boolean[]
local function reviewed_of(reviewed_flags)
  return function(index)
    return reviewed_flags[index] == true
  end
end

T["unreviewed_neighbor"]["should give the next file not reviewed, skipping reviewed ones"] = function()
  eq(reviewed.unreviewed_neighbor(4, 1, 1, reviewed_of({ false, true, false, false })), 3)
end

T["unreviewed_neighbor"]["should wrap around when the end is reached"] = function()
  eq(reviewed.unreviewed_neighbor(3, 3, 1, reviewed_of({ false, true, false })), 1)
  eq(reviewed.unreviewed_neighbor(3, 1, -1, reviewed_of({ false, true, false })), 3)
end

T["unreviewed_neighbor"]["should never land on the file it starts from"] = function()
  eq(reviewed.unreviewed_neighbor(3, 2, 1, reviewed_of({ true, false, true })), nil)
  eq(reviewed.unreviewed_neighbor(1, 1, 1, reviewed_of({ false })), nil)
end

T["unreviewed_neighbor"]["should start at the first file going forward, the last going back, when there is no open file"] = function()
  eq(reviewed.unreviewed_neighbor(3, nil, 1, reviewed_of({})), 1)
  eq(reviewed.unreviewed_neighbor(3, nil, -1, reviewed_of({})), 3)
  eq(reviewed.unreviewed_neighbor(3, nil, 1, reviewed_of({ true, true, false })), 3)
end

T["unreviewed_neighbor"]["should give nil when every file is reviewed or there are none"] = function()
  eq(reviewed.unreviewed_neighbor(2, nil, 1, reviewed_of({ true, true })), nil)
  eq(reviewed.unreviewed_neighbor(0, nil, 1, reviewed_of({})), nil)
end

return T
