# fathom.nvim

Read what an agent changed, fast, and send it precise feedback: into the agent's own prompt, to GitHub as a pull request review, to the clipboard, or as a PR comment or issue. fathom.nvim reviews GitHub pull requests and local changes (the working tree, commits, branches) in [codediff.nvim](https://github.com/esmuellert/codediff.nvim)'s side-by-side diff.

fathom.nvim was inspired by [review.nvim](https://github.com/georgeguimaraes/review.nvim) by George Guimarães, and is built on codediff.nvim by Yanuo Ma; see [NOTICE](NOTICE). It also takes ideas from [octo.nvim](https://github.com/pwntester/octo.nvim). review.nvim was inspired by [tuicr](https://github.com/agavra/tuicr).

## Where a review starts

- **In the agent.** Claude Code, Codex and pi open `$EDITOR` on their prompt when you press Ctrl+G. Run `:Fathom` (a pull request) or `:Fathom open` (the working tree) in that buffer; when you finish, the feedback is written into the prompt and Neovim exits so the agent picks it up.
- **In the shell.** Give yourself a `review` command:

  ```bash
  review() { nvim "+Fathom $*"; }   # review, review 18, review owner/repo#18
  ```

  A review started from the command line quits Neovim when it ends.

Seeing the diff never waits on GitHub. A pull request you have opened before draws from its cache at once and refreshes in the background.

## Fix it where you see it

You are reading code nobody labored over: mostly an agent's. When a line is wrong, the quickest fix is usually your own, made right there. The right-hand side of the diff is the real file, so change it and `:w`; that is part of the review, not a detour from it. Save comments for what the agent or a colleague should do or understand.

So fathom leaves Vim alone. In the diff, `i` still inserts, `d` still deletes and `K` still asks the language server; every review action is a key you can change, under `<leader>v` by default. codediff's own single keys that would cover Vim's (`q`, `t`, `gf` and others) are off in a review. Single-key shortcuts appear only in read-only windows fathom owns, such as the overview; the finish screen is text you edit, so its actions are behind `<leader>` too.

## Install

Neovim 0.10 or newer, git, [codediff.nvim](https://github.com/esmuellert/codediff.nvim).

To read pull requests from GitHub, requires [gh](https://cli.github.com/) CLI logged in. A pull request is read from and sent to the server its remote names, so GitHub Enterprise works once `gh auth login --hostname <server>` has run. [telescope.nvim](https://github.com/nvim-telescope/telescope.nvim) is used for the pull request picker when it is installed.

[lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "tjmisko/fathom.nvim",
  dependencies = { "esmuellert/codediff.nvim" },
  -- Loaded soon after startup, so notes left earlier show when you open a file.
  event = "VeryLazy",
  opts = {},
  keys = {
    { "<leader>rp", "<cmd>Fathom<cr>", desc = "Review a pull request" },
    { "<leader>rr", "<cmd>Fathom open<cr>", desc = "Review the working tree" },
    { "<leader>rc", "<cmd>Fathom commits<cr>", desc = "Review commits" },
    { "<leader>rb", "<cmd>Fathom branch<cr>", desc = "Review a branch" },
    -- ":" rather than <cmd>, so Visual mode gives :'<,'>Fathom note.
    { "<leader>rn", ":Fathom note<cr>", mode = { "n", "x" }, desc = "Note on this line or selection" },
    { "<leader>re", "<cmd>Fathom edit<cr>", desc = "Edit the note here" },
    { "<leader>rd", "<cmd>Fathom delete<cr>", desc = "Delete the note here" },
  },
}
```

Loading on `cmd = "Fathom"` works too; notes then show only after the first `:Fathom`.

## Pull requests

`:Fathom` alone lists the open pull requests (in Telescope, or `vim.ui.select`), paused reviews first. The list from last time shows at once while every PR head and a fresh list are fetched in the background. `:Fathom 18`, `:Fathom #18` and `:Fathom owner/repo#18` go straight to one.

The pull request opens in whichever checkout already has its branch. A branch of the same name is not enough: it must pull from the pull request's branch, or have the pull request's commits. If no checkout has it, fathom makes a worktree (with `pr.worktree_cmd`, or `git worktree add` beside the repository) and keeps it afterwards. A pull request from a fork, or one whose branch name you already use for something else, is reviewed on a branch of its own, `pr-18`. A checkout where a Claude Code process is running is refused, unless that process is the one that started this Neovim.

If the pull request is already merged, fathom says so and asks what to compare it against: the commit where it began, for the whole pull request, or one of its own commits, to see only what came after it.

Three promises hold everywhere:

- **Opening never waits on GitHub when there is a cache.** The diff draws from the cached snapshot and one GraphQL query refreshes it in the background. Only a pull request never opened before waits, for `git fetch` and at most `pr.first_open_wait_ms` (300ms) for gh to name its branches; past that, fathom fetches the PR head and the default branch alone.
- **A review is pinned to the commit it was opened on.** Each comment is a *draft* until it is sent, anchored to a commit, path, side and lines.
- **Your drafts are yours.** Nothing from GitHub overwrites them. They persist across restarts, so closing a review pauses it and opening the pull request again resumes it.

The review is the tab with the two diff panes and the file panel. `:q` or `:wq` in its last window, `:qa` or `:wqa` anywhere in the tab, and `<leader>vq` all lead to the [finish screen](#the-finish-screen). `ZZ` in the last window does too. As in Vim, `:wq` saves the file in its window and `:wqa` every file; the finish screen does not open while a file has unsaved changes. Elsewhere, in a fugitive or help window, `:q` and `:wq` mean what they always do, and `:qa!` and `ZQ` still quit outright. Closed a diff pane by accident? `:Fathom view reset` brings the panes and panel back; drafts, marks and edits are untouched.

### The overview

`<leader>vo` (`:Fathom overview`) lays the pull request over the diff. The pinned header has the title and state, author, `base ← head`, commit, diffstat, checks, review state, open threads, and how old the cached copy is. Below it: the description, then every comment, review and push, oldest first.

| Key | Does |
|-----|------|
| `]]` / `[[` | Next / previous entry |
| `c` | Write a PR comment. It posts immediately, shows as "posting" until GitHub answers, and on failure keeps your text for `c` to reopen, also after the review closed or Neovim quit |
| `R` | Pull from GitHub again |
| `gx` | Open the pull request in the browser |
| `q` | Close |

### Threads in the diff

Signs in the sign column mark your drafts and GitHub's review threads, one color each for a draft, an open thread, a resolved thread and an outdated one. They also show in local reviews and on ordinary file buffers. Set `ui.virtual_text = true` to see the text under each line instead, with the other pane padded to keep the two aligned.

The new side is the real file, so you can fix a line while you read. A comment still belongs to the commit under review: after an edit it goes on that commit's line for the code the cursor is on, and the signs stay on their code. A line that exists only in your edit has no line there, so fathom refuses the comment and says why; comment on a line of the commit, or on the file (`<leader>vF`). When the pull request has moved past the commit you read, its threads are drawn on the matching lines of your version.

`]n` and `[n` go to the next and previous draft or thread, crossing into other files. `<leader>vt` opens the thread under the cursor in a float below the line (above it near the bottom of the window), its state in the title and your draft marked "draft, sent with the review".

| Key, in the float | Does |
|-----|------|
| `r` | Reply, as a draft sent with the review. If you already have a reply draft on the thread, `r` opens it instead |
| `e` | Edit your draft |
| `]n` / `[n` | Move the float to the next / previous thread |
| `q`, `Esc` | Close |

### When the pull request moves on

A pull that sees a new head says so ("#18 moved 2 commits ahead") and names the key that follows it. Following is local: each draft travels through `git diff old..new` to its new line, and a draft whose lines changed becomes *outdated*. If you do not follow, the review is still sent against the commit you read.

- `<leader>vf` (`:Fathom forward`) follows. The worktree fast-forwards and the diff reopens at the new head. It refuses while the worktree has unsaved or uncommitted changes, is on another branch or commit than the review's, has a file git ignores or does not track where the new head has one, or while a submit is recorded.
- A force-pushed head is announced as rewritten. If the worktree has no commits of its own, plain `:Fathom forward` follows it with `git reset --keep`; if it has, `:Fathom forward force` is needed, and those commits leave its branch. Either way the branch must be known to be the pull request's; fathom does not move any other.
- Outdated drafts are flagged on the finish screen and hold back GitHub until dealt with: `<leader>m` picks one and `<leader>vm` (`:Fathom move`, `:'<,'>Fathom move`) drops it on the cursor's lines, `<leader>b` moves it into the review body, `dd` on its heading deletes it.

## The finish screen

A box with a pinned header over a text buffer. The header shows `#18 title`, the repository, commit and branch, the decision, where the review will go, and a line saying what sending will do, which turns into progress while it runs.

Below it is the review itself, as text you edit with Vim's own keys. The review body comes first and may stay empty. Each comment follows under a heading (`issue  a.lua:4`) with the code it is about. Edits are saved as you make them.

- Change a comment's text in place: `i`, `cip`, `u`, whatever you like.
- `dd` on a heading deletes the comment, to the archive; `u` brings it back. Headings cannot be edited otherwise.
- `za` folds a comment, `zM` and `zR` all of them.
- `:w` saves, `:q` and `:wq` go back to the diff. Neither sends anything.

The screen's own actions are behind `<leader>`, and `<leader>?` lists them:

| Key | Does |
|-----|------|
| `<leader>c` `<leader>r` `<leader>a` | Decide: comment, request changes, approve |
| `<leader>p` | Send to the agent's prompt on or off (offered only when there is one) |
| `<leader>g` | Send to GitHub on or off (pull requests only) |
| `<leader>y` | Copy to the clipboard on or off |
| `<leader>Enter` | Send. Each destination shows a spinner, then `✓` or `✗` with the reason. All good: the screen closes and the drafts go to the archive. Something failed: what worked switches off, and `<leader>Enter` tries the rest again |
| `<leader>o` | Jump to the comment under the cursor in the diff |
| `<leader>m` `<leader>b` | Pick that comment to move; move it into the body |
| `<leader>i` | Open a GitHub issue from it (pull requests only), linking its lines and ending "From the review of #N" |
| `<leader>q` | Pause: drafts, marks and edits stay |
| `<leader>x` | Archive the drafts and end the review; refused while a submit is unfinished |

GitHub takes an empty approval, but a comment or a request for changes needs a body or at least one comment.

Where a review goes unless you change it:

| Started from | Agent prompt | GitHub | Clipboard |
|---|---|---|---|
| An agent's Ctrl+G, pull request | on | off | off |
| `review` or `:Fathom 18` | not offered | on | off |
| An agent's Ctrl+G, local review | on | not offered | off |
| Any other local review | not offered | not offered | on |

### Into the agent's prompt

`:Fathom` notes which buffer it was run from. Only when that buffer is an agent's prompt is "agent prompt" offered, and then it is on:

| Agent | Recognised by |
|---|---|
| Codex | its path, `~/.codex/editor/.tmp*.md` |
| pi | its path, `*/pi-editor-*/prompt.md`, or `AI_AGENT=pi` / `PI_CODING_AGENT` |
| Claude Code | `AI_AGENT=claude-code*` or `CLAUDECODE=1` |

The environment variables count only for a markdown buffer under a temp directory (`$TMPDIR`, `/tmp`), so a source file an agent opened in your editor is never mistaken for its prompt. The export is written into the prompt and Neovim exits with status 0; agents throw the edit away on any other status.

### Onto GitHub

A submit is at most three requests: one pending review on the review's commit carrying the new threads, the replies, and the submission with your decision and body. Every anchor is checked against the pull request's diff first, locally:

- A line outside the diff becomes a file-level comment beginning `path:line`; a file outside the diff goes into the body as `path:line`.
- Drafts other than notes start with their type, e.g. `**[ISSUE]**`.
- When your checkout has commits the pull request lacks, the header says `N unpushed`. The drafts are carried to the PR head and sent there; any on lines that exist only in your unpushed commits go into the body, and the list marks them. Push first and the note disappears.

**A submit happens at most once.** "Submitting" is written to the review file before the first request. If a submit is interrupted, the next `<leader>Enter` asks GitHub what arrived and sends only the rest, to the commit and lines it began with; meanwhile the drafts are frozen, though the body and decision can still change (say, from approve to comment after GitHub refuses an approval of your own pull request). fathom only creates on GitHub: a pending review it did not start is reported and left for you, and nothing already there is edited or deleted. If you submit fathom's pending review in the browser yourself, the finish screen says what it lacks and keeps the drafts for you to copy or archive.

## Local reviews

```vim
:Fathom open                 " the working tree: staged and unstaged changes
:Fathom commits              " pick commits; <Space> marks a range, <CR> opens it
:Fathom commits SHA          " one commit, SHA^ against SHA
:Fathom commits OLD NEW      " a range of revisions
:Fathom branch               " pick a branch (and its base, with branch.pick_base)
:Fathom branch TARGET [BASE] " TARGET, e.g. origin/feature, against BASE
```

A local review works like a pull request review on the same machinery: drafts in a review file, the finish screen (agent prompt when there is one, the clipboard, never GitHub), signs, the thread float, `]n`/`[n`, `<leader>m` with `:Fathom move`, and `:Fathom restore`. `:q`/`:wq` in the last review window or `<leader>vq` opens the finish screen; closing the tab any other way pauses.

A branch you have checked out is compared from where it left its base to the working tree, uncommitted edits included. Any other branch is compared commit to commit, without touching your checkout. The base is `branch.base`, else `origin/HEAD`, `main` or `master`.

Reopen a local review after its branch moved and the drafts are carried to the new commit; any that cannot be carried come back outdated. In a working-tree review, drafts on a file you edit and write move with their lines, in the diff and outside it.

## Notes on any file

No diff needed. `:Fathom note` on a line of any file in the repository opens the comment float; `:'<,'>Fathom note` takes the selected lines. The note shows on the buffer as you read, and in the working tree's review (`:Fathom open`) beside its other drafts. `:Fathom edit`, `:Fathom delete` and `:Fathom list` work in any buffer, and a note keeps to its line when you edit and write the file. A line you have not written yet cannot take a note: `:w` first.

## Keys

The diff panes hold the real files and stay editable. fathom maps none of Vim's commands or Neovim's default mappings in them: its keys are buffer-local, under `<leader>v` plus `]n`/`[n` and `]F`/`[F`, and go away when the review closes.

| Key | Does |
|-----|------|
| `<leader>va` | Comment on the line, or the selection in Visual mode; `<Tab>` in the float picks the type |
| `<leader>vF` | Comment on the whole file |
| `<leader>ve` / `<leader>vd` | Edit / delete (to the archive) the draft here |
| `<leader>vl` | List the drafts and jump to one |
| `]n` / `[n` | Next / previous draft or thread, across files |
| `<leader>vr` | Mark the file reviewed and open the next unreviewed one; on a marked file, unmark it |
| `]F` / `[F` | Next / previous unreviewed file |
| `<leader>vb` | Show or hide the file panel |
| `<leader>vy` | Copy the export to the clipboard and show it; the drafts stay |
| `<leader>vo` | The pull request overview |
| `<leader>vt` | The thread or draft on this line, in a float |
| `<leader>vf` | Follow the pull request to its new head |
| `<leader>vp` | Pull from GitHub (`:Fathom pull`) |
| `<leader>vm` | Put the draft picked with `<leader>m` on the finish screen here (or on the selection) |
| `<leader>vq` | Finish: the finish screen, as `:q`/`:wq` in the last review window |
| `<leader>v?` | List these keys |

Off until you give them keys: one per comment type (`add_note`, `add_suggestion`, `add_issue`, `add_praise`), archiving every draft (`clear_comments`), marking that stays on the file (`toggle_reviewed_stay`) or never unmarks (`mark_reviewed_next`), and hunk jumps (`next_hunk`, `prev_hunk`).

codediff's own view keys work too, such as `]c`/`[c` between hunks and `<leader>b` for the file panel, except the ones that are Vim's or Neovim's own: `q`, `t`, `gf`, `]f`, `[f`, `-`, `gc`, `gm` and `g?` do in a review what they do anywhere else. To have one of those actions in a review, give it another key in codediff's config, say `keymaps.view.toggle_layout = "<leader>i"` or `next_file = "<leader>j"` (every file, marked or not). In the file panel codediff's list keys (`<CR>` opens a file, `i` switches between list and tree) stay. Diffs you open with `:CodeDiff` yourself keep all of codediff's keys.

Closing the review tab some other way, with `:tabclose` for example, skips the finish screen: the drafts stay, and the next open resumes them.

The comment float is a markdown buffer: `:w` saves the comment and leaves the float open, `<C-s>` or `:wq` saves and closes it, and `<Tab>`/`<S-Tab>` step through the types. `q` or `Esc` in Normal mode and `:q!` close it without saving. Text you had not saved is kept until Neovim quits: it is back the next time you comment on the same lines, and `u` takes it out again. If the comment cannot be saved, the float stays open with your text and says why.

A reviewed mark holds for the exact contents of both sides of the diff. Change either side and the mark lapses.

## Commands

| Command | Does |
|---------|------|
| `:Fathom [N]` | Review pull request N, or choose one |
| `:Fathom open`, `commits`, `branch` | The local reviews above |
| `:Fathom close` | The finish screen |
| `:Fathom overview` | The pull request overview |
| `:Fathom pull` | Pull the pull request from GitHub in the background, like `R` in the overview, and say when it lands or why it failed |
| `:Fathom forward [force]` | Follow the pull request to its new head |
| `:Fathom move` | Put the draft picked with `<leader>m` on the cursor's line (`:'<,'>Fathom move` for lines) |
| `:Fathom restore` | Bring back a deleted draft, or a review archived with `<leader>x`, into the review open now |
| `:Fathom view reset` | Bring back the review's diff panes and file panel |
| `:Fathom note`, `edit`, `delete`, `list` | Drafts at the cursor, in any buffer |
| `:Fathom export` | Copy the export to the clipboard and show it |
| `:Fathom preview` | Show the export without copying it |
| `:Fathom clear` | Archive every draft of the current review |

Headless, `nvim -l lua/fathom/cli.lua prefetch 18` fetches pull request 18, makes its worktree and fills its cache, so the next `:Fathom 18` has nothing to wait for.

## Where things are kept

Plain JSON, each file with a `version` field, written atomically (a temp file, then a rename):

| What | Where |
|---|---|
| A review | `~/.local/share/nvim/fathom/<repo>/pr-<n>.json` or `…/local-<key>.json` |
| Its reviewed marks | beside it: `…/pr-<n>.reviewed.json`, `…/local-<key>.reviewed.json` |
| The archive (sent, `<leader>x`, `dd`, `:Fathom clear`) | `…/<repo>/archive/`, for `:Fathom restore` |
| A pull request's cache | `~/.cache/fathom/<repo>/pr-<n>.json`, replaced whole by each pull |

`<repo>` is owner/name from the upstream or origin remote; without a remote, `local/<checkout>-<hash>`, so the worktrees of one repository share their reviews. A local review's `<key>` is the checked-out branch (`:Fathom open`, notes), `<branch>...<base>` (`:Fathom branch`) or `A..B` (`:Fathom commits`). Comments saved by fathom before review files existed are not read, moved or deleted.

Two Neovims can have the same review open: a save joins what the other one saved, and only one of them can submit it. When both rewrite one comment, the text saved last stays and the other goes to the archive.

## Options

Pass any of these to `setup()` (or lazy.nvim's `opts`); everything has a default.

| Option | Default | Meaning |
|---|---|---|
| `keymaps.<action>` | see [Keys](#keys) | A key, a list of keys, or `false` for none. Actions: `add_comment`, `add_file_comment`, `edit_comment`, `delete_comment`, `list_comments`, `export_clipboard`, `toggle_reviewed`, `toggle_file_panel`, `overview`, `thread_open`, `forward`, `pull`, `move_draft`, `close`, `show_help`, `next_comment`, `prev_comment`, `next_file`, `prev_file`, and the ones off by default above |
| `keymaps.popup_submit`, `popup_cancel`, `popup_cycle_type`, `popup_cycle_type_prev` | `<C-s>`, `q`, `<Tab>`, `<S-Tab>` | The comment float's keys |
| `comment_order` | `{ "issue", "suggestion", "question", "note" }` | The float's types in `<Tab>` order; the first is the default |
| `ui.virtual_text` | `false` | Threads and drafts as text under their lines instead of signs |
| `pr.repo_dirs` | `{}` | Directories searched for a checkout of owner/repo by `:Fathom owner/repo#18` |
| `pr.worktree_cmd` | `nil` | `function(branch, base)` returning a command that makes a worktree with `branch` started at the revision `base` and prints its path last; `nil` runs `git worktree add` |
| `pr.first_open_wait_ms` | `300` | How long a first open waits for gh to name the branches |
| `branch.base` | `nil` | `:Fathom branch`'s base; `nil` tries `origin/HEAD`, `main`, `master` |
| `branch.pick_base` | `false` | Ask for the base in a second picker |
| `focus.enabled`, `focus.file` | `false`, `nil` | Order the file panel by the review focus (below) |
| `export.header` | four lines (see [Export](#export)) | What every export starts with |
| `export.clipboard` | `true` | Copy exports to the `+` and `*` registers |
| `export.on_export` | `nil` | `function(markdown, drafts)`, called on every `<leader>vy` and `:Fathom export` |

For example, to turn off the overview key and give mark-and-stay a key of its own:

```lua
require("fathom").setup({
  keymaps = { overview = false, toggle_reviewed_stay = "<leader>vs" },
  ui = { virtual_text = true },
})
```

### Review focus

With `focus.enabled = true`, `:Fathom 18` reads a `## Review focus` section from the pull request's body: `### Core` and `### Peripheral` lists of `` `path` — intent `` bullets (or, from `focus.file`, a JSON file with `core` and `peripheral` lists of `{ path, intent }`). The panel lists Core files first, in that order, then Peripheral, then everything else, each with its intent. Paths may be globs; a path ending in `/` stands for its directory.

## Export

The agent's prompt, the clipboard and `<leader>vy` all get the same markdown:

```markdown
Here is my review of your changes. Work through each comment below.

Types: ISSUE is a problem to fix, SUGGESTION an improvement to make, QUESTION something to answer, NOTE something to know.
A ~ before a line number means the old (left) side of the diff.

1. **[ISSUE]** `lua/queue.lua:42` - pop() on an empty queue returns nil silently
2. **[SUGGESTION]** `lua/queue.lua:~8-~12` - the removed loop read better than the recursion
3. **[NOTE]** `docs/queue.md` - the docs still describe the old order
```

`~` marks the old (left) side, `start-end` a range, and no line at all the whole file. Outdated drafts carry "(outdated)". `export.header` replaces the first four lines.

## Health

`:checkhealth fathom` looks at Neovim, git, codediff.nvim with each part of its API fathom relies on, and where exports go.

## Developing

Tests run on [mini.test](https://github.com/nvim-mini/mini.test); the first `make` clones it and codediff.nvim into `deps/`.

```bash
make test        # unit tests, tests/test_*.lua: core/ on plain data, git and gh with stubbed processes
make test-e2e    # end to end, tests/e2e/: :Fathom in a child Neovim with the real codediff.nvim
make test-all    # unit and end to end
make test-file FILE=tests/test_core_review.lua
make test-live   # opt-in, tests/live/: against GitHub
make bench       # times :Fathom until the diff is on screen; reports, never fails
```

`make test-live` needs `gh auth` and works only in the private sandbox repository `tjmisko/fathom-ops`, where it opens pull requests and reviews, then closes them and deletes their branches. It covers what stubs cannot: one pending review per pull request, lines outside the diff, aliased mutations failing halfway.

Some end-to-end tests compare the screen with references in `tests/e2e/screenshots/`. After a deliberate UI change, delete the affected reference and run the tests again to write a new one.

## License

fathom.nvim uses the Apache License, Version 2.0. See [LICENSE](LICENSE) for details.

Inspired by [review.nvim](https://github.com/georgeguimaraes/review.nvim) by George Guimarães and built on [codediff.nvim](https://github.com/esmuellert/codediff.nvim). See [NOTICE](NOTICE).
