local M = {}

---@class FathomConfig
---@field comment_types table<string, CommentType>
---@field comment_order string[]
---@field keymaps FathomKeymaps
---@field branch { base: string|nil, pick_base: boolean }
---@field export FathomExportConfig
---@field codediff FathomCodediffConfig
---@field focus FathomFocusConfig
---@field ui FathomUiConfig

---@class FathomExportConfig
---@field header string header block prepended to exported markdown
---@field clipboard boolean copy the markdown to the + and * registers
---@field on_export nil|fun(markdown: string, comments: Comment[]) called on every export
---@field clear_on_close boolean archive and clear comments when the review closes (q)

---@class CommentType
---@field key string
---@field name string
---@field icon string
---@field hl string
---@field line_hl string

---@class FathomKeymaps
---@field add_comment string|false
---@field add_note string|false
---@field add_suggestion string|false
---@field add_issue string|false
---@field add_praise string|false
---@field delete_comment string|false
---@field edit_comment string|false
---@field next_comment string|false
---@field prev_comment string|false
---@field list_comments string|false
---@field export_clipboard string|false
---@field send_sidekick string|false
---@field clear_comments string|false
---@field close string|false
---@field toggle_readonly string|false
---@field next_file string|string[]|false
---@field prev_file string|string[]|false
---@field toggle_file_panel string|false
---@field readonly_add string|false
---@field readonly_delete string|false
---@field readonly_edit string|false
---@field readonly_add_file string|false
---@field add_file_comment string|false
---@field popup_submit string|false
---@field popup_cancel string|false
---@field show_help string|false
---@field popup_cycle_type string|false
---@field popup_cycle_type_prev string|false
---@field toggle_reviewed string|false
---@field readonly_toggle_reviewed string|false
---@field toggle_reviewed_stay string|false
---@field mark_reviewed_next string|false
---@field next_hunk string|false
---@field prev_hunk string|false
---@field forward string|false move a PR review to the PR's new head
---@field move_draft string|false put the draft picked with m on the finish screen on the cursor line
---@field overview string|false open the PR overview
---@field thread_open string|false open the thread or draft on the cursor line in a float

---@class FathomCodediffConfig
---@field readonly boolean

---@class FathomUiConfig
---@field virtual_text boolean show threads (and drafts) as virtual lines under their lines in a PR review, not only signs

---@class FathomFocusConfig
---@field enabled boolean order the file panel by the PR's review focus
---@field file string|nil the focus JSON; nil uses the PR body under :Fathom N

---@type FathomConfig
M.defaults = {
  comment_types = {
    note = { key = "n", name = "Note", icon = "📝", hl = "FathomNote", line_hl = "FathomNoteLine" },
    suggestion = { key = "s", name = "Suggestion", icon = "💡", hl = "FathomSuggestion", line_hl = "FathomSuggestionLine" },
    issue = { key = "i", name = "Issue", icon = "⚠️", hl = "FathomIssue", line_hl = "FathomIssueLine" },
    praise = { key = "p", name = "Praise", icon = "✨", hl = "FathomPraise", line_hl = "FathomPraiseLine" },
    question = { key = "q", name = "Question", icon = "❓", hl = "FathomQuestion", line_hl = "FathomQuestionLine" },
  },
  -- The comment popup's types, in <Tab> order; the first is the default.
  comment_order = { "issue", "suggestion", "question", "note" },
  keymaps = {
    -- Edit mode (leader-based)
    add_comment = "<localleader>cc",
    add_note = "<localleader>cn",
    add_suggestion = "<localleader>cs",
    add_issue = "<localleader>ci",
    add_praise = "<localleader>cp",
    add_file_comment = "<localleader>cf",
    toggle_reviewed = "<localleader>cr",
    delete_comment = "<localleader>cd",
    edit_comment = "<localleader>ce",
    -- Navigation
    next_hunk = false,
    prev_hunk = false,
    next_comment = "]n",
    prev_comment = "[n",
    next_file = "<Tab>",
    prev_file = "<S-Tab>",
    toggle_file_panel = "f",
    -- Common actions
    list_comments = "c",
    export_clipboard = "C",
    send_sidekick = "S",
    clear_comments = "<C-r>",
    close = "q",
    toggle_readonly = "R",
    -- Readonly mode (simple keys)
    readonly_add = "i",
    readonly_delete = "d",
    readonly_edit = "e",
    readonly_add_file = "F",
    readonly_toggle_reviewed = "r",
    -- Both modes and the file panel (off by default)
    toggle_reviewed_stay = false,
    mark_reviewed_next = false,
    -- Pull request reviews
    forward = "<leader>vf",
    move_draft = "<leader>vm",
    overview = "<leader>vo",
    thread_open = "<leader>vt",
    -- Help
    show_help = "?",
    -- Popup keymaps
    popup_submit = "<C-s>",
    popup_cancel = "q",
    popup_cycle_type = "<Tab>",
    popup_cycle_type_prev = "<S-Tab>",
  },
  branch = {
    base = nil, -- automatic base for :Fathom branch; nil detects origin/HEAD, main, or master
    pick_base = false, -- open a second branch picker for the base
  },
  export = {
    header = table.concat({
      "I reviewed your code and have the following comments. Please address them.",
      "",
      "Comment types: ISSUE (problems to fix), SUGGESTION (improvements), QUESTION (please answer), NOTE (observations)",
      "Lines prefixed with ~ refer to the old (left) side of the diff.",
    }, "\n"),
    clipboard = true, -- copy exported markdown to the clipboard
    on_export = nil, -- function(markdown, comments) for tmux, an agent, a file...
    clear_on_close = true, -- q exports, archives and clears; C only exports
  },
  codediff = {
    readonly = true,
  },
  pr = {
    repo_dirs = {}, -- where :Fathom owner/repo#18 looks for a checkout of owner/repo
    worktree_cmd = nil, -- function(branch, base) returning argv that creates a worktree and prints its path last
    first_open_wait_ms = 300, -- a PR never opened before waits this long for gh to name its branches before fetching
  },
  ui = {
    virtual_text = false, -- PR reviews: threads and drafts as virtual lines under their lines; signs only when false
  },
  focus = {
    enabled = false, -- Core files first, then Peripheral, each with its intent
    file = nil, -- nil uses the PR body under :Fathom N
  },
}

---@type FathomConfig
M.config = vim.deepcopy(M.defaults)

---@param opts? FathomConfig
function M.setup(opts)
  -- deepcopy: tbl_deep_extend assigns nested tables by reference when only
  -- one side has them, so edits to config.get() would leak into the defaults
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  -- A list replaces the default instead of merging by index
  if opts and opts.comment_order then
    M.config.comment_order = vim.deepcopy(opts.comment_order)
  end
end

---@return FathomConfig
function M.get()
  return M.config
end

return M
