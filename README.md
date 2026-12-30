# fathom.nvim

Review GitHub pull requests and local changes in Neovim, and send comments, change requests, and questions to a coding agent, to GitHub, or to the clipboard.

- Opens pull requests, the working tree, commits and branches in [codediff.nvim](https://github.com/esmuellert/codediff.nvim)'s side-by-side diff.
- Works from the prompt editor (Ctrl+G) of Claude Code, Codex and pi, and writes the review into the prompt.
- Shows GitHub's review threads in the diff. You can reply, comment, approve, request changes or merge.
- Allows edits to the code during a review of a pull request or the working tree.
- Saves your comments as drafts, so you can close a review and continue it later.

## Requirements

- Neovim 0.10 or newer, and git
- [codediff.nvim](https://github.com/esmuellert/codediff.nvim)
- For pull requests: [gh](https://cli.github.com/) CLI, logged in
- Optional: [telescope.nvim](https://github.com/nvim-telescope/telescope.nvim), for the pull request picker

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "tjmisko/fathom.nvim",
  dependencies = { "esmuellert/codediff.nvim" },
  event = "VeryLazy",
  opts = {},
  keys = {
    { "<leader>rp", "<cmd>Fathom<cr>", desc = "Review a pull request" },
    { "<leader>rr", "<cmd>Fathom open<cr>", desc = "Review the working tree" },
    { "<leader>rn", ":Fathom note<cr>", mode = { "n", "x" }, desc = "Note on this line or selection" },
  },
}
```

Run `:checkhealth fathom` to check the setup.

## Usage

| Command | Opens |
|---|---|
| `:Fathom` | A list of open pull requests |
| `:Fathom 18` | Pull request 18 |
| `:Fathom open` | The working tree |
| `:Fathom commits [OLD NEW]` | A range of commits |
| `:Fathom branch [TARGET [BASE]]` | A branch against its base |

1. Start a review. From an agent, press Ctrl+G and run the command in the prompt buffer.
2. Comment on a line or a selection with `<leader>va`.
3. Type `:wq` in the last review window, or press `<leader>vq`, to open the finish screen.
4. Edit your comments, then choose a decision and where to send the review.
5. Press `<leader>Enter` to send it. If you approve a pull request, fathom then asks if you want to merge it.

To start a review from the shell, define a command:

```bash
review() { nvim "+Fathom $*"; }   # review, review 18, review owner/repo#18
```

## Keys

These are the main defaults during a review. `<leader>v?` lists them all.

| Key | Action |
|---|---|
| `<leader>va` | Comment on the line or selection |
| `<leader>vF` | Comment on the file |
| `<leader>ve` / `<leader>vd` | Edit / delete the draft here |
| `<leader>vt` | Open the thread here |
| `]n` / `[n` | Next / previous draft or thread |
| `<leader>vr` | Mark the file reviewed and open the next one |
| `]F` / `[F` | Next / previous unreviewed file |
| `<leader>vo` | Pull request description and conversation (`<leader>d` on the finish screen) |
| `<leader>vf` | Move the review to the pull request's newest commit |
| `<leader>vq` | Finish screen |

On the finish screen, `<leader>?` lists the keys.

## Configuration

Every option has a default. For example:

```lua
require("fathom").setup({
  keymaps = { overview = "<leader>vi", pull = false }, -- change or turn off a key
  ui = { virtual_text = true },                        -- show comments under their lines
  branch = { base = "origin/develop" },                -- the default for :Fathom branch
})
```

See `:help fathom.txt` for every command, key and option, and for how fathom handles worktrees, drafts and GitHub.

## Development

`make test` runs the unit tests and `make test-e2e` runs the end-to-end tests. See `:help fathom-tests`.

## Credits

Inspired by [review.nvim](https://github.com/georgeguimaraes/review.nvim) by George Guimarães, which was inspired by [tuicr](https://github.com/agavra/tuicr). Built on [codediff.nvim](https://github.com/esmuellert/codediff.nvim) by Yanuo Ma, with ideas from [octo.nvim](https://github.com/pwntester/octo.nvim).

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
