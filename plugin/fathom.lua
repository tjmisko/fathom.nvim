if vim.g.loaded_review then
  return
end
vim.g.loaded_review = true

local subcommands = {
  pr = { fn = function(args) require("fathom.pr").open(args[1]) end, desc = "Review a pull request (18, owner/repo#18, or pick one)" },
  exit = { fn = function(args) require("fathom.pr").exit(args[1] == "write") end, desc = "Finish the pull request review (:q and :wq in the last review window run this)" },
  view = {
    fn = function(args)
      if (args[1] or "reset") ~= "reset" then
        vim.notify("Unknown view action: " .. args[1] .. " (try :Fathom view reset)", vim.log.levels.ERROR, { title = "fathom.nvim" })
        return
      end
      require("fathom.pr").reset_view()
    end,
    desc = "Bring back the review's diff panes and file panel (:Fathom view reset)",
  },
  forward = { fn = function(args) require("fathom.pr").forward(args[1]) end, desc = "Move the PR review to the PR's new head, carrying the drafts (:Fathom forward [force])" },
  move = {
    fn = function(_, opts)
      require("fathom.pr").draft_move(opts.range > 0 and { opts.line1, opts.line2 } or nil)
    end,
    desc = "Put the draft picked with m on the finish screen on the cursor line (or :'<,'>Fathom move)",
  },
  overview = { fn = function() require("fathom.ui.overview").open() end, desc = "Open the PR overview: description, checks and conversation; c comments" },
  restore = { fn = function() require("fathom.pr").restore() end, desc = "Bring back a draft deleted, or a review archived with x, in the review open now" },
  open = { fn = function() require("fathom").open() end, desc = "Open codediff with review" },
  commits = { fn = function(args) require("fathom").open_commits(args[1], args[2]) end, desc = "Select commits to review (optional: SHA or rev1 rev2)" },
  branch = { fn = function(args) require("fathom").open_branch(args[1], args[2]) end, desc = "Review a branch against its base (TARGET [BASE], or pick target and optionally base)" },
  close = { fn = function() require("fathom").close() end, desc = "Finish the review on the finish screen" },
  export = { fn = function() require("fathom").export() end, desc = "Copy the drafts to the clipboard" },
  preview = { fn = function() require("fathom").preview() end, desc = "Preview exported markdown" },
  sidekick = { fn = function() require("fathom.drafts").to_sidekick() end, desc = "Send comments to sidekick.nvim" },
  clear = { fn = function() require("fathom").clear() end, desc = "Archive all comments (:Fathom restore brings them back)" },
  list = { fn = function() require("fathom.drafts").list() end, desc = "List all comments" },
  toggle = { fn = function() require("fathom").toggle_readonly() end, desc = "Toggle readonly/edit mode" },
  note = {
    fn = function(_, opts)
      local drafts = require("fathom.drafts")
      if opts.range > 0 then
        drafts.add_for_range(nil, opts.line1, opts.line2)
      else
        drafts.add_with_menu()
      end
    end,
    desc = "Add a comment on the current line (or :'<,'>Fathom note for a range) in any file",
  },
  edit = { fn = function() require("fathom.ui.thread").edit_at_cursor() end, desc = "Edit the comment at the cursor" },
  delete = { fn = function() require("fathom.drafts").delete_at_cursor() end, desc = "Delete the comment at the cursor (into the archive)" },
}

local subcommand_names = vim.tbl_keys(subcommands)

vim.api.nvim_create_user_command("Fathom", function(opts)
  local args = opts.fargs
  local cmd = args[1]

  -- No subcommand, or a PR number: review a pull request
  if not cmd or cmd == "" or require("fathom.pr").parse_spec(cmd) then
    require("fathom.pr").open(cmd)
    return
  end

  local subcmd = subcommands[cmd]
  if subcmd then
    -- Pass remaining args to the subcommand
    local subargs = { unpack(args, 2) }
    subcmd.fn(subargs, opts)
  else
    vim.notify("Unknown subcommand: " .. cmd .. "\nAvailable: " .. table.concat(subcommand_names, ", "), vim.log.levels.ERROR, { title = "fathom.nvim" })
  end
end, {
  nargs = "*",
  range = true,
  complete = function(arg_lead, cmd_line)
    local parts = vim.split(cmd_line, "%s+", { trimempty = true })
    local typing_second = #parts == 3 or (#parts == 2 and cmd_line:match("%s$"))
    if parts[2] == "view" and typing_second then
      return vim.tbl_filter(function(c)
        return c:find(arg_lead, 1, true) == 1
      end, { "reset" })
    end
    if parts[2] == "forward" and typing_second then
      return vim.tbl_filter(function(c)
        return c:find(arg_lead, 1, true) == 1
      end, { "force" })
    end
    -- If still typing first arg (subcommand), complete subcommands
    if #parts <= 2 then
      return vim.tbl_filter(function(c)
        return c:find(arg_lead, 1, true) == 1
      end, subcommand_names)
    end
    return {}
  end,
  desc = "Fathom commands",
})
