-- line_map.lua: buffer lines to stored lines and back, against a commit's
-- file and against the file on disk. git is real.
local H = dofile("tests/helpers.lua")
local eq = H.eq

local line_map = require("fathom.line_map")

local root, commit, buf

---A buffer holding `lines`, thrown away after the case.
local function buffer_with(lines)
  buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

local function place_commit(path)
  return { root = root, rev = commit, path = path or "a.txt" }
end

local function place_disk(path)
  return { root = root, rev = line_map.WORKTREE, path = path or "a.txt" }
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      root = vim.fn.tempname()
      vim.fn.mkdir(root, "p")
      H.git(root, "init", "-q", "--initial-branch=main")
      vim.fn.writefile({ "one", "two", "three", "four", "five" }, root .. "/a.txt")
      vim.fn.writefile({ "one\r", "two\r" }, root .. "/crlf.txt")
      vim.fn.writefile({ "caf\233", "two" }, root .. "/latin1.txt")
      vim.fn.writefile({}, root .. "/empty.txt")
      H.git(root, "add", ".")
      H.git(root, "commit", "-q", "-m", "base")
      commit = vim.trim(H.git(root, "rev-parse", "HEAD"))
    end,
    post_case = function()
      if buf and vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
      buf = nil
      vim.fn.delete(root, "rf")
    end,
  },
})

T["stored"] = MiniTest.new_set()

T["stored"]["should give the commit's line when lines are added, deleted and edited around it"] = function()
  buffer_with({ "new", "one", "TWO", "three", "five" })
  eq({ line_map.stored(buf, place_commit(), 2, 2) }, { 1, 1 })
  eq({ line_map.stored(buf, place_commit(), 4, 4) }, { 3, 3 })
  eq({ line_map.stored(buf, place_commit(), 5, 5) }, { 5, 5 })
end

T["stored"]["should refuse a line, and a range holding one, that exists only in the buffer"] = function()
  buffer_with({ "new", "one", "TWO", "three", "four", "five" })
  eq({ line_map.stored(buf, place_commit(), 1, 1) }, { nil, "edited" })
  eq({ line_map.stored(buf, place_commit(), 3, 3) }, { nil, "edited" })
  eq({ line_map.stored(buf, place_commit(), 2, 4) }, { nil, "edited" })
  eq({ line_map.stored(buf, place_commit(), 4, 6) }, { 3, 5 })
end

T["stored"]["should say why when the file is not in the commit, or the commit is not here"] = function()
  buffer_with({ "one" })
  eq({ line_map.stored(buf, place_commit("b.txt"), 1, 1) }, { nil, "missing" })
  eq({ line_map.stored(buf, { root = root, rev = string.rep("7", 40), path = "a.txt" }, 1, 1) }, { nil, "unreadable" })
end

T["stored"]["should follow the buffer when it changes again"] = function()
  buffer_with({ "one", "two", "three", "four", "five" })
  eq({ line_map.stored(buf, place_commit(), 3, 3) }, { 3, 3 })
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "a", "b" })
  eq({ line_map.stored(buf, place_commit(), 5, 5) }, { 3, 3 })
end

T["stored"]["should compare with the file on disk for the working tree, and with nothing when it was never written"] = function()
  buffer_with({ "new", "one", "two", "three", "four", "five" })
  eq({ line_map.stored(buf, place_disk(), 3, 3) }, { 2, 2 })
  eq({ line_map.stored(buf, place_disk(), 1, 1) }, { nil, "edited" })
  vim.fn.writefile({ "new", "one", "two", "three", "four", "five" }, root .. "/a.txt")
  eq({ line_map.stored(buf, place_disk(), 3, 3) }, { 3, 3 })
  eq({ line_map.stored(buf, place_disk("unwritten.txt"), 4, 4) }, { 4, 4 })
end

T["stored"]["should not take line ends, encoding or an empty file for an edit"] = function()
  vim.cmd("edit " .. root .. "/crlf.txt")
  buf = vim.api.nvim_get_current_buf()
  eq(vim.bo.fileformat, "dos")
  eq({ line_map.stored(buf, place_commit("crlf.txt"), 1, 2) }, { 1, 2 })
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.cmd("edit ++enc=latin1 " .. root .. "/latin1.txt")
  buf = vim.api.nvim_get_current_buf()
  eq({ line_map.stored(buf, place_commit("latin1.txt"), 1, 2) }, { 1, 2 })
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.cmd("edit " .. root .. "/empty.txt")
  buf = vim.api.nvim_get_current_buf()
  eq({ line_map.stored(buf, place_commit("empty.txt"), 1, 1) }, { 1, 1 })
end

T["shown"] = MiniTest.new_set()

T["shown"]["should give the buffer's line, or the nearest one when the line was edited or deleted"] = function()
  buffer_with({ "new", "one", "TWO", "three", "five" })
  eq({ line_map.shown(buf, place_commit(), 1, 3) }, { 2, 4, true })
  eq({ line_map.shown(buf, place_commit(), 2, 2) }, { 3, 3, true })
  eq({ line_map.shown(buf, place_commit(), 4, 4) }, { 4, 4, true })
end

T["shown"]["should stay inside the buffer"] = function()
  buffer_with({ "three" })
  eq({ line_map.shown(buf, place_commit(), 1, 1) }, { 1, 1, true })
  eq({ line_map.shown(buf, place_commit(), 5, 5) }, { 1, 1, true })
  eq({ line_map.shown(buf, nil, 40, 41) }, { 1, 1, true })
end

T["shown"]["should give the lines as stored and say so when there is no map"] = function()
  buffer_with({ "a", "b", "c" })
  eq({ line_map.shown(buf, place_commit("b.txt"), 2, 9) }, { 2, 3, false })
end

T["tracking"] = MiniTest.new_set()

T["tracking"]["should know the line a draft is on when the line itself was edited and nothing is written"] = function()
  buffer_with({ "one", "two", "three", "four", "five" })
  local draft = { id = "d1", anchor = { path = "a.txt", side = "RIGHT", line = 2 } }
  line_map.track(buf, { { draft = draft, first = 2, last = 2 } })
  vim.api.nvim_buf_set_text(buf, 1, 0, 1, 3, { "TWO" })
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "a", "b" })
  eq({ line_map.draft_shown(buf, place_disk(), draft) }, { 4, 4 })
  eq(line_map.tracks_read(buf), { d1 = { line = 4 } })
end

T["tracking"]["should not use marks put on for other lines than the draft's"] = function()
  buffer_with({ "a", "one", "two", "three", "four", "five" })
  local draft = { id = "d1", anchor = { path = "a.txt", side = "RIGHT", line = 2 } }
  line_map.track(buf, { { draft = draft, first = 3, last = 3 } })
  eq({ line_map.draft_shown(buf, place_disk(), { id = "d1", anchor = { line = 4 } }) }, { 5, 5 })
end

T["tracking"]["should forget the marks when the file is read again"] = function()
  vim.cmd("edit " .. root .. "/a.txt")
  buf = vim.api.nvim_get_current_buf()
  line_map.track(buf, { { draft = { id = "d1", anchor = { line = 4 } }, first = 4, last = 4 } })
  vim.cmd("edit!")
  eq(line_map.tracks_read(buf), {})
end

return T
