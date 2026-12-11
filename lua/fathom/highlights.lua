-- fathom's highlight groups. Each is a default link, so a colorscheme that
-- defines the group first keeps its own colors.
local M = {}

---Group name to the group it links to by default.
---@type table<string, string>
M.LINKS_DEFAULT = {
  FathomNote = "DiagnosticInfo",
  FathomSuggestion = "DiagnosticHint",
  FathomIssue = "DiagnosticWarn",
  FathomPraise = "DiagnosticOk",
  FathomQuestion = "Statement",
  FathomPickerHash = "Identifier",
  FathomPickerMeta = "Comment",
  FathomPickerSelected = "String",
  FathomReviewed = "DiagnosticOk",
  FathomFocusCore = "Special",
  FathomFocusIntent = "Comment",
}

---Define every fathom group as a default link; a group already set stays.
function M.setup()
  for group_name, group_linked in pairs(M.LINKS_DEFAULT) do
    vim.api.nvim_set_hl(0, group_name, { default = true, link = group_linked })
  end
end

return M
