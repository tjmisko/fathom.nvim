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

T["should leave the defaults alone when the options in effect are edited"] = function()
  config.setup({})
  config.get().keymaps.add_comment = "<leader>xx"
  config.get().pr.repo_dirs[1] = "/somewhere"
  eq(config.defaults.keymaps.add_comment, "<leader>va")
  eq(config.defaults.pr.repo_dirs, {})
end

T["should have options in effect before setup is called"] = function()
  package.loaded["fathom.config"] = nil
  local fresh = require("fathom.config")
  package.loaded["fathom.config"] = config
  eq(fresh.get().keymaps.add_comment, "<leader>va")
  eq(fresh.get().ui.virtual_text, false)
end

T["should merge a nested option and keep its siblings when one key is given"] = function()
  config.setup({ pr = { first_open_wait_ms = 50 } })
  eq(config.get().pr.first_open_wait_ms, 50)
  eq(config.get().pr.repo_dirs, {})
end

T["should start the export with fathom's header and explain ~ when not configured"] = function()
  config.setup({})
  local header = config.get().export.header
  eq(vim.startswith(header, "Here is my review of your changes."), true)
  eq(header:find("A ~ before a line number means the old (left) side of the diff.", 1, true) ~= nil, true)
  eq(header:find("I reviewed your code", 1, true), nil)
end

T["should keep a user's export header whole when one is given"] = function()
  config.setup({ export = { header = "Fix these." } })
  eq(config.get().export.header, "Fix these.")
  eq(config.get().export.clipboard, true)
end

T["should warn and keep the default when a top-level option has the wrong type"] = function()
  local notes = {}
  local notify = vim.notify
  vim.notify = function(message)
    table.insert(notes, message)
  end
  config.setup({ keymaps = false, comment_order = "note", ui = { virtual_text = true } })
  local options = config.get()
  config.setup(false)
  vim.notify = notify
  table.sort(notes)
  eq(options.keymaps, config.defaults.keymaps)
  eq(options.comment_order, config.defaults.comment_order)
  eq(options.ui.virtual_text, true)
  eq(notes, {
    "The option comment_order must be a table, not \"note\"; using the default",
    "The option keymaps must be a table, not false; using the default",
    "setup() takes a table of options, not boolean; using the default",
  })
  eq(config.get().keymaps, config.defaults.keymaps)
end

return T
