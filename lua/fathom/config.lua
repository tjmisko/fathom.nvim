local M = {}

---@class FathomConfig
---@field comment_types table<string, CommentType>
---@field comment_order string[]
---@field keymaps FathomKeymaps
---@field branch { base: string|nil, pick_base: boolean }
---@field export FathomExportConfig
---@field focus FathomFocusConfig
---@field ui FathomUiConfig

---@class FathomExportConfig
---@field header string header block prepended to exported markdown
---@field clipboard boolean copy the markdown to the + and * registers
---@field on_export nil|fun(markdown: string, drafts: fathom.Draft[]) called on every export (C, :Fathom export)

---@class CommentType
---@field key string
---@field name string
---@field icon string
---@field hl string

---Every action takes a key, a list of keys, or false to turn it off. The
---review-buffer keys are buffer-local to the review's diff buffers (the file
---panel for the reviewed marks and file navigation) and are removed when the
---review closes. No default is one of Vim's own commands or Neovim's default
---mappings (tests/test_keymaps.lua checks).
---@alias FathomKey string|string[]|false

---@class FathomKeymaps
---@field add_comment FathomKey comment on the line, or the selection (n, x); the popup picks the type
---@field add_note FathomKey a note on the line or selection (n, x)
---@field add_suggestion FathomKey a suggestion on the line or selection (n, x)
---@field add_issue FathomKey an issue on the line or selection (n, x)
---@field add_praise FathomKey a praise on the line or selection (n, x)
---@field add_file_comment FathomKey comment on the whole file
---@field edit_comment FathomKey edit the draft at the cursor
---@field delete_comment FathomKey delete the draft at the cursor (into the archive)
---@field list_comments FathomKey list the drafts
---@field export_clipboard FathomKey copy the export to the clipboard and show it
---@field clear_comments FathomKey archive all drafts
---@field toggle_reviewed FathomKey mark the file reviewed and go to the next unreviewed file (again to unmark)
---@field toggle_reviewed_stay FathomKey toggle the file's reviewed mark and stay (also in the file panel)
---@field mark_reviewed_next FathomKey mark the file reviewed and go to the next unreviewed file (also in the file panel)
---@field toggle_file_panel FathomKey show or hide the file panel
---@field overview FathomKey open the PR overview
---@field thread_open FathomKey open the thread or draft on the cursor line in a float
---@field forward FathomKey move a PR review to the PR's new head
---@field pull FathomKey pull the PR review from GitHub (:Fathom pull)
---@field move_draft FathomKey put the draft picked with m on the finish screen on the cursor line (n, x)
---@field close FathomKey finish the review on the finish screen
---@field show_help FathomKey list fathom's keys
---@field next_comment FathomKey next draft or thread, across files
---@field prev_comment FathomKey previous draft or thread, across files
---@field next_file FathomKey next unreviewed file (also in the file panel)
---@field prev_file FathomKey previous unreviewed file (also in the file panel)
---@field next_hunk FathomKey next hunk
---@field prev_hunk FathomKey previous hunk
---@field popup_submit FathomKey submit the comment popup (its own window)
---@field popup_cancel FathomKey cancel the comment popup, normal mode (its own window)
---@field popup_cycle_type FathomKey next comment type in the popup (its own window)
---@field popup_cycle_type_prev FathomKey previous comment type in the popup (its own window)

---@class FathomUiConfig
---@field virtual_text boolean show threads and drafts as virtual lines under their lines, not only signs (PR and local reviews)

---@class FathomFocusConfig
---@field enabled boolean order the file panel by the PR's review focus
---@field file string|nil the focus JSON; nil uses the PR body under :Fathom N

---@type FathomConfig
M.defaults = {
  comment_types = {
    note = { key = "n", name = "Note", icon = "📝", hl = "FathomNote" },
    suggestion = { key = "s", name = "Suggestion", icon = "💡", hl = "FathomSuggestion" },
    issue = { key = "i", name = "Issue", icon = "⚠️", hl = "FathomIssue" },
    praise = { key = "p", name = "Praise", icon = "✨", hl = "FathomPraise" },
    question = { key = "q", name = "Question", icon = "❓", hl = "FathomQuestion" },
  },
  -- The comment popup's types, in <Tab> order; the first is the default.
  comment_order = { "issue", "suggestion", "question", "note" },
  keymaps = {
    -- Review buffers. A key, a list of keys, or false.
    add_comment = "<leader>va",
    add_note = false,
    add_suggestion = false,
    add_issue = false,
    add_praise = false,
    add_file_comment = "<leader>vF",
    edit_comment = "<leader>ve",
    delete_comment = "<leader>vd",
    list_comments = "<leader>vl",
    export_clipboard = "<leader>vy",
    clear_comments = false,
    toggle_reviewed = "<leader>vr",
    toggle_reviewed_stay = false,
    mark_reviewed_next = false,
    toggle_file_panel = "<leader>vb",
    overview = "<leader>vo",
    thread_open = "<leader>vt",
    forward = "<leader>vf",
    pull = "<leader>vp",
    move_draft = "<leader>vm",
    close = "<leader>vq",
    show_help = "<leader>v?",
    next_comment = "]n",
    prev_comment = "[n",
    next_file = "]F",
    prev_file = "[F",
    next_hunk = false,
    prev_hunk = false,
    -- The comment popup, a window of fathom's own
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
    on_export = nil, -- function(markdown, drafts) for tmux, an agent, a file...
  },
  pr = {
    repo_dirs = {}, -- where :Fathom owner/repo#18 looks for a checkout of owner/repo
    worktree_cmd = nil, -- function(branch, base) returning argv that creates a worktree and prints its path last
    first_open_wait_ms = 300, -- a PR never opened before waits this long for gh to name its branches before fetching
  },
  ui = {
    virtual_text = false, -- threads and drafts as virtual lines under their lines; signs only when false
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

---A key option as a list of keys: one key, several for one action, or none
---when the option is false, nil or empty.
---@param key FathomKey|nil
---@return string[]
function M.keys(key)
  if type(key) == "table" then
    return vim.tbl_filter(function(each)
      return type(each) == "string" and each ~= ""
    end, key)
  end
  if type(key) ~= "string" or key == "" then
    return {}
  end
  return { key }
end

---@return FathomConfig
function M.get()
  return M.config
end

return M
