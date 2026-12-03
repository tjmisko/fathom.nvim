if vim.g.loaded_review then
  return
end
vim.g.loaded_review = true

local subcommands = {
  pr = { fn = function(args) require("review.pr").open(args[1]) end, desc = "Review a pull request (18, owner/repo#18, or pick one)" },
  exit = { fn = function(args) require("review.pr").exit(args[1] == "write") end, desc = "Finish the pull request review (:q and :wq in the last review window run this)" },
  view = {
    fn = function(args)
      if (args[1] or "reset") ~= "reset" then
        vim.notify("Unknown view action: " .. args[1] .. " (try :Review view reset)", vim.log.levels.ERROR, { title = "review.nvim" })
        return
      end
      require("review.pr").reset_view()
    end,
    desc = "Bring back the review's diff panes and file panel (:Review view reset)",
  },
  open = { fn = function() require("review").open() end, desc = "Open codediff with review" },
  commits = { fn = function(args) require("review").open_commits(args[1], args[2]) end, desc = "Select commits to review (optional: SHA or rev1 rev2)" },
  branch = { fn = function(args) require("review").open_branch(args[1], args[2]) end, desc = "Review a branch against its base (TARGET [BASE], or pick target and optionally base)" },
  close = { fn = function() require("review").close() end, desc = "Close and export to clipboard" },
  export = { fn = function() require("review").export() end, desc = "Export comments to clipboard" },
  preview = { fn = function() require("review").preview() end, desc = "Preview exported markdown" },
  sidekick = { fn = function() require("review.export").to_sidekick() end, desc = "Send comments to sidekick.nvim" },
  clear = { fn = function() require("review").clear() end, desc = "Clear all comments" },
  list = { fn = function() require("review.comments").list() end, desc = "List all comments" },
  toggle = { fn = function() require("review").toggle_readonly() end, desc = "Toggle readonly/edit mode" },
  note = {
    fn = function(_, opts)
      local comments = require("review.comments")
      if opts.range > 0 then
        comments.add_for_range(nil, opts.line1, opts.line2)
      else
        comments.add_with_menu()
      end
    end,
    desc = "Add a comment on the current line (or :'<,'>Review note for a range) in any file",
  },
  edit = { fn = function() require("review.comments").edit_at_cursor() end, desc = "Edit the comment at the cursor" },
  delete = { fn = function() require("review.comments").delete_at_cursor() end, desc = "Delete the comment at the cursor" },
}

local subcommand_names = vim.tbl_keys(subcommands)

vim.api.nvim_create_user_command("Review", function(opts)
  local args = opts.fargs
  local cmd = args[1]

  -- No subcommand, or a PR number: review a pull request
  if not cmd or cmd == "" or require("review.pr").parse_spec(cmd) then
    require("review.pr").open(cmd)
    return
  end

  local subcmd = subcommands[cmd]
  if subcmd then
    -- Pass remaining args to the subcommand
    local subargs = { unpack(args, 2) }
    subcmd.fn(subargs, opts)
  else
    vim.notify("Unknown subcommand: " .. cmd .. "\nAvailable: " .. table.concat(subcommand_names, ", "), vim.log.levels.ERROR, { title = "review.nvim" })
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
    -- If still typing first arg (subcommand), complete subcommands
    if #parts <= 2 then
      return vim.tbl_filter(function(c)
        return c:find(arg_lead, 1, true) == 1
      end, subcommand_names)
    end
    return {}
  end,
  desc = "Review commands",
})
