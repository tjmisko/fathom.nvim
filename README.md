# fathom.nvim

Read a diff you have never seen before, and leave comments on it: local changes, commits, branches and GitHub pull requests, on top of [codediff.nvim](https://github.com/esmuellert/codediff.nvim).

fathom.nvim started as a fork of [review.nvim](https://github.com/georgeguimaraes/review.nvim) by George Guimarães, and still contains its code; see [NOTICE](NOTICE). It also takes ideas from [octo.nvim](https://github.com/pwntester/octo.nvim). review.nvim was inspired by [tuicr](https://github.com/agavra/tuicr).

![fathom.nvim demo: adding typed comments in a codediff view and exporting them as markdown](assets/demo.gif)

*A review of a diff: an issue, a praise and a range suggestion. Then `C` exports them as markdown.*

## Features

- Comments on lines of a diff, with four types: Note, Suggestion, Issue and Praise
- Comments on a range of lines
- Signs for each comment, and with `ui.virtual_text` the comment under its lines
- One review file for each branch's working tree, commit range and pull request, kept across restarts
- A finish screen when you close a review: send to an agent's prompt or the clipboard, then archive the comments
- Markdown export for AI agents, with a callback for tmux, agents or files
- A command to send the comments to [sidekick.nvim](https://github.com/folke/sidekick.nvim)
- A commit picker to review specific commits
- A branch picker to review a branch against its base. The base is automatic, or you pick it. fathom.nvim uses the merge base and does not check out the branch.
- Notes on any file, exported with the review comments
- Files marked as reviewed: `r` marks a file and goes to the next one, and `<Tab>` skips reviewed files
- The diff view of codediff.nvim

## Requirements

- Neovim >= 0.10
- [codediff.nvim](https://github.com/esmuellert/codediff.nvim)
- [nui.nvim](https://github.com/MunifTanjim/nui.nvim)

## Installation

With lazy.nvim:

```lua
{
  "tjmisko/fathom.nvim",
  dependencies = {
    "esmuellert/codediff.nvim",
    "MunifTanjim/nui.nvim",
  },
  event = "VeryLazy",
  keys = {
    { "<leader>rr", "<cmd>Fathom<cr>", desc = "Review working tree" },
    { "<leader>rc", "<cmd>Fathom commits<cr>", desc = "Review commits" },
    { "<leader>rb", "<cmd>Fathom branch<cr>", desc = "Review branch" },
    { "<leader>rn", ":Fathom note<cr>", mode = { "n", "v" }, desc = "Fathom: note here" },
    { "<leader>re", "<cmd>Fathom edit<cr>", desc = "Fathom: edit comment" },
    { "<leader>rd", "<cmd>Fathom delete<cr>", desc = "Fathom: delete comment" },
    { "<leader>rx", "<cmd>Fathom export<cr>", desc = "Fathom: export" },
  },
  opts = {},
}
```

Some notes on this snippet:

- All the `keys` start with `<leader>r`, so which-key shows them together. Do not map `<leader>r` itself. If you do, Neovim waits for the timeout before it runs the mapping.
- `<leader>rn` uses `:` and not `<cmd>`. In visual mode, `:` becomes `:'<,'>Fathom note`, so the same key adds single-line notes and range notes.
- `event = "VeryLazy"` loads the plugin shortly after startup. Because of this, notes from earlier sessions show when you open a file. With `cmd = { "Fathom" }`, notes do not show until you run `:Fathom` in the session. Use `cmd` only if you do not use notes.
- In the diff view, the plugin sets the single-key mappings (`i`, `d`, `e`, `C`, `q` and others). See [Keybindings](#keybindings-in-diff-view).

## Usage

```vim
:Fathom              " Pick a pull request to review
:Fathom 18           " Review pull request 18 (also #18 or owner/repo#18)
:Fathom open         " Review the staged and unstaged changes
:Fathom commits      " Pick commits to review
:Fathom commits SHA  " Review a single commit (diffs SHA^ against SHA)
:Fathom commits REV1 REV2  " Review a revision range (no picker)
:Fathom branch       " Pick a branch to review (and its base, with branch.pick_base)
:Fathom branch TARGET [BASE]  " Review TARGET, such as origin/feature, against BASE (no picker)
:Fathom note         " Add a note on the current line of any file (:'<,'>Fathom note for a range)
:Fathom edit         " Edit the comment at the cursor
:Fathom delete       " Delete the comment at the cursor
:Fathom close        " Finish the review on the finish screen
:Fathom export       " Export the comments to the clipboard
:Fathom preview      " Show the export in a split
:Fathom sidekick     " Send the comments to sidekick.nvim
:Fathom list         " List all comments
:Fathom clear        " Archive all comments (:Fathom restore brings them back)
:Fathom restore      " Bring back a deleted comment or an archived review
:Fathom toggle       " Toggle readonly and edit mode
```

## Workflow

`:Fathom open` opens your staged and unstaged changes in a side-by-side diff. The diff opens in a new tab, with a file panel on the left. `:Fathom commits` lets you pick commits instead. `:Fathom branch` shows a list of branches, with your current branch first.

When you review your current branch, fathom.nvim compares the merge base with your working tree. Thus, the diff includes your uncommitted changes. When you review a different branch, such as `origin/feature-x`, fathom.nvim compares commits and does not check out the branch.

The base is `origin/HEAD`, `main` or `master`. To use a different base, set `branch.base` or give the base as the second argument. To pick the base from a list after the target, set `branch.pick_base = true`. `:Fathom branch TARGET [BASE]` never opens a picker.

`<Tab>` and `<S-Tab>` move between files, from the diff panes or the file panel. `f` shows or hides the file panel. `t` switches between the side-by-side layout and the inline layout. `<C-w>h` and `<C-w>l` move between the old (left) pane and the new (right) pane.

To add a comment, press `i` on the line and pick a type from the menu: note, suggestion, issue or praise. The comment box is a markdown buffer, so your `FileType markdown` settings, such as spell check, apply there. The comment shows as a sign in the sign column; with `ui = { virtual_text = true }` it also shows below the line.

For a comment on many lines, select the lines in visual mode and press `i`. For a comment on the whole file, press `F`. A comment on the left side shows only on the left side. A comment on the right side shows only on the right side.

When you finish a file, press `r`. The file gets a ✓ in the file panel, and the review goes to the next unreviewed file. `<Tab>` and `<S-Tab>` also skip reviewed files. To go to every file, reviewed or not, use `]f` and `[f` from codediff. Press `r` on a reviewed file to remove the mark. A mark stays only while the file is the same. If the file changes, the mark no longer applies, and `<Tab>` goes to the file again. The ✓ goes away at the next redraw of the file panel, for example when you go to a different file.

`]n` and `[n` go to the next comment and the previous comment. `e` edits the comment at the cursor, and `d` deletes it into the archive (`:Fathom restore` brings it back). `<leader>vt` shows the comment on the line in a float. `c` shows a list of all the comments in all the files. Pick a comment to go to it.

`C` copies the comments to the clipboard as markdown and shows a preview. `q` (or `:wq` in the last review window) opens the finish screen: write a review body with `e`, choose where it goes (`y` the clipboard, and `p` the agent's prompt when you ran `:Fathom open` from one), and press Enter. The comments are then archived and the next review starts empty. `q` on the finish screen pauses instead and keeps the comments; `x` archives them without sending. Paste the markdown into Claude Code, sidekick.nvim (`S`) or a different tool. The export looks like this:

```
1. **[ISSUE]** `src/api.ts:23` - This endpoint does not handle errors
2. **[SUGGESTION]** `src/utils.ts:~10` - The old implementation was cleaner
```

A `~` before the line number means the old (left) side of the diff.

## Pull requests

`:Fathom` lists the open pull requests with `gh`. Telescope shows the list from the last run at once and updates it when `gh` answers. Without Telescope, `vim.ui.select` shows the list. Paused reviews come first. `:Fathom 18` skips the list.

fathom.nvim fetches the pull request and opens it in the checkout that has its branch. When no checkout has the branch, it creates a worktree. It refuses when a Claude Code process runs in that checkout, unless that process started this Neovim. Comments and reviewed marks are kept for each pull request, so you can pause a review and resume it later. A paused review resumes when you open it again, until you archive it with `x` on the finish screen.

The review windows are the two diff panes and the file panel. `:q` or `:wq` in the last review window still open, or `:qa` or `:wqa` anywhere in the review tab, opens the finish screen. Its header shows the decision, where the review goes, and a line that says what Enter does. Below it are the review body and your comments.

When the checkout has commits the pull request on GitHub does not, the header shows `N unpushed`. The review is sent to GitHub against the pull request's head: comments move to their lines there, and the send line says how many comments are on lines that exist only in the unpushed commits. Those go into the review body and are marked in the list. Pushing first makes the note go away.

| Key | Action |
|-----|--------|
| `c`, `r`, `a` | Choose the decision: comment, request changes or approve |
| `p` | Send to the agent prompt: add the export to the file `:Fathom` was run from, save it, and quit Neovim with exit status 0. Shown only when that file is an agent's prompt (Codex, pi or Claude Code under Ctrl+G), and then on by default |
| `g` | Send to GitHub with `gh pr review` (on by default when there is no agent prompt) |
| `y` | Copy the export to the clipboard |
| `Enter` | Send. Each destination shows its result. The screen closes when all succeed; when one fails, the others are switched off and Enter retries it |
| `e` | Edit the review body |
| `space`, `o` | Show a comment's code and full text; open it in the diff |
| `q` | Pause. Keep the comments, marks and edits |
| `x` | Archive the comments and end the review. Edits in the checkout stay uncommitted |
| `Esc` | Go back to the review |

`:q` and `:wq` elsewhere keep their usual meaning. They close a fugitive status or commit-message window, a help window, or a review window while another review window is still open. Closing either diff pane ends codediff's view and closes the file panel with it. `:Fathom view reset` brings back the diff panes and the file panel, and keeps comments, marks and edits. Any other window in the review tab closes.

`:qa!` quits without the finish screen. When `:Fathom` runs from the command line (`nvim +Fathom`), Neovim quits after the review.

## Review focus

A pull request can say which files to read first. With `focus.enabled = true`, `:Fathom N` reads the PR body's `## Review focus` section: `### Core` and `### Peripheral` lists of `` `path` — intent`` bullets. Set `focus.file` to read a JSON file instead:

```json
{
  "core": [{ "path": "src/session.rs", "intent": "Make a session survive its agent restarting." }],
  "peripheral": [{ "path": "vendor/**", "intent": "Vendored update of X." }]
}
```

The file panel then lists the Core files first, in the given order, then the Peripheral files, then the other files. `<Tab>` and `]f` go through the files in this order. A `▎` marks each Core row, and the intent shows after the file name. The panel's top line shows the full intent of the open file. A path can be a glob (`*`, `**`). A path that ends in `/` matches all the files in that directory.

## Notes on any file

![fathom.nvim notes demo: leaving notes on files with no diff open, then seeing them in the review and the export](assets/notes.gif)

*Notes added while reading files, with no diff open. The notes show in the review and in the export like all other comments.*

You do not need a diff to add a comment. Run `:Fathom note` on a line of a file in the repository to open the comment popup. For a visual selection, use `:'<,'>Fathom note`. Notes show in the buffer while you read. They also show in the diff when you open a review, and they go into the same export as the other comments.

`:Fathom edit` and `:Fathom delete` work at the cursor in all buffers. `:Fathom list` also works with no diff open: pick a note to open its file at that line. Outside the diff, there are no default keymaps. The [installation](#installation) snippet maps `<leader>rn`, `<leader>re` and `<leader>rd` for these commands.

Notes follow your edits. While the buffer is open, each note is attached to an extmark. When you write the file, fathom.nvim updates the stored line numbers. If you add lines above a note, the note stays on the same code.

fathom.nvim finds files in the git repository of the Neovim working directory. It refuses a note on a file from a different repository.

## How comments are stored

fathom.nvim keeps one review file for each thing you review, in `~/.local/share/nvim/fathom/<repo>/` (the Neovim data directory): `local-<branch>.json` for the working tree of a branch (`:Fathom open`, `:Fathom branch` of the branch checked out, and notes on any file), `local-<A>..<B>.json` for a range of commits, `local-<branch>.json` for a branch you have not checked out, and `pr-<n>.json` for a pull request. Comments stay after a restart, so you can stop a review and continue it later. When a branch moved since you last reviewed it, its comments move with their lines; a comment whose lines changed is marked outdated.

Sending from the finish screen, or `x` there, ends a review round: the review file moves to `archive/` with a timestamp. `C` and `:Fathom export` only export, so you can examine the output during the review. `:Fathom clear` also archives the review. Deleted comments go to the archive too; `:Fathom restore` brings them back.

The reviewed marks are in a file next to the review file. Ending the round and `:Fathom clear` remove them. A mark is for the exact contents of both sides of the diff. If one side changes, the mark no longer applies.

Comments from versions before the review files (the per-repository store) are not read, moved or deleted.

## Keybindings (in diff view)

**Readonly mode** (default):
| Key | Action |
|-----|--------|
| `i` | Add a comment (pick the type from a menu) |
| `F` | Add a comment on the whole file |
| `r` | Mark the file as reviewed and go to the next unreviewed file (press again to remove the mark) |
| `d` | Delete the comment at the cursor |
| `e` | Edit the comment at the cursor |
| `c` | List all comments |
| `f` | Show or hide the file panel |
| `R` | Toggle readonly and edit mode |
| `<Tab>` | Next unreviewed file |
| `<S-Tab>` | Previous unreviewed file |
| `]f` / `[f` | Next file and previous file, including reviewed files (from codediff) |
| `]n` | Next comment |
| `[n` | Previous comment |
| `C` | Export to the clipboard and show a preview |
| `S` | Send the comments to sidekick.nvim |
| `<C-r>` | Archive all comments |
| `q` | Finish the review on the finish screen |
| `t` | Toggle the side-by-side and inline layouts |
| `?` | Show the fathom.nvim help |
| `g?` | Show the codediff help |

**Edit mode** (when `codediff.readonly = false`):
| Key | Action |
|-----|--------|
| `<localleader>cc` | Add a comment (pick the type from a menu) |
| `<localleader>cn/cs/ci/cp` | Add a Note, Suggestion, Issue or Praise |
| `<localleader>cf` | Add a comment on the whole file |
| `<localleader>cr` | Mark the file as reviewed and go to the next unreviewed file (press again to remove the mark) |
| `<localleader>cd` | Delete the comment |
| `<localleader>ce` | Edit the comment |

**Comment popup** (when you add or edit a comment):
| Key | Action |
|-----|--------|
| `Enter` | Insert mode: add a new line. Normal mode: submit the comment |
| `Ctrl+s` | Submit the comment |
| `Tab` | Go to the next comment type |
| `Esc` / `q` | Cancel (normal mode) |

## Configuration

To disable a keymap, set it to `false`.

**Keymap options**
| Option | Default | Action |
|--------|---------|--------|
| `add_comment` | `<localleader>cc` | Add a comment, pick the type (edit mode) |
| `add_note` | `<localleader>cn` | Add a note (edit mode) |
| `add_suggestion` | `<localleader>cs` | Add a suggestion (edit mode) |
| `add_issue` | `<localleader>ci` | Add an issue (edit mode) |
| `add_praise` | `<localleader>cp` | Add a praise (edit mode) |
| `add_file_comment` | `<localleader>cf` | Add a comment on the whole file (edit mode) |
| `toggle_reviewed` | `<localleader>cr` | Mark the file as reviewed and go to the next unreviewed file, or remove the mark (edit mode) |
| `delete_comment` | `<localleader>cd` | Delete the comment (edit mode) |
| `edit_comment` | `<localleader>ce` | Edit the comment (edit mode) |
| `next_comment` | `]n` | Next comment |
| `prev_comment` | `[n` | Previous comment |
| `next_file` | `<Tab>` | Next unreviewed file |
| `prev_file` | `<S-Tab>` | Previous unreviewed file |
| `toggle_file_panel` | `f` | Show or hide the file panel |
| `list_comments` | `c` | List all comments |
| `export_clipboard` | `C` | Export to the clipboard |
| `send_sidekick` | `S` | Send the comments to sidekick.nvim |
| `clear_comments` | `<C-r>` | Archive all comments |
| `close` | `q` | Finish the review on the finish screen |
| `toggle_readonly` | `R` | Toggle readonly and edit mode |
| `show_help` | `?` | Show the fathom.nvim help |
| `readonly_add` | `i` | Add a comment (readonly mode) |
| `readonly_add_file` | `F` | Add a comment on the whole file (readonly mode) |
| `readonly_toggle_reviewed` | `r` | Mark the file as reviewed and go to the next unreviewed file, or remove the mark (readonly mode) |
| `readonly_delete` | `d` | Delete the comment (readonly mode) |
| `readonly_edit` | `e` | Edit the comment (readonly mode) |
| `popup_submit` | `<C-s>` | Submit the comment (popup, insert mode and normal mode) |
| `popup_cancel` | `q` | Cancel the comment (popup, normal mode) |
| `popup_cycle_type` | `<Tab>` | Go to the next comment type (popup) |

**Other options**
| Option | Default | Meaning |
|--------|---------|---------|
| `codediff.readonly` | `true` | Make the diff panes read-only and use the single-key mappings above |
| `branch.base` | `nil` | The base for `:Fathom branch`. With `nil`, use `origin/HEAD`, then `main` or `master` |
| `branch.pick_base` | `false` | After you pick a target, open a second picker for its base |
| `export.header` | The four-line header in [Export format](#export-format) | The text at the top of every export |
| `export.clipboard` | `true` | Copy the export to the `+` and `*` registers |
| `export.on_export` | `nil` | `function(markdown, drafts)` that runs on every export (`C`, `:Fathom export`) |
| `pr.repo_dirs` | `{}` | Directories whose subdirectories `:Fathom owner/repo#18` searches for a checkout |
| `pr.worktree_cmd` | `nil` | `function(branch, base)` returning a command that creates a worktree and prints its path last. With `nil`, `git worktree add` next to the repository |
| `pr.first_open_wait_ms` | `300` | How long the first open of a PR (no cache) waits for GitHub to name its base and head before fetching. Without an answer it fetches the PR head and the default branch |

An example setup:

```lua
require("fathom").setup({
  comment_types = {
    note = { key = "n", name = "Note", icon = "📝", hl = "FathomNote" },
    suggestion = { key = "s", name = "Suggestion", icon = "💡", hl = "FathomSuggestion" },
    issue = { key = "i", name = "Issue", icon = "⚠️", hl = "FathomIssue" },
    praise = { key = "p", name = "Praise", icon = "✨", hl = "FathomPraise" },
  },
  keymaps = {
    add_note = "<localleader>cn",
    add_suggestion = "<localleader>cs",
    add_issue = "<localleader>ci",
    add_praise = "<localleader>cp",
    delete_comment = "<localleader>cd",
    edit_comment = "<localleader>ce",
    next_comment = "]n",
    prev_comment = "[n",
    toggle_file_panel = "f",
  },
  codediff = {
    readonly = true,
  },
  focus = {
    enabled = false,
    file = nil, -- nil uses the PR body under :Fathom N
  },
  branch = {
    base = "main",
    pick_base = false,
  },
  export = {
    header = "Review feedback:\nPlease address every comment.",
    clipboard = true,
    on_export = nil,
  },
})
```

## Export format

The export is markdown for an AI chat:

```markdown
I reviewed your code and have the following comments. Please address them.

Comment types: ISSUE (problems to fix), SUGGESTION (improvements), QUESTION (please answer), NOTE (observations)
Lines prefixed with ~ refer to the old (left) side of the diff.

1. **[ISSUE]** `src/components/Button.tsx:23` - Wrapping onClick creates a new function every render
2. **[SUGGESTION]** `src/utils/api.ts:~45` - The old implementation was cleaner
3. **[PRAISE]** `src/hooks/useAuth.ts:12-18` - Clean implementation of the auth flow
```

A `~` before a line number (for example, `:~45`) refers to the old (left) side of the diff. Range comments use `start-end`.

`export.header` replaces the first four lines. A custom header also replaces the comment types and the `~` legend. If the reader needs them, explain them in your header.

## Export targets

Each export (`C` and `:Fathom export`) copies the markdown to the clipboard. It also calls `export.on_export` if you set it. Use `on_export` to send the export to a tmux pane, a file that an agent reads, Avante or a different tool.

```lua
require("fathom").setup({
  export = {
    clipboard = true,
    on_export = function(markdown, comments)
      -- send it to the pane on the right
      vim.fn.system({ "tmux", "send-keys", "-t", "right", markdown, "Enter" })
    end,
  },
})
```

`comments` is the list of comment tables (`file`, `line`, `line_end`, `side`, `type`, `text`). Use it to make your own format.

## Health check

`:checkhealth fathom` checks Neovim, git, codediff.nvim, nui.nvim and the clipboard. It also checks that the codediff functions that fathom.nvim calls exist. Thus, a version mismatch between the two plugins shows in the health check, not as an error on `:Fathom`.

## Tests

The tests use [mini.test](https://github.com/nvim-mini/mini.test). On the first run, `make` clones the dependencies into `deps/`.

```bash
make test        # unit tests (tests/test_*.lua)
make test-e2e    # end-to-end tests: run :Fathom in a child Neovim with codediff.nvim and nui.nvim
make test-all    # both
make test-file FILE=tests/test_store.lua
```

The end-to-end tests compare screenshots with the files in `tests/e2e/screenshots/`. If you change the UI on purpose, delete the screenshot and run the tests again to make a new one.

## License

fathom.nvim uses the Apache License, Version 2.0. See [LICENSE](LICENSE) for details.

Portions copyright 2025 George Guimarães, from [review.nvim](https://github.com/georgeguimaraes/review.nvim). See [NOTICE](NOTICE).
