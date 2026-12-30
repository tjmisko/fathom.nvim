-- :Fathom and its subcommands. A bare :Fathom, or one given a pull request
-- (18, owner/repo#18), reviews a pull request.
if vim.g.loaded_fathom then
  return
end
vim.g.loaded_fathom = true

---@class fathom.Subcommand
---@field name string
---@field run fun(args: string[], command: table) args after the subcommand; command: the user command's opts
---@field desc string
---@field choices string[]|nil what the argument after it completes to

---Every subcommand; completion offers them sorted by name.
---@type fathom.Subcommand[]
local SUBCOMMANDS = {
  {
    name = "pr",
    desc = "Review a pull request (18, owner/repo#18, or pick one)",
    run = function(args)
      require("fathom.pr").open(args[1])
    end,
  },
  {
    name = "exit",
    desc = "Finish the pull request review (:q and :wq in the last review window run this)",
    run = function(args)
      require("fathom.pr").exit(args[1] == "write", args[2] == "all")
    end,
  },
  {
    name = "view",
    desc = "Bring back the review's diff panes and file panel (:Fathom view reset)",
    choices = { "reset" },
    run = function(args)
      local action = args[1] or "reset"
      if action ~= "reset" then
        vim.notify("Unknown view action: " .. action .. " (try :Fathom view reset)", vim.log.levels.ERROR, { title = "fathom.nvim" })
        return
      end
      require("fathom.pr").reset_view()
    end,
  },
  {
    name = "forward",
    desc = "Move the PR review to the PR's new head, carrying the drafts (:Fathom forward [force])",
    choices = { "force" },
    run = function(args)
      require("fathom.pr").forward(args[1])
    end,
  },
  {
    name = "move",
    desc = "Put the draft picked with <leader>m on the finish screen on the cursor line (or :'<,'>Fathom move)",
    run = function(_, command)
      local lines = command.range > 0 and { command.line1, command.line2 } or nil
      require("fathom.pr").draft_move(lines)
    end,
  },
  {
    name = "pull",
    desc = "Pull the open PR review from GitHub in the background, as R in the overview",
    run = function()
      require("fathom.pr").pull()
    end,
  },
  {
    name = "overview",
    desc = "Open the PR overview: description, checks and conversation; c comments",
    run = function()
      require("fathom.ui.overview").open()
    end,
  },
  {
    name = "restore",
    desc = "Bring back a draft deleted, or a review archived with <leader>x, in the review open now",
    run = function()
      require("fathom.pr").restore()
    end,
  },
  {
    name = "open",
    desc = "Review the working tree against HEAD",
    run = function()
      require("fathom").open()
    end,
  },
  {
    name = "commits",
    desc = "Review commits (REV, or REV_OLD REV_NEW, or pick a range)",
    run = function(args)
      require("fathom").open_commits(args[1], args[2])
    end,
  },
  {
    name = "branch",
    desc = "Review a branch against its base (TARGET [BASE], or pick them)",
    run = function(args)
      require("fathom").open_branch(args[1], args[2])
    end,
  },
  {
    name = "close",
    desc = "Finish the review on the finish screen",
    run = function()
      require("fathom.drafts").review_finish()
    end,
  },
  {
    name = "export",
    desc = "Copy the drafts to the clipboard",
    run = function()
      require("fathom.drafts").export_clipboard()
    end,
  },
  {
    name = "preview",
    desc = "Show the drafts as they would be exported",
    run = function()
      require("fathom.drafts").preview()
    end,
  },
  {
    name = "clear",
    desc = "Archive every draft (:Fathom restore brings them back)",
    run = function()
      require("fathom.drafts").review_clear()
    end,
  },
  {
    name = "list",
    desc = "List the drafts",
    run = function()
      require("fathom.drafts").list()
    end,
  },
  {
    name = "note",
    desc = "Comment on the cursor line (or :'<,'>Fathom note for lines) in any file",
    run = function(_, command)
      local drafts = require("fathom.drafts")
      if command.range > 0 then
        drafts.add_for_range(nil, command.line1, command.line2)
        return
      end
      drafts.add_at_cursor()
    end,
  },
  {
    name = "edit",
    desc = "Edit the draft at the cursor",
    run = function()
      require("fathom.ui.thread").edit_at_cursor()
    end,
  },
  {
    name = "delete",
    desc = "Delete the draft at the cursor (into the archive)",
    run = function()
      require("fathom.drafts").delete_at_cursor()
    end,
  },
}

---@type table<string, fathom.Subcommand>
local subcommand_by_name = {}
---@type string[]
local subcommand_names = {}
for _, subcommand in ipairs(SUBCOMMANDS) do
  subcommand_by_name[subcommand.name] = subcommand
  table.insert(subcommand_names, subcommand.name)
end
table.sort(subcommand_names)

---@param candidates string[]
---@param prefix string
---@return string[]
local function starting_with(candidates, prefix)
  return vim.tbl_filter(function(candidate)
    return vim.startswith(candidate, prefix)
  end, candidates)
end

---Completion for :Fathom: the subcommand, then its argument when it takes
---one of a few words.
---@param word_typed string
---@param command_line string
---@return string[]
local function fathom_complete(word_typed, command_line)
  local words = vim.split(command_line, "%s+", { trimempty = true })
  local typing_new_word = command_line:match("%s$") ~= nil
  -- The word being typed: 2 is the subcommand, 3 its argument.
  local word_index = typing_new_word and #words + 1 or #words
  if word_index <= 2 then
    return starting_with(subcommand_names, word_typed)
  end
  local subcommand = subcommand_by_name[words[2]]
  if word_index ~= 3 or not subcommand or not subcommand.choices then
    return {}
  end
  return starting_with(subcommand.choices, word_typed)
end

---@param command table the user command's opts
local function fathom_run(command)
  local name = command.fargs[1]
  if not name or name == "" or require("fathom.pr").parse_spec(name) then
    require("fathom.pr").open(name)
    return
  end
  local subcommand = subcommand_by_name[name]
  if not subcommand then
    vim.notify("No :Fathom subcommand " .. name .. "\nSubcommands: " .. table.concat(subcommand_names, ", "), vim.log.levels.ERROR, { title = "fathom.nvim" })
    return
  end
  subcommand.run(vim.list_slice(command.fargs, 2), command)
end

vim.api.nvim_create_user_command("Fathom", fathom_run, {
  desc = "fathom.nvim: review pull requests and local changes",
  nargs = "*",
  range = true,
  complete = fathom_complete,
})
