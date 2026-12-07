local H = dofile("tests/helpers.lua")
local eq = H.eq

local hunks = require("fathom.hunks")

local T = MiniTest.new_set()

T["should count added, changed and removed hunks per file when given git diff -U0 output"] = function()
  local counts = hunks.parse({
    "diff --git a/lua/a.lua b/lua/a.lua",
    "index 1111111..2222222 100644",
    "--- a/lua/a.lua",
    "+++ b/lua/a.lua",
    "@@ -3,0 +4,2 @@ local M = {}",
    "+one",
    "+two",
    "@@ -10 +12 @@",
    "-old",
    "+new",
    "@@ -20,3 +21,0 @@",
    "-x",
    "-y",
    "-z",
    "@@ -30,2 +29,5 @@",
    "diff --git a/b.lua b/b.lua",
    "--- a/b.lua",
    "+++ b/b.lua",
    "@@ -1 +1,0 @@",
  })
  eq(counts["lua/a.lua"], { added = 1, changed = 2, removed = 1 })
  eq(counts["b.lua"], { added = 0, changed = 0, removed = 1 })
end

T["should key a new file by its new path and a deleted file by its old path"] = function()
  local counts = hunks.parse({
    "diff --git a/new.lua b/new.lua",
    "new file mode 100644",
    "--- /dev/null",
    "+++ b/new.lua",
    "@@ -0,0 +1,3 @@",
    "diff --git a/gone.lua b/gone.lua",
    "deleted file mode 100644",
    "--- a/gone.lua",
    "+++ /dev/null",
    "@@ -1,3 +0,0 @@",
  })
  eq(counts["new.lua"], { added = 1, changed = 0, removed = 0 })
  eq(counts["gone.lua"], { added = 0, changed = 0, removed = 1 })
end

T["should not count hunk-like content lines when they belong to no file header"] = function()
  eq(hunks.parse({ "@@ -1 +1 @@" }), {})
end

T["should give no counts when a binary file has no hunks"] = function()
  local counts = hunks.parse({
    "diff --git a/img.png b/img.png",
    "Binary files a/img.png and b/img.png differ",
  })
  eq(counts["img.png"], nil)
end

T["should take hunk headers inside a diffed line's content as content when it starts with +"] = function()
  -- A line added with the text "@@ -1 +1 @@" shows as "+@@ ..." and is not a header
  local counts = hunks.parse({
    "diff --git a/x b/x",
    "--- a/x",
    "+++ b/x",
    "@@ -0,0 +1 @@",
    "+@@ -1 +1 @@",
  })
  eq(counts["x"], { added = 1, changed = 0, removed = 0 })
end

T["should keep counting hunks when a removed or added line looks like a file header"] = function()
  local counts = hunks.parse({
    "diff --git a/x.lua b/x.lua",
    "--- a/x.lua",
    "+++ b/x.lua",
    "@@ -1 +0,0 @@",
    "--- a/elsewhere",
    "@@ -5,0 +5 @@",
    "+++ b/elsewhere",
  })
  eq(counts["x.lua"], { added = 1, changed = 0, removed = 1 })
  eq(counts["elsewhere"], nil)
end

return T
