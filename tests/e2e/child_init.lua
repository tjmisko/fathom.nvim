-- The child Neovim every e2e file drives (E.restart starts it with this
-- file): fathom and the real codediff.nvim from deps/, and a screen that
-- draws the same on every run, so the reference screenshots hold.
local project_dir = vim.fn.getcwd()
vim.opt.runtimepath:prepend(project_dir .. "/deps/codediff.nvim")
vim.opt.runtimepath:prepend(project_dir)

-- No swap prompts, and nothing on screen that changes between runs: no
-- status or ruler (a split's status line would show a temp path), no shown
-- command, no intro.
vim.o.swapfile = false
vim.o.laststatus = 0
vim.o.statusline = " "
vim.o.ruler = false
vim.o.showcmd = false
vim.opt.shortmess:append("I")

-- What an export copies is read back with getreg("+"); a table holds it in
-- place of the system clipboard.
local registers_fake = { ["+"] = {}, ["*"] = {} }
vim.g.clipboard = {
  name = "e2e",
  copy = {
    ["+"] = function(lines)
      registers_fake["+"] = lines
    end,
    ["*"] = function(lines)
      registers_fake["*"] = lines
    end,
  },
  paste = {
    ["+"] = function()
      return registers_fake["+"]
    end,
    ["*"] = function()
      return registers_fake["*"]
    end,
  },
}

require("codediff").setup({})

-- The issue icon's default ends in U+FE0F, which takes one or two cells
-- depending on when the screen was redrawn; a plain sign keeps every row of
-- a screenshot in its column.
require("fathom").setup({ comment_types = { issue = { icon = "⚠" } } })
