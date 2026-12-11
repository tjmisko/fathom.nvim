local H = dofile("tests/helpers.lua")
local eq = H.eq

local reviewed = require("fathom.reviewed")

local T = MiniTest.new_set()

local function sides(data, file)
  return { reviewed.sides(data, file) }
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

return T
