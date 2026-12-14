local H = dofile("tests/helpers.lua")
local eq = H.eq

local highlights = require("fathom.highlights")

local T = MiniTest.new_set()

T["should link each comment type's group to a diagnostic group when set up"] = function()
  highlights.setup()
  eq(vim.api.nvim_get_hl(0, { name = "FathomIssue" }).link, "DiagnosticWarn")
  eq(vim.api.nvim_get_hl(0, { name = "FathomQuestion" }).link, "Statement")
end

T["should keep a colorscheme's group when it was set before setup"] = function()
  vim.api.nvim_set_hl(0, "FathomNote", { fg = "#123456" })
  highlights.setup()
  eq(vim.api.nvim_get_hl(0, { name = "FathomNote" }).fg, 0x123456)
  vim.api.nvim_set_hl(0, "FathomNote", {})
end

T["should define no line backgrounds or old comment sign when set up"] = function()
  highlights.setup()
  eq(vim.api.nvim_get_hl(0, { name = "FathomNoteLine" }), {})
  eq(vim.api.nvim_get_hl(0, { name = "FathomVirtText" }), {})
  eq(vim.fn.sign_getdefined("FathomComment"), {})
end

T["should give no comment type a line highlight when not configured"] = function()
  local config = require("fathom.config")
  config.setup({})
  for _, info in pairs(config.get().comment_types) do
    eq(info.line_hl, nil)
  end
end

return T
