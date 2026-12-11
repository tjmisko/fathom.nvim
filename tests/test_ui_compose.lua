-- ui/compose.lua outside a review: the chips line, the box, and what the
-- float hands back on submit and cancel. The e2e popup tests cover it over
-- a real diff.
local H = dofile("tests/helpers.lua")
local eq = H.eq

local compose = require("fathom.ui.compose")
local config = require("fathom.config")

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      config.setup({})
    end,
    post_case = function()
      vim.cmd("stopinsert")
      while vim.api.nvim_win_get_config(0).relative ~= "" do
        vim.cmd("close!")
      end
      config.setup({})
    end,
  },
})

---Every float open now.
---@return integer[]
local function floats()
  return vim.tbl_filter(function(win)
    return vim.api.nvim_win_get_config(win).relative ~= ""
  end, vim.api.nvim_tabpage_list_wins(0))
end

T["chips_line"] = MiniTest.new_set()

T["chips_line"]["should give one chip per type, one space apart, with the chosen one marked"] = function()
  local line, chips = compose.chips_line({ "issue", "note" }, 2)
  eq(line, " ⚠️ Issue " .. " " .. " 📝 Note ")
  eq(#chips, 2)
  eq({ chips[1].chosen, chips[2].chosen }, { false, true })
  eq(line:sub(chips[2].col_start + 1, chips[2].col_end), " 📝 Note ")
  eq(chips[1].hl, "FathomIssue")
end

T["chips_line"]["should show the type's own name and no highlight when the type is not configured"] = function()
  local line, chips = compose.chips_line({ "mystery" }, 1)
  eq(line, "  mystery ")
  eq(chips[1].hl, nil)
end

T["box_place"] = MiniTest.new_set()

T["box_place"]["should center the default box in the editor when there is no diff"] = function()
  local box = compose.box_place()
  eq({ box.width, box.height }, { compose.WIDTH_DEFAULT, compose.HEIGHT_DEFAULT })
  eq(box.col, math.floor((vim.o.columns - compose.WIDTH_DEFAULT) / 2))
end

T["open"] = MiniTest.new_set()

T["open"]["should open the type and comment windows with the cursor in the comment"] = function()
  compose.open(nil, nil, function() end)
  eq(#floats(), 2)
  eq(vim.api.nvim_buf_get_name(0):find("fathom://comment/", 1, true) ~= nil, true)
  eq(vim.bo.filetype, "markdown")
end

T["open"]["should hand over the type and the text without trailing blanks when submitted"] = function()
  local got = nil
  compose.open("suggestion", "use a map  \n\n", function(comment_type, text)
    got = { comment_type, text }
  end)
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "x", false)
  eq(got, { "suggestion", "use a map" })
  eq(#floats(), 0)
end

T["open"]["should hand over nothing when the text is empty"] = function()
  local got = nil
  compose.open(nil, nil, function(comment_type, text)
    got = { comment_type or "nil", text or "nil" }
  end)
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "x", false)
  eq(got, { "nil", "nil" })
end

T["open"]["should hand over nothing when cancelled with q"] = function()
  local got = nil
  compose.open("issue", "kept text", function(comment_type, text)
    got = { comment_type or "nil", text or "nil" }
  end)
  vim.cmd("stopinsert")
  vim.api.nvim_feedkeys(vim.keycode("<Esc>q"), "x", false)
  eq(got, { "nil", "nil" })
  eq(#floats(), 0)
end

T["open"]["should start on the first type of comment_order when the given type is unknown"] = function()
  local got = nil
  compose.open("no-such-type", "text", function(comment_type)
    got = comment_type
  end)
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "x", false)
  eq(got, config.get().comment_order[1])
end

T["open"]["should step back to the last type when <S-Tab> is pressed on the first"] = function()
  local got = nil
  compose.open(nil, "text", function(comment_type)
    got = comment_type
  end)
  vim.api.nvim_feedkeys(vim.keycode("<S-Tab><C-s>"), "x", false)
  local order = config.get().comment_order
  eq(got, order[#order])
end

return T
