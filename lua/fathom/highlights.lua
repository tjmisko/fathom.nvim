local M = {}

function M.setup()
  local links = {
    FathomNote = "DiagnosticInfo",
    FathomSuggestion = "DiagnosticHint",
    FathomIssue = "DiagnosticWarn",
    FathomPraise = "DiagnosticOk",
    FathomQuestion = "Statement",
    FathomSign = "Comment",
    FathomVirtText = "Comment",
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

  -- Line highlights (darker background, no underline)
  vim.api.nvim_set_hl(0, "FathomNoteLine", { bg = "#0d1f28", underline = false, default = true })
  vim.api.nvim_set_hl(0, "FathomSuggestionLine", { bg = "#152015", underline = false, default = true })
  vim.api.nvim_set_hl(0, "FathomIssueLine", { bg = "#28250d", underline = false, default = true })
  vim.api.nvim_set_hl(0, "FathomPraiseLine", { bg = "#15152a", underline = false, default = true })
  vim.api.nvim_set_hl(0, "FathomQuestionLine", { bg = "#22152a", underline = false, default = true })

  vim.fn.sign_define("FathomComment", {
    text = "●",
    texthl = "FathomSign",
  })
end

return M
