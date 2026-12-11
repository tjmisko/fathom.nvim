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
T["should open threads with <leader>vt and show signs, not virtual text, when not configured"] = function()
  config.setup({})
  eq(config.get().keymaps.thread_open, "<leader>vt")
  eq(config.get().ui, { virtual_text = false })
end

T["should have no sidekick key when not configured"] = function()
  config.setup({})
  eq(config.get().keymaps.send_sidekick, nil)
end

T["should turn virtual text on and keep the other defaults when ui.virtual_text is set"] = function()
  config.setup({ ui = { virtual_text = true }, keymaps = { thread_open = false } })
  eq(config.get().ui.virtual_text, true)
  eq(config.get().keymaps.thread_open, false)
  eq(config.defaults.ui.virtual_text, false)
end

return T
