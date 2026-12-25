local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match

local anchor = require("fathom.core.anchor")

local function lines(list)
  return table.concat(list, "\n") .. "\n"
end

-- a.lua: lines 1-10 at A. B inserts two lines after 2 and replaces line 7.
local DIFF_MODIFY = lines({
  "diff --git a/a.lua b/a.lua",
  "index 1111111..2222222 100644",
  "--- a/a.lua",
  "+++ b/a.lua",
  "@@ -1,4 +1,6 @@",
  " one",
  " two",
  "+new1",
  "+new2",
  " three",
  " four",
  "@@ -6,3 +8,3 @@ local function f()",
  " six",
  "-seven",
  "+SEVEN",
  " eight",
})

local DIFF_RENAME_PURE = lines({
  "diff --git a/old/name.lua b/new/name.lua",
  "similarity index 100%",
  "rename from old/name.lua",
  "rename to new/name.lua",
})

local DIFF_RENAME_EDIT = lines({
  "diff --git a/old.lua b/new.lua",
  "similarity index 90%",
  "rename from old.lua",
  "rename to new.lua",
  "index 1111111..2222222 100644",
  "--- a/old.lua",
  "+++ b/new.lua",
  "@@ -1,2 +1,3 @@",
  "+header",
  " one",
  " two",
})

local DIFF_DELETE = lines({
  "diff --git a/gone.lua b/gone.lua",
  "deleted file mode 100644",
  "index 1111111..0000000",
  "--- a/gone.lua",
  "+++ /dev/null",
  "@@ -1,2 +0,0 @@",
  "-one",
  "-two",
})

local DIFF_ADD = lines({
  "diff --git a/fresh.lua b/fresh.lua",
  "new file mode 100644",
  "index 0000000..1111111",
  "--- /dev/null",
  "+++ b/fresh.lua",
  "@@ -0,0 +1,3 @@",
  "+one",
  "+two",
  "+three",
})

local function line_anchor(path, line, line_end, side)
  return { commit = "A", path = path, side = side or "RIGHT", line = line, line_end = line_end }
end

local T = MiniTest.new_set()

T["diff_parse"] = MiniTest.new_set()

T["diff_parse"]["should read hunks with line numbers on both sides when a file is modified"] = function()
  local files = anchor.diff_parse(DIFF_MODIFY)
  eq(#files, 1)
  eq(files[1].old_path, "a.lua")
  eq(files[1].new_path, "a.lua")
  eq(files[1].status, "modified")
  eq(#files[1].hunks, 2)
  local hunk = files[1].hunks[2]
  eq({ hunk.old_start, hunk.old_count, hunk.new_start, hunk.new_count }, { 6, 3, 8, 3 })
  eq(hunk.lines, {
    { kind = " ", old = 6, new = 8 },
    { kind = "-", old = 7 },
    { kind = "+", new = 9 },
    { kind = " ", old = 8, new = 10 },
  })
end

T["diff_parse"]["should return an empty list when given empty or non-diff text"] = function()
  eq(anchor.diff_parse(""), {})
  eq(anchor.diff_parse("hello\nworld\n"), {})
  eq(anchor.diff_parse(nil), {})
end

T["diff_parse"]["should mark added and deleted files with a nil path on the missing side"] = function()
  local added = anchor.diff_parse(DIFF_ADD)[1]
  eq({ added.status, added.old_path, added.new_path }, { "added", nil, "fresh.lua" })
  local deleted = anchor.diff_parse(DIFF_DELETE)[1]
  eq({ deleted.status, deleted.old_path, deleted.new_path }, { "deleted", "gone.lua", nil })
end

T["diff_parse"]["should read a pure rename with no hunks"] = function()
  local file = anchor.diff_parse(DIFF_RENAME_PURE)[1]
  eq({ file.status, file.old_path, file.new_path, #file.hunks }, { "renamed", "old/name.lua", "new/name.lua", 0 })
end

T["diff_parse"]["should treat a hunk header without counts as one line"] = function()
  local files = anchor.diff_parse(lines({
    "diff --git a/x b/x",
    "--- a/x",
    "+++ b/x",
    "@@ -3 +3 @@",
    "-a",
    "+b",
  }))
  local hunk = files[1].hunks[1]
  eq({ hunk.old_count, hunk.new_count }, { 1, 1 })
end

T["diff_parse"]["should split several files when the diff has more than one"] = function()
  local files = anchor.diff_parse(DIFF_MODIFY .. DIFF_DELETE .. DIFF_ADD)
  eq(#files, 3)
  eq(files[2].status, "deleted")
  eq(files[3].status, "added")
end

T["diff_parse"]["should handle CRLF line endings"] = function()
  local files = anchor.diff_parse((DIFF_MODIFY:gsub("\n", "\r\n")))
  eq(files[1].new_path, "a.lua")
  eq(#files[1].hunks[1].lines, 6)
end

T["diff_parse"]["should skip the no-newline marker"] = function()
  local files = anchor.diff_parse(lines({
    "diff --git a/x b/x",
    "--- a/x",
    "+++ b/x",
    "@@ -1 +1 @@",
    "-a",
    "\\ No newline at end of file",
    "+a",
    "\\ No newline at end of file",
  }))
  eq(#files[1].hunks[1].lines, 2)
end

T["diff_parse"]["should treat an empty line inside a hunk as context"] = function()
  local files = anchor.diff_parse(lines({
    "diff --git a/x b/x",
    "--- a/x",
    "+++ b/x",
    "@@ -1,3 +1,3 @@",
    " a",
    "",
    "-c",
    "+C",
  }))
  eq(files[1].hunks[1].lines[2], { kind = " ", old = 2, new = 2 })
end

T["diff_parse"]["should not mistake deleted lines that look like headers for headers"] = function()
  local files = anchor.diff_parse(lines({
    "diff --git a/x b/x",
    "--- a/x",
    "+++ b/x",
    "@@ -1,2 +1,1 @@",
    "--- a/y",
    " keep",
  }))
  eq(files[1].old_path, "x")
  eq(files[1].hunks[1].lines[1], { kind = "-", old = 1 })
end

T["diff_parse"]["should mark a binary file and keep its path"] = function()
  local files = anchor.diff_parse(lines({
    "diff --git a/img.png b/img.png",
    "index 1111111..2222222 100644",
    "Binary files a/img.png and b/img.png differ",
  }))
  eq({ files[1].binary, files[1].new_path, #files[1].hunks }, { true, "img.png", 0 })
end

T["diff_parse"]["should unquote paths that git quotes"] = function()
  local files = anchor.diff_parse(lines({
    'diff --git "a/caf\\303\\251.txt" "b/caf\\303\\251.txt"',
    "--- \"a/caf\\303\\251.txt\"",
    "+++ \"b/caf\\303\\251.txt\"",
    "@@ -1 +1 @@",
    "-a",
    "+b",
  }))
  eq(files[1].new_path, "café.txt")
end

T["diff_parse"]["should read a path with spaces from a header-only entry"] = function()
  local files = anchor.diff_parse(lines({
    "diff --git a/my file.txt b/my file.txt",
    "old mode 100644",
    "new mode 100755",
  }))
  eq({ files[1].old_path, files[1].new_path, files[1].status }, { "my file.txt", "my file.txt", "modified" })
end

T["diff_parse"]["should read a copy as copied, not renamed"] = function()
  local files = anchor.diff_parse(lines({
    "diff --git a/a.lua b/b.lua",
    "similarity index 100%",
    "copy from a.lua",
    "copy to b.lua",
  }))
  eq({ files[1].status, files[1].old_path, files[1].new_path }, { "copied", "a.lua", "b.lua" })
end

T["anchor_classify"] = MiniTest.new_set()

T["anchor_classify"]["should accept a line comment when the line is an added line"] = function()
  eq(anchor.anchor_classify(DIFF_MODIFY, line_anchor("a.lua", 3)), "line")
end

T["anchor_classify"]["should accept a line comment when the line is context inside a hunk"] = function()
  eq(anchor.anchor_classify(DIFF_MODIFY, line_anchor("a.lua", 1)), "line")
  eq(anchor.anchor_classify(DIFF_MODIFY, line_anchor("a.lua", 10)), "line")
end

T["anchor_classify"]["should fall back to a file comment when the line is between hunks"] = function()
  eq(anchor.anchor_classify(DIFF_MODIFY, line_anchor("a.lua", 7)), "file")
end

T["anchor_classify"]["should fall back to a file comment when the line is past the last hunk"] = function()
  eq(anchor.anchor_classify(DIFF_MODIFY, line_anchor("a.lua", 11)), "file")
end

T["anchor_classify"]["should use old line numbers when the side is LEFT"] = function()
  eq(anchor.anchor_classify(DIFF_MODIFY, line_anchor("a.lua", 7, nil, "LEFT")), "line")
  -- old side of hunk 2 is 6..8; 9 is outside on the left
  eq(anchor.anchor_classify(DIFF_MODIFY, line_anchor("a.lua", 9, nil, "LEFT")), "file")
end

T["anchor_classify"]["should accept a range when both ends are in the same hunk"] = function()
  eq(anchor.anchor_classify(DIFF_MODIFY, line_anchor("a.lua", 2, 5)), "line")
end

T["anchor_classify"]["should fall back to a file comment when a range spans two hunks"] = function()
  eq(anchor.anchor_classify(DIFF_MODIFY, line_anchor("a.lua", 5, 9)), "file")
end

T["anchor_classify"]["should fall back to a file comment when line_end is before line"] = function()
  eq(anchor.anchor_classify(DIFF_MODIFY, line_anchor("a.lua", 5, 2)), "file")
end

T["anchor_classify"]["should put a draft in the body when its file is not in the diff"] = function()
  eq(anchor.anchor_classify(DIFF_MODIFY, line_anchor("other.lua", 3)), "body")
  eq(anchor.anchor_classify(DIFF_MODIFY, { commit = "A", path = "other.lua" }), "body")
end

T["anchor_classify"]["should accept a file comment when the file is in the diff"] = function()
  eq(anchor.anchor_classify(DIFF_MODIFY, { commit = "A", path = "a.lua" }), "file")
end

T["anchor_classify"]["should accept a file comment on a binary file"] = function()
  local diff = lines({ "diff --git a/i.png b/i.png", "Binary files a/i.png and b/i.png differ" })
  eq(anchor.anchor_classify(diff, line_anchor("i.png", 1)), "file")
end

T["anchor_classify"]["should give a file comment when a RIGHT line is on a deleted file"] = function()
  eq(anchor.anchor_classify(DIFF_DELETE, line_anchor("gone.lua", 1)), "file")
  eq(anchor.anchor_classify(DIFF_DELETE, line_anchor("gone.lua", 1, nil, "LEFT")), "line")
end

T["anchor_classify"]["should accept any line of an added file on the RIGHT"] = function()
  eq(anchor.anchor_classify(DIFF_ADD, line_anchor("fresh.lua", 3)), "line")
  eq(anchor.anchor_classify(DIFF_ADD, line_anchor("fresh.lua", 4)), "file")
end

T["anchor_classify"]["should match the new path on the RIGHT and the old path on the LEFT when renamed"] = function()
  eq(anchor.anchor_classify(DIFF_RENAME_EDIT, line_anchor("new.lua", 1)), "line")
  eq(anchor.anchor_classify(DIFF_RENAME_EDIT, line_anchor("old.lua", 1, nil, "LEFT")), "line")
  eq(anchor.anchor_classify(DIFF_RENAME_EDIT, line_anchor("old.lua", 1)), "file")
end

T["anchor_classify"]["should accept a parsed diff as well as text"] = function()
  eq(anchor.anchor_classify(anchor.diff_parse(DIFF_MODIFY), line_anchor("a.lua", 3)), "line")
end

T["anchor_classify"]["should put an anchor without a path in the body"] = function()
  eq(anchor.anchor_classify(DIFF_MODIFY, { commit = "A" }), "body")
  eq(anchor.anchor_classify(DIFF_MODIFY, nil), "body")
  eq(anchor.anchor_classify(DIFF_MODIFY, { commit = "A", path = "" }), "body")
end

T["anchor_classify"]["should put everything in the body when the diff is empty"] = function()
  eq(anchor.anchor_classify("", line_anchor("a.lua", 1)), "body")
end

T["anchor_carry"] = MiniTest.new_set()

T["anchor_carry"]["should keep the line and change the commit when the file did not change"] = function()
  local carried = anchor.anchor_carry(DIFF_MODIFY, line_anchor("other.lua", 4), "B")
  eq(carried, { commit = "B", path = "other.lua", side = "RIGHT", line = 4 })
end

T["anchor_carry"]["should keep a line above every hunk where it was"] = function()
  local diff = lines({
    "diff --git a/x b/x",
    "--- a/x",
    "+++ b/x",
    "@@ -10,2 +10,3 @@",
    " ten",
    "+new",
    " eleven",
  })
  eq(anchor.anchor_carry(diff, line_anchor("x", 3), "B").line, 3)
end

T["anchor_carry"]["should follow a line that moved down when lines were added above"] = function()
  eq(anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 3), "B").line, 5)
  eq(anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 5), "B").line, 7)
end

T["anchor_carry"]["should follow a line that moved up when lines were deleted above"] = function()
  local diff = lines({
    "diff --git a/x b/x",
    "--- a/x",
    "+++ b/x",
    "@@ -1,4 +1,2 @@",
    " one",
    "-two",
    "-three",
    " four",
  })
  eq(anchor.anchor_carry(diff, line_anchor("x", 4), "B").line, 2)
  eq(anchor.anchor_carry(diff, line_anchor("x", 9), "B").line, 7)
end

T["anchor_carry"]["should follow a line when a pure insertion hunk sits right after it"] = function()
  local diff = lines({
    "diff --git a/x b/x",
    "--- a/x",
    "+++ b/x",
    "@@ -5,0 +6,2 @@",
    "+a",
    "+b",
  })
  eq(anchor.anchor_carry(diff, line_anchor("x", 5), "B").line, 5)
  eq(anchor.anchor_carry(diff, line_anchor("x", 6), "B").line, 8)
end

T["anchor_carry"]["should follow a context line inside a hunk"] = function()
  eq(anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 8), "B").line, 10)
end

T["anchor_carry"]["should follow a range that only shifted"] = function()
  local carried = anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 3, 6), "B")
  eq({ carried.line, carried.line_end }, { 5, 8 })
end

T["anchor_carry"]["should mark outdated when the line was edited"] = function()
  local carried, reason = anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 7), "B")
  eq(carried, nil)
  expect_match(reason, "a.lua:7 changed", true)
end

T["anchor_carry"]["should mark outdated when the line was deleted"] = function()
  local diff = lines({
    "diff --git a/x b/x",
    "--- a/x",
    "+++ b/x",
    "@@ -1,3 +1,2 @@",
    " one",
    "-two",
    " three",
  })
  eq(anchor.anchor_carry(diff, line_anchor("x", 2), "B"), nil)
end

T["anchor_carry"]["should mark outdated when any line of a range changed"] = function()
  eq(anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 5, 8), "B"), nil)
end

T["anchor_carry"]["should mark outdated when lines were added inside a range"] = function()
  local carried, reason = anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 1, 4), "B")
  eq(carried, nil)
  expect_match(reason, "added inside")
end

T["anchor_carry"]["should mark outdated when the file was deleted"] = function()
  local carried, reason = anchor.anchor_carry(DIFF_DELETE, line_anchor("gone.lua", 1), "B")
  eq(carried, nil)
  expect_match(reason, "deleted")
  eq(anchor.anchor_carry(DIFF_DELETE, { commit = "A", path = "gone.lua" }, "B"), nil)
end

T["anchor_carry"]["should follow a file that was renamed without edits"] = function()
  local carried = anchor.anchor_carry(DIFF_RENAME_PURE, line_anchor("old/name.lua", 4), "B")
  eq(carried, { commit = "B", path = "new/name.lua", side = "RIGHT", line = 4 })
end

T["anchor_carry"]["should follow a renamed file and its shifted lines when it was also edited"] = function()
  local carried = anchor.anchor_carry(DIFF_RENAME_EDIT, line_anchor("old.lua", 2), "B")
  eq({ carried.path, carried.line }, { "new.lua", 3 })
end

T["anchor_carry"]["should follow a file comment through a rename"] = function()
  eq(anchor.anchor_carry(DIFF_RENAME_PURE, { commit = "A", path = "old/name.lua" }, "B"), { commit = "B", path = "new/name.lua" })
end

T["anchor_carry"]["should keep the original path when the file was only copied"] = function()
  local diff = lines({ "diff --git a/a.lua b/b.lua", "similarity index 100%", "copy from a.lua", "copy to b.lua" })
  eq(anchor.anchor_carry(diff, line_anchor("a.lua", 2), "B").path, "a.lua")
end

T["anchor_carry"]["should keep a LEFT line where it is and change only the commit"] = function()
  local carried = anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 7, nil, "LEFT"), "B")
  eq(carried, { commit = "B", path = "a.lua", side = "LEFT", line = 7 })
end

T["anchor_carry"]["should carry a LEFT line through the base diff when the base moved"] = function()
  local carried = anchor.anchor_carry("", line_anchor("a.lua", 3, nil, "LEFT"), "B", DIFF_MODIFY)
  eq(carried, { commit = "B", path = "a.lua", side = "LEFT", line = 5 })
  carried = anchor.anchor_carry("", line_anchor("a.lua", 3, 4, "LEFT"), "B", DIFF_MODIFY)
  eq({ carried.line, carried.line_end }, { 5, 6 })
end

T["anchor_carry"]["should mark a LEFT line outdated when the base edited it"] = function()
  local carried, reason = anchor.anchor_carry("", line_anchor("a.lua", 7, nil, "LEFT"), "B", DIFF_MODIFY)
  eq(carried, nil)
  expect_match(reason, "a.lua:7 changed", true)
end

T["anchor_carry"]["should follow a LEFT line through a rename on the base, and not through the head diff"] = function()
  local carried = anchor.anchor_carry(DIFF_MODIFY, line_anchor("old.lua", 2, nil, "LEFT"), "B", DIFF_RENAME_EDIT)
  eq(carried, { commit = "B", path = "new.lua", side = "LEFT", line = 3 })
  -- The head diff edits a.lua:7; a LEFT anchor there is judged by the base diff only.
  carried = anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 7, nil, "LEFT"), "B", "")
  eq(carried, { commit = "B", path = "a.lua", side = "LEFT", line = 7 })
end

T["anchor_carry"]["should carry RIGHT lines and file anchors with the head diff even when a base diff is given"] = function()
  eq(anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 3), "B", DIFF_DELETE).line, 5)
  eq(anchor.anchor_carry(DIFF_RENAME_PURE, { commit = "A", path = "old/name.lua" }, "B", DIFF_DELETE).path, "new/name.lua")
end

T["anchor_carry"]["should not change the anchor it was given"] = function()
  local original = line_anchor("a.lua", 3)
  anchor.anchor_carry(DIFF_MODIFY, original, "B")
  eq(original, line_anchor("a.lua", 3))
end

T["anchor_carry"]["should refuse an anchor without a path or a missing target commit"] = function()
  eq(anchor.anchor_carry(DIFF_MODIFY, { commit = "A" }, "B"), nil)
  eq(anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 3), ""), nil)
  eq(anchor.anchor_carry(DIFF_MODIFY, nil, "B"), nil)
end

T["anchor_carry"]["should refuse a range whose end is before its start"] = function()
  eq(anchor.anchor_carry(DIFF_MODIFY, line_anchor("a.lua", 5, 2), "B"), nil)
end

T["diff_parse"]["should read a quoted path when a backslash comes before digits"] = function()
  local files = anchor.diff_parse(table.concat({
    [[diff --git "a/back\\101 caf\303\251\t\"q\".txt" "b/back\\101 caf\303\251\t\"q\".txt"]],
    [[--- "a/back\\101 caf\303\251\t\"q\".txt"]],
    [[+++ "b/back\\101 caf\303\251\t\"q\".txt"]],
    "@@ -1 +1 @@",
    "-x",
    "+y",
  }, "\n"))
  eq(files[1].new_path, 'back\\101 caf\195\169\t"q".txt')
  eq(files[1].old_path, files[1].new_path)
end

T["anchor_carry"]["should not carry a line when git shows the file's change as binary"] = function()
  local diff = lines({
    "diff --git a/x.lock b/x.lock",
    "index 1111111..2222222 100644",
    "Binary files a/x.lock and b/x.lock differ",
  })
  local carried, reason = anchor.anchor_carry(diff, { commit = "A", path = "x.lock", side = "RIGHT", line = 4 }, "B")
  eq(carried, nil)
  expect_match(reason, "no lines")
  eq(anchor.anchor_carry(diff, { commit = "A", path = "x.lock" }, "B"), { commit = "B", path = "x.lock" })
end

return T
