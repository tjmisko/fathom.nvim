local H = dofile("tests/helpers.lua")
local eq = H.eq

local frame = require("fathom.ui.frame")

local saved_lines, saved_columns

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      saved_lines, saved_columns = vim.o.lines, vim.o.columns
      vim.o.lines, vim.o.columns = 40, 160
    end,
    post_case = function()
      vim.o.lines, vim.o.columns = saved_lines, saved_columns
    end,
  },
})

local OPTS = { title = "Test", width = 84 }

T["layout"] = MiniTest.new_set()

T["layout"]["should center the box and put the list right under the header's rule"] = function()
  local layout = frame.layout(OPTS, 5, 10)
  eq(layout.width, 84)
  eq(layout.header.height, 5)
  eq(layout.list.height, 10)
  eq(layout.list.row, layout.header.row + 5 + 2)
  eq(layout.header.col, layout.list.col)
  eq(layout.header.col, math.floor((160 - 84 - 2) / 2))
end

T["layout"]["should shrink to fit a narrow editor"] = function()
  vim.o.columns = 60
  eq(frame.layout(OPTS, 5, 10).width, 56)
end

T["layout"]["should cap the list to the editor height and keep at least three rows"] = function()
  eq(frame.layout(OPTS, 5, 500).list.height, 40 - 5 - 6)
  eq(frame.layout(OPTS, 5, 0).list.height, 3)
  eq(frame.layout(vim.tbl_extend("force", OPTS, { list_height_max = 7 }), 5, 50).list.height, 7)
end

T["layout"]["should start at the top row when placed at the top"] = function()
  eq(frame.layout(vim.tbl_extend("force", OPTS, { placement = "top" }), 3, 10).header.row, 0)
end

T["box"] = MiniTest.new_set()

T["box"]["should open two floats with the shared borders and a focused list"] = function()
  local closed = 0
  local box = frame.frame_open(vim.tbl_extend("force", OPTS, { on_close = function() closed = closed + 1 end }))
  eq(vim.api.nvim_get_current_win(), box.list_win)
  local header = vim.api.nvim_win_get_config(box.header_win)
  local list = vim.api.nvim_win_get_config(box.list_win)
  eq(header.focusable, false)
  eq(header.border, frame.BORDER_HEADER)
  eq(list.border, frame.BORDER_LIST)
  frame.frame_close(box)
  frame.frame_close(box)
  eq(closed, 1)
  eq(vim.api.nvim_win_is_valid(box.header_win), false)
end

T["box"]["should close both floats when either one is closed"] = function()
  local box = frame.frame_open(OPTS)
  vim.api.nvim_win_close(box.list_win, true)
  vim.wait(200, function()
    return box.closed
  end)
  eq(box.closed, true)
  eq(vim.api.nvim_win_is_valid(box.header_win), false)
end

T["box"]["should lay itself out again when the editor is resized"] = function()
  local resized = 0
  local box = frame.frame_open(vim.tbl_extend("force", OPTS, { on_resize = function() resized = resized + 1 end }))
  frame.frame_resize(box, 5, 10)
  vim.o.columns = 70
  vim.api.nvim_exec_autocmds("VimResized", {})
  eq(resized > 0, true)
  eq(vim.api.nvim_win_get_config(box.list_win).width, 66)
  frame.frame_close(box)
end

T["text"] = MiniTest.new_set()

T["text"]["should wrap words and keep paragraph breaks"] = function()
  eq(frame.text_wrap("one two three four", 9), { "one two", "three", "four" })
  eq(frame.text_wrap("a\nb\n\nc", 10), { "a b", "", "c" })
  eq(frame.text_wrap("", 10), {})
  eq(frame.text_wrap("\n\n", 10), {})
end

T["text"]["should truncate to a width in display cells with an ellipsis"] = function()
  eq(frame.text_truncate("short", 10), "short")
  eq(frame.text_truncate("abcdefghij", 5), "abcd…")
  eq(frame.text_truncate("日本語のテキスト", 5), "日本…")
  eq(frame.text_truncate("abc", 0), "")
end

T["canvas"] = MiniTest.new_set()

T["canvas"]["should record highlight spans at byte columns"] = function()
  local canvas = frame.canvas_new()
  eq(canvas.line({ { "▌", "Bar" }, { " text", "Body" }, { " plain" } }), 0)
  eq(canvas.lines, { "▌ text plain" })
  eq(canvas.spans, { { 0, 0, 3, "Bar" }, { 0, 3, 8, "Body" } })
  eq(canvas.line(), 1)
end

T["canvas"]["should paint into a buffer and leave it unmodifiable"] = function()
  local buf = vim.api.nvim_create_buf(false, true)
  local canvas = frame.canvas_new()
  canvas.line({ { "hello", "Title" } })
  table.insert(canvas.snippets, { rows = { { row = 0, col = 0, limit = 5 } }, code = { "hello" }, lang = "no_such_language" })
  frame.canvas_paint(buf, canvas)
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "hello" })
  eq(vim.bo[buf].modifiable, false)
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["text_wrap"] = MiniTest.new_set()

T["text_wrap"]["should break a word too long for the line, by display width"] = function()
  eq(frame.text_wrap("see abcdefghijkl end", 5), { "see", "abcde", "fghij", "kl", "end" })
  -- Two cells each.
  eq(frame.text_wrap("漢字漢字漢", 5), { "漢字", "漢字", "漢" })
  eq(frame.text_wrap("漢字", 1), { "漢", "字" })
end

T["text_wrap"]["should take text with a NUL byte in it"] = function()
  eq(frame.text_wrap("a\0b c", 10), { "ab c" })
  eq(frame.text_width("a\0b"), 2)
end

return T
