local H = dofile("tests/helpers.lua")
local eq = H.eq

local config = require("fathom.config")

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      config.setup({})
    end,
  },
})

T["should order the popup's types issue, suggestion, question, note when not configured"] = function()
  config.setup({})
  eq(config.get().comment_order, { "issue", "suggestion", "question", "note" })
  eq(config.get().comment_types.question.name, "Question")
end

T["should replace the default order when a shorter comment_order is given"] = function()
  config.setup({ comment_order = { "note", "issue" } })
  eq(config.get().comment_order, { "note", "issue" })
end
return T
