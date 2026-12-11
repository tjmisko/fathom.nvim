local M = {}

function M.setup()
  local links = {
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

  for group, link in pairs(links) do
    vim.api.nvim_set_hl(0, group, { link = link, default = true })
  end
end

return M
