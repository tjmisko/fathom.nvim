-- fathom's options: the defaults, the user's setup() merged over them, and
-- reading key options.
local M = {}

---@class fathom.CommentType
---@field key string the letter naming the type (kept for configs that set it)
---@field name string shown in the compose float and the draft list
---@field icon string shown before the name
---@field hl string highlight group of its chip and signs

---A key, several keys for one action, or false for none.
---@alias FathomKey string|string[]|false

---Every review action takes a FathomKey. The review-buffer keys are local to
---the review's diff buffers (and the file panel, for reviewed marks and file
---navigation) and go when the review closes. No default is one of Vim's own
---commands or Neovim's default mappings (tests/test_keymaps.lua checks);
---plain keys appear only in fathom's own windows (the popup_* keys).
---@class FathomKeymaps
---@field add_comment FathomKey comment on the line or selection; the popup picks the type
---@field add_note FathomKey note on the line or selection
---@field add_suggestion FathomKey suggestion on the line or selection
---@field add_issue FathomKey issue on the line or selection
---@field add_praise FathomKey praise on the line or selection
---@field add_file_comment FathomKey comment on the whole file
---@field edit_comment FathomKey edit the draft at the cursor
---@field delete_comment FathomKey delete the draft at the cursor (into the archive)
---@field list_comments FathomKey list the drafts
---@field export_clipboard FathomKey copy the export to the clipboard and show it
---@field clear_comments FathomKey archive every draft
---@field toggle_reviewed FathomKey mark the file reviewed, go to the next unreviewed one (again: unmark)
---@field toggle_reviewed_stay FathomKey toggle the file's reviewed mark and stay (file panel too)
---@field mark_reviewed_next FathomKey mark the file reviewed, go to the next unreviewed one (file panel too)
---@field toggle_file_panel FathomKey show or hide the file panel
---@field overview FathomKey open the PR overview
---@field thread_open FathomKey open the thread or draft on the cursor line in a float
---@field forward FathomKey move a PR review to the PR's new head
---@field pull FathomKey pull the PR review from GitHub (:Fathom pull)
---@field move_draft FathomKey put the draft picked with <leader>m on the finish screen on the cursor line
---@field close FathomKey finish the review on the finish screen
---@field show_help FathomKey list fathom's keys
---@field next_comment FathomKey next draft or thread, across files
---@field prev_comment FathomKey previous draft or thread, across files
---@field next_file FathomKey next unreviewed file (file panel too)
---@field prev_file FathomKey previous unreviewed file (file panel too)
---@field next_hunk FathomKey next hunk
---@field prev_hunk FathomKey previous hunk
---@field popup_submit FathomKey save the comment (compose float)
---@field popup_cancel FathomKey cancel the comment, Normal mode (compose float)
---@field popup_cycle_type FathomKey next comment type (compose float)
---@field popup_cycle_type_prev FathomKey previous comment type (compose float)

---@class FathomBranchConfig
---@field base string|nil what :Fathom branch compares against; nil: origin/HEAD, main or master
---@field pick_base boolean ask for the base in a second picker

---@class FathomExportConfig
---@field header string prepended to the exported markdown
---@field clipboard boolean copy the export to the + and * registers
---@field on_export nil|fun(markdown: string, drafts: fathom.Draft[]) called on every export

---@class FathomPrConfig
---@field repo_dirs string[] where :Fathom owner/repo#18 looks for a checkout of owner/repo
---@field worktree_cmd nil|fun(branch: string, base: string): string[] argv that creates a worktree and prints its path last
---@field first_open_wait_ms integer how long a PR never opened before waits for gh to name its branches

---@class FathomUiConfig
---@field virtual_text boolean threads and drafts as virtual lines under their lines, not signs

---@class FathomFocusConfig
---@field enabled boolean order the file panel by the PR's review focus
---@field file string|nil the focus JSON; nil reads the PR body under :Fathom N

---@class FathomConfig
---@field comment_types table<string, fathom.CommentType>
---@field comment_order string[] the compose float's types, in <Tab> order; the first is the default
---@field keymaps FathomKeymaps
---@field branch FathomBranchConfig
---@field export FathomExportConfig
---@field pr FathomPrConfig
---@field ui FathomUiConfig
---@field focus FathomFocusConfig

---What every export to an agent or the clipboard starts with.
local EXPORT_HEADER = table.concat({
  "Here is my review of your changes. Work through each comment below.",
  "",
  "Types: ISSUE is a problem to fix, SUGGESTION an improvement to make, QUESTION something to answer, NOTE something to know.",
  "A ~ before a line number means the old (left) side of the diff.",
}, "\n")

---@type FathomConfig
M.defaults = {
  comment_types = {
    issue = { key = "i", name = "Issue", icon = "⚠️", hl = "FathomIssue" },
    suggestion = { key = "s", name = "Suggestion", icon = "💡", hl = "FathomSuggestion" },
    question = { key = "q", name = "Question", icon = "❓", hl = "FathomQuestion" },
    note = { key = "n", name = "Note", icon = "📝", hl = "FathomNote" },
    praise = { key = "p", name = "Praise", icon = "✨", hl = "FathomPraise" },
  },
  comment_order = { "issue", "suggestion", "question", "note" },
  -- In the review's diff buffers everything sits under <leader>v or on
  -- bracket pairs Vim leaves free; the popup_* keys work in the compose
  -- float only.
  keymaps = {
    add_comment = "<leader>va",
    add_file_comment = "<leader>vF",
    edit_comment = "<leader>ve",
    delete_comment = "<leader>vd",
    list_comments = "<leader>vl",
    export_clipboard = "<leader>vy",
    toggle_reviewed = "<leader>vr",
    toggle_file_panel = "<leader>vb",
    overview = "<leader>vo",
    thread_open = "<leader>vt",
    forward = "<leader>vf",
    pull = "<leader>vp",
    move_draft = "<leader>vm",
    close = "<leader>vq",
    show_help = "<leader>v?",
    next_comment = "]n", -- drafts and threads, across files
    prev_comment = "[n", -- as ]n, backwards
    next_file = "]F",
    prev_file = "[F",
    add_note = false,
    add_suggestion = false,
    add_issue = false,
    add_praise = false,
    clear_comments = false,
    toggle_reviewed_stay = false,
    mark_reviewed_next = false,
    next_hunk = false,
    prev_hunk = false,
    popup_submit = "<C-s>", -- s for save
    popup_cancel = "q", -- Normal mode only
    popup_cycle_type = "<Tab>", -- also in Insert mode
    popup_cycle_type_prev = "<S-Tab>",
  },
  branch = { base = nil, pick_base = false },
  export = { header = EXPORT_HEADER, clipboard = true, on_export = nil },
  pr = { repo_dirs = {}, worktree_cmd = nil, first_open_wait_ms = 300 },
  ui = { virtual_text = false },
  focus = { enabled = false, file = nil },
}

---The options in effect. Edits to it take effect; setup() replaces it.
---@type FathomConfig
M.config = nil

---The user's options without the ones that are not what fathom reads: each
---top-level option is a table. `keymaps = false` would otherwise break every
---review half way in.
---@param options_user any
---@return table
local function options_checked(options_user)
  local function warn(message)
    vim.notify(message .. "; using the default", vim.log.levels.WARN, { title = "fathom.nvim" })
  end
  if type(options_user) ~= "table" then
    warn("setup() takes a table of options, not " .. type(options_user))
    return {}
  end
  local options = {}
  for name, value in pairs(options_user) do
    local expected = type(M.defaults[name])
    if expected ~= "nil" and type(value) ~= expected then
      warn(string.format("The option %s must be a %s, not %s", name, expected, vim.inspect(value)))
    else
      options[name] = value
    end
  end
  return options
end

---Merge `options_user` over the defaults. Tables merge key by key, except
---comment_order, a list, which replaces the default whole. An option of the
---wrong type is reported and left at its default.
---@param options_user FathomConfig|nil
function M.setup(options_user)
  options_user = options_checked(options_user == nil and {} or options_user)
  -- The defaults are copied first: tbl_deep_extend shares a nested table
  -- found on one side only, and editing the options would edit the defaults.
  local options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), options_user)
  if options_user.comment_order then
    options.comment_order = vim.deepcopy(options_user.comment_order)
  end
  M.config = options
end

---The options in effect.
---@return FathomConfig
function M.get()
  return M.config
end

---A key option as its list of keys: none for false, nil, an empty string or
---anything not a key; non-string entries of a list are skipped.
---@param key FathomKey|nil
---@return string[]
function M.keys(key)
  if type(key) == "string" then
    return key ~= "" and { key } or {}
  end
  if type(key) ~= "table" then
    return {}
  end
  local keys = {}
  for _, each in ipairs(key) do
    if type(each) == "string" and each ~= "" then
      table.insert(keys, each)
    end
  end
  return keys
end

M.setup()

return M
