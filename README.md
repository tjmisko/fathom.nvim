# fathom.nvim

Review work an agent did, quickly, and send specific feedback back: to the agent's prompt, to GitHub as a review, to the clipboard, or as a PR comment or issue. fathom.nvim reviews GitHub pull requests and local changes (the working tree, commits and branches) on top of [codediff.nvim](https://github.com/esmuellert/codediff.nvim).

fathom.nvim started as a fork of [review.nvim](https://github.com/georgeguimaraes/review.nvim) by George Guimarães, and still contains its code; see [NOTICE](NOTICE). It also takes ideas from [octo.nvim](https://github.com/pwntester/octo.nvim). review.nvim was inspired by [tuicr](https://github.com/agavra/tuicr).

![fathom.nvim demo: adding typed comments in a codediff view and exporting them as markdown](assets/demo.gif)

## Two ways in

1. **From inside an agent.** Ctrl+G in Claude Code, Codex or pi opens `$EDITOR` on the prompt. `:Fathom` (a pull request) or `:Fathom open` (the working tree) from that buffer reviews the work, and the finish screen writes the feedback into the prompt.
2. **From the shell.** A one-line shell function opens a pull request straight away:

   ```bash
   review() { nvim "+Fathom $*"; }   # review 18, review owner/repo#18, or review to pick one
   ```

   When `:Fathom` runs from the command line, Neovim quits after the review.

GitHub is never on the path to seeing something: a pull request you opened before draws from its cache at once, and the refresh happens in the background.

## Fix it where you see it

fathom is for reading work you did not write, mostly an agent's. When you see something wrong, fix it right there: the right side of the diff is the real file, so edit it and `:w`. Editing is part of reviewing. Nobody labored over the code, so fixing it on the spot is usually quicker than a comment and another round; leave comments for what the agent or a person should do or learn.

fathom never takes over Vim's own keys. In the diff, `i` inserts and `d` deletes, as in any buffer; review actions are under `<leader>v`. The diff itself is codediff's, and codediff keeps a few single keys there, such as `q` (close the review tab) and `t` (toggle the layout); turn them off in codediff's config if you want Vim's. Single-key shortcuts appear only in fathom's own windows, such as the finish screen.

## Requirements

- Neovim >= 0.10
- git
- [codediff.nvim](https://github.com/esmuellert/codediff.nvim)
- [nui.nvim](https://github.com/MunifTanjim/nui.nvim)
- [gh](https://cli.github.com/), logged in, for pull requests
- Optional: [telescope.nvim](https://github.com/nvim-telescope/telescope.nvim) for the pull request picker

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
    { "<leader>rp", "<cmd>Fathom<cr>", desc = "Review a pull request" },
    { "<leader>rr", "<cmd>Fathom open<cr>", desc = "Review the working tree" },
    { "<leader>rc", "<cmd>Fathom commits<cr>", desc = "Review commits" },
    { "<leader>rb", "<cmd>Fathom branch<cr>", desc = "Review a branch" },
    { "<leader>rn", ":Fathom note<cr>", mode = { "n", "v" }, desc = "Fathom: note here" },
    { "<leader>re", "<cmd>Fathom edit<cr>", desc = "Fathom: edit comment" },
    { "<leader>rd", "<cmd>Fathom delete<cr>", desc = "Fathom: delete comment" },
  },
  opts = {},
}
```

- `<leader>rn` uses `:` and not `<cmd>`, so in visual mode it becomes `:'<,'>Fathom note`, a note on the selected lines.
- `event = "VeryLazy"` loads the plugin shortly after startup, so notes from earlier sessions show when you open a file. With `cmd = { "Fathom" }`, they show only after the first `:Fathom`.

## Pull requests

```vim
:Fathom              " Pick an open pull request (paused reviews first)
:Fathom 18           " Review pull request 18 (also #18 or owner/repo#18)
```

The picker lists the open pull requests with `gh`, in Telescope when it is installed, else with `vim.ui.select`. It shows the list from the last run at once, and fetches every PR head and the new list in the background.

fathom.nvim opens the pull request in the checkout that has its branch. When no checkout has it, it creates a worktree (`pr.worktree_cmd`, else `git worktree add` next to the repository) and keeps it after the review. It refuses a checkout where a Claude Code process is running, unless that process started this Neovim.

- **Opening never waits on GitHub when there is a cache.** The diff draws from the cached snapshot, and one GraphQL query refreshes it in the background. The first open of a pull request waits for `git fetch`, and at most `pr.first_open_wait_ms` (300ms) for `gh` to name its branches; without an answer it fetches only the PR head and the default branch.
- **A review is pinned to the commit it was opened on.** Every comment (a *draft* until it is sent) is anchored to a commit, path, side and lines.
- **Only you change your drafts.** A refresh never touches them. They stay across restarts, so you can pause a review and resume it by opening the pull request again.

The review windows are the two diff panes and the file panel. `:q` or `:wq` in the last review window, `:qa`/`:wqa` anywhere in the review tab, or `<leader>vq` opens the [finish screen](#the-finish-screen). `:q` and `:wq` in other windows (fugitive, help) keep their meaning; `:qa!` quits without the finish screen. Closing a diff pane ends codediff's view; `:Fathom view reset` brings back the panes and the file panel, keeping drafts, marks and edits.

### PR overview

`<leader>vo` (or `:Fathom overview`) opens the pull request over the diff: its title, state, author, `base ← head`, commit, diffstat, checks, review state, open threads and how fresh the cache is, then the description and the conversation (comments, reviews and pushes, oldest first).

| Key | Action |
|-----|--------|
| `]]` / `[[` | Next and previous entry |
| `c` | Write a PR comment. It posts at once and shows as "posting", then settles; a failure keeps the text and `c` reopens it |
| `R` | Refresh from GitHub |
| `gx` | Open the pull request on GitHub |
| `q` | Close |

### Threads in the diff

Drafts and GitHub's review threads show as signs: your draft, someone's open thread, a resolved thread and an outdated one each have their own color. With `ui = { virtual_text = true }` they show under their lines instead, with the other pane padded to stay aligned. Signs also show on ordinary file buffers and in local reviews.

`]n` and `[n` move between drafts and threads, across files. `<leader>vt` opens the thread on the current line in a float under the line (above it near the bottom of the window): the thread's state in the title, the comments, and your draft labelled "draft, sent with the review".

| Key (in the float) | Action |
|-----|--------|
| `r` | Reply. The reply is a draft, sent with the review; on a thread that has your reply draft, `r` edits it |
| `e` | Edit your draft |
| `]n` / `[n` | Move the float to the next or previous thread |
| `q`, `Esc` | Close |

### When the PR head moves

A refresh that finds a new head says so ("#18 moved 2 commits ahead") and names the key that moves the review there. Moving is local: each draft is carried through `git diff old..new` to its new line, and a draft whose lines changed is marked outdated. Not moving submits against the commit you read.

- `<leader>vf` or `:Fathom forward` moves the review forward. The worktree fast-forwards to the new head and the diff reopens there. It is refused while the worktree has uncommitted changes, is not on the review's commit, or a submit is recorded.
- A force-pushed head is announced as rewritten. When the worktree has no commits of its own, plain `:Fathom forward` follows it with `git reset --keep`. `:Fathom forward force` is needed only when the worktree has commits of its own, which the reset takes off its branch.
- Outdated drafts are marked on the finish screen and block GitHub until fixed: `m` picks one and `<leader>vm` (or `:Fathom move`, `:'<,'>Fathom move`) puts it on the cursor line, `b` moves it into the review body, `D` deletes it.

## The finish screen

One box with a pinned header and a scrolling list. The header shows `#18 title`, the repository, commit and branch, the decision, where the review goes, and a send line that says what Enter will do (and becomes the status while sending). The list shows the review body first, then the drafts.

| Key | Action |
|-----|--------|
| `c`, `r`, `a` | Choose the decision: comment, request changes or approve |
| `p` | Send to the agent prompt (shown only when one was detected) |
| `g` | Send to GitHub as a review (pull requests only) |
| `y` | Copy the export to the clipboard |
| `Enter` | Send. Each destination reports a spinner, `✓`, or `✗` with the reason. On success the screen closes and the drafts are archived; on a failure the destinations that succeeded switch off and Enter retries the rest |
| `e` | Edit the review body |
| `j` / `k`, `G` | Move between drafts |
| `space` | Show a draft's code and full text |
| `o` | Open the draft in the diff |
| `m`, `b`, `D` | Pick a draft to move, move it into the body, delete it (into the archive) |
| `I` | Make a GitHub issue from the draft (pull requests only). It links the draft's lines and ends with "From the review of #N" |
| `q` | Pause: keep the drafts, marks and edits |
| `x` | Archive the drafts and end the review. Refused while a submit is interrupted |
| `Esc` | Go back to the review |

Defaults:

| Opened from | Agent prompt | GitHub | Clipboard |
|---|---|---|---|
| An agent's Ctrl+G | on | off | off |
| `review` / `:Fathom 18` | hidden | on | off |
| A local review, from an agent's Ctrl+G | on | hidden | off |
| A local review, otherwise | hidden | hidden | on |

### Sending to the agent's prompt

`:Fathom` remembers the buffer it was called from. The agent prompt destination is offered, and on by default, only when that buffer is an agent's prompt:

| Agent | Detected by |
|---|---|
| Codex | the path `~/.codex/editor/.tmp*.md` |
| pi | the path `*/pi-editor-*/prompt.md`, or `AI_AGENT=pi` / `PI_CODING_AGENT` |
| Claude Code | `AI_AGENT=claude-code*` or `CLAUDECODE=1` |

Environment variables count only when the buffer is a markdown file under a temp directory (`$TMPDIR`, `/tmp`), so an editor an agent started on a source file is never taken for its prompt. The export is written into the prompt, and Neovim exits with status 0 (agents drop the edit on a non-zero exit).

### Submitting to GitHub

A submit sends one pending review with `commitOID` set to the review's commit, then the replies, then submits it with the decision and body: at most three requests. Before sending, every anchor is checked against the pull request's diff locally:

- A line outside the diff becomes a file-level comment that starts with `path:line`. A file outside the diff goes into the review body as `path:line`.
- A draft of a type other than note starts with its label, for example `**[ISSUE]**`.
- When the checkout has commits the pull request does not, the header shows `N unpushed`. The drafts are carried to the PR head and the review goes there; drafts on lines that exist only in the unpushed commits go into the body and are marked in the list. Pushing first makes the note go away.

**A submit happens at most once.** "Submitting" is recorded in the review file before the request. An interrupted submit is checked against GitHub on the next Enter, and only what is missing is sent. While it is interrupted the drafts are frozen, but the body and decision may change (an approve GitHub refused on your own pull request can become a comment). fathom.nvim only creates things on GitHub: a pending review it did not start is reported and left alone, and it never edits or deletes anything already there.

## Local reviews

```vim
:Fathom open                 " The working tree: staged and unstaged changes
:Fathom commits              " Pick commits (<Space> selects a range, <CR> confirms)
:Fathom commits SHA          " One commit (SHA^ against SHA)
:Fathom commits REV1 REV2    " A revision range
:Fathom branch               " Pick a branch (and its base, with branch.pick_base)
:Fathom branch TARGET [BASE] " TARGET, such as origin/feature, against BASE
```

Local reviews run on the same core as pull requests: drafts in a review file, the finish screen (agent prompt when detected, and the clipboard; no GitHub), signs, the thread float, `]n`/`[n`, `m` and `:Fathom move`, `:Fathom restore`. `:q`/`:wq` in the last review window or `<leader>vq` opens the finish screen; closing the tab another way pauses.

The checked-out branch is reviewed from its merge base against the working tree, so uncommitted work counts. Any other branch is reviewed commit to commit, without a checkout. The base is `branch.base`, else `origin/HEAD`, `main` or `master`.

A local review reopened on another commit (the branch moved) carries its drafts there; what cannot be carried is outdated. Notes on an edited and written file follow their lines in working-tree reviews.

## Notes on any file

![fathom.nvim notes demo: leaving notes on files with no diff open, then seeing them in the review and the export](assets/notes.gif)

You do not need a diff to add a comment. `:Fathom note` on a line of a file in the repository opens the comment popup; `:'<,'>Fathom note` takes a selection. Notes show in the buffer while you read, and in the working tree's review (`:Fathom open`) with its other drafts. `:Fathom edit`, `:Fathom delete` and `:Fathom list` work in every buffer. Notes follow your edits: when you write the file, their lines move with the code.

## Keys in the diff

The diff panes are the real files, always editable: fix a line while you read it and `:w`. fathom maps none of Vim's own keys or Neovim's default mappings there; review actions are under `<leader>v`, buffer-local, and gone when the review closes. Single keys are only for fathom's own windows (the finish screen, the overview, the thread float, the comment popup).

| Key | Action |
|-----|--------|
| `<leader>va` | Add a comment on the line, or on the selection in visual mode; `<Tab>` in the popup picks the type |
| `<leader>vF` | Add a comment on the whole file |
| `<leader>ve` / `<leader>vd` | Edit / delete (into the archive) the draft at the cursor |
| `]n` / `[n` | Next and previous draft or thread, across files |
| `<leader>vr` | Mark the file reviewed and go to the next unreviewed file (again to unmark) |
| `]F` / `[F` | Next and previous unreviewed file |
| `]f` / `[f` | Next and previous file, reviewed or not (codediff's keys) |
| `<leader>vb` | Show or hide the file panel |
| `<leader>vl` | List the drafts; pick one to go to it |
| `<leader>vy` | Copy the export to the clipboard and show it; the drafts stay |
| `<leader>vo` | PR overview |
| `<leader>vt` | The thread or draft on this line, in a float |
| `<leader>vf` | Move the PR review to the PR's new head |
| `<leader>vp` | Pull the PR from GitHub (`:Fathom pull`) |
| `<leader>vm` | Put the draft picked with `m` on the finish screen on this line (or the selected lines) |
| `<leader>vq` | Finish the review on the finish screen (as `:q`/`:wq` in the last review window) |
| `<leader>v?` | fathom.nvim help |

`q`, `t` and `g?` in the diff are codediff's: `q` closes the review tab without the finish screen (drafts are kept and the next open resumes them), `t` toggles the layout, `g?` shows its help. Set codediff's `keymaps.view.quit` or `toggle_layout` to `false` to give `q` or `t` back to Vim. Every key is configurable: a key, a list of keys, or `false` (see [Configuration](#configuration)).

The comment popup is a markdown buffer: `:w` keeps the text, `:wq` or `<C-s>` submits it, `q` or `Esc` (normal mode) cancels, `<Tab>`/`<S-Tab>` change the type.

Reviewed marks are for the exact contents of both sides of the diff; if a side changes, the mark no longer applies.

## Commands

| Command | Action |
|---------|--------|
| `:Fathom [N]` | Review pull request N, or pick one |
| `:Fathom open`, `commits`, `branch` | Local reviews (above) |
| `:Fathom close` | Finish the review on the finish screen |
| `:Fathom overview` | PR overview |
| `:Fathom pull` | Pull the open PR review from GitHub in the background, as `R` in the overview; says when it lands or why it failed |
| `:Fathom forward [force]` | Move the PR review to the PR's new head |
| `:Fathom move` | Put the draft picked with `m` on the cursor line (`:'<,'>Fathom move` for a range) |
| `:Fathom restore` | Bring back a deleted draft, or a review archived with `x`, in the review open now |
| `:Fathom view reset` | Bring back the review's diff panes and file panel |
| `:Fathom note`, `edit`, `delete`, `list` | Drafts at the cursor, in any buffer |
| `:Fathom export` | Copy the export to the clipboard and show it |
| `:Fathom preview` | Show the export without copying it |
| `:Fathom clear` | Archive all drafts of the current review |

`nvim -l lua/fathom/cli.lua prefetch 18` fetches a pull request, creates its worktree and fills its cache headlessly, so the next `:Fathom 18` opens without waiting.

## Storage

JSON files with a `version` field, written atomically:

| What | Where |
|---|---|
| Reviews | `~/.local/share/nvim/fathom/<repo>/pr-<n>.json`, `…/local-<key>.json` |
| Archive (sent, `x`, `D`, `:Fathom clear`) | `…/<repo>/archive/` (`:Fathom restore`) |
| Reviewed marks | beside the review: `…/pr-<n>.reviewed.json`, `…/local-<key>.reviewed.json` |
| Pull request cache | `~/.cache/fathom/<repo>/pr-<n>.json`, replaced whole on each refresh |

`<repo>` is owner/name from the upstream or origin remote, or `local/<checkout>-<hash>` without one, so the worktrees of one repository share their reviews. A local review's `<key>` is the branch checked out (`:Fathom open` and notes), `<branch>...<base>` (`:Fathom branch`) or `A..B` (`:Fathom commits`). Comments from versions before the review files are not read, moved or deleted.

## Configuration

To disable a keymap, set it to `false`.

```lua
require("fathom").setup({
  comment_order = { "issue", "suggestion", "question", "note" }, -- popup types; the first is the default
  keymaps = {
    -- review buffers: a key, a list of keys, or false
    add_comment = "<leader>va",       -- n and x
    add_note = false, add_suggestion = false, add_issue = false, add_praise = false, -- one type, n and x
    add_file_comment = "<leader>vF",
    edit_comment = "<leader>ve",
    delete_comment = "<leader>vd",
    list_comments = "<leader>vl",
    export_clipboard = "<leader>vy",
    clear_comments = false,           -- archive all drafts
    toggle_reviewed = "<leader>vr",
    toggle_reviewed_stay = false,     -- also in the file panel
    mark_reviewed_next = false,       -- also in the file panel
    toggle_file_panel = "<leader>vb",
    overview = "<leader>vo",
    thread_open = "<leader>vt",
    forward = "<leader>vf",
    pull = "<leader>vp",
    move_draft = "<leader>vm",        -- n and x
    close = "<leader>vq",
    show_help = "<leader>v?",
    next_comment = "]n",
    prev_comment = "[n",
    next_file = "]F",                 -- also in the file panel
    prev_file = "[F",
    next_hunk = false,
    prev_hunk = false,
    -- the comment popup, fathom's own window
    popup_submit = "<C-s>",
    popup_cancel = "q",
    popup_cycle_type = "<Tab>",
    popup_cycle_type_prev = "<S-Tab>",
  },
  ui = { virtual_text = false },
  pr = {
    repo_dirs = {},          -- where :Fathom owner/repo#18 looks for a checkout of owner/repo
    worktree_cmd = nil,      -- function(branch, base) returning argv that creates a worktree and prints its path last
    first_open_wait_ms = 300,
  },
  branch = { base = nil, pick_base = false },
  focus = { enabled = false, file = nil },
  export = {
    header = "...",          -- the export's first lines (see below)
    clipboard = true,        -- copy the export to the + and * registers
    on_export = nil,         -- function(markdown, drafts), on every <leader>vy and :Fathom export
  },
})
```

### Review focus

With `focus.enabled = true`, `:Fathom N` reads the PR body's `## Review focus` section: `### Core` and `### Peripheral` lists of `` `path` — intent`` bullets (or `focus.file`, a JSON file with `core` and `peripheral` lists of `{ path, intent }`). The file panel lists the Core files first, in order, then the Peripheral files, then the rest, with each file's intent; paths may be globs, and a path ending in `/` matches its directory.

## Export format

The agent prompt, the clipboard and `<leader>vy` take the same markdown:

```markdown
Here is my review of your changes. Work through each comment below.

Types: ISSUE is a problem to fix, SUGGESTION an improvement to make, QUESTION something to answer, NOTE something to know.
A ~ before a line number means the old (left) side of the diff.

1. **[ISSUE]** `src/api.ts:23` - This endpoint does not handle errors
2. **[SUGGESTION]** `src/utils.ts:~10-~14` - The old implementation was cleaner
```

A `~` before a line number is the old (left) side; ranges use `start-end`; a draft with no line is about the whole file. Outdated drafts are marked "(outdated)". `export.header` replaces the first lines.

## Health check

`:checkhealth fathom` checks Neovim, git, codediff.nvim (and the functions fathom.nvim calls in it), nui.nvim and the clipboard.

## Tests

The tests use [mini.test](https://github.com/nvim-mini/mini.test). On the first run, `make` clones the dependencies into `deps/`.

```bash
make test        # unit tests (tests/test_*.lua): core/ on plain data, git and gh with stubbed processes
make test-e2e    # end-to-end tests: :Fathom in a child Neovim with codediff.nvim and nui.nvim
make test-all    # both
make test-file FILE=tests/test_core_review.lua
make test-live   # live GitHub tests (tests/live/), opt-in
make bench       # time :Fathom to the diff on screen; prints, never fails
```

`make test-live` needs `gh auth` and opens pull requests and reviews in the private sandbox repository `tjmisko/fathom-ops`, then closes them and deletes their branches. It catches what stubs cannot: one pending review per pull request, lines outside the diff, aliased mutations failing partway.

The end-to-end tests compare screenshots with the files in `tests/e2e/screenshots/`. If you change the UI on purpose, delete the screenshot and run the tests again.

## License

fathom.nvim uses the Apache License, Version 2.0. See [LICENSE](LICENSE) for details.

Portions copyright 2025 George Guimarães, from [review.nvim](https://github.com/georgeguimaraes/review.nvim). See [NOTICE](NOTICE).
