# fathom.nvim: the new core

Status: draft for review, 2026-12-10. The prototypes for the screens are in
`proto/` (`proto/run finish`, `proto/run pr`).

## What it is for

Reviewing work an agent did, quickly, and sending specific feedback back:
to the agent's prompt, to GitHub as a review, to the clipboard, or as a PR
comment or issue. Two ways in:

1. **From inside an agent.** Ctrl+G in Claude Code, Codex or pi opens
   `$EDITOR` on the prompt; `:Fathom` from that buffer reviews the work and
   writes the feedback into the prompt.
2. **From the shell.** `review [PR]` runs `nvim "+Fathom [PR]"`.

Speed is the priority. GitHub is never on the path to seeing something.

## Rules

These hold everywhere; tests check them.

1. **Opening never waits on GitHub when there is a cache.** The first open of
   a PR never seen before waits on `git fetch`, and at most about 300ms for
   gh to name its branches.
2. **Only you change your drafts.** A pull never touches them.
3. **fathom only creates things on GitHub.** It never edits or deletes
   anything already there (v1).
4. **A review is pinned to the commit it was opened on.** Every draft is
   anchored to (commit, path, side, lines).
5. **A submit happens at most once.** "Submitting" is recorded before the
   request; an interrupted submit is checked against GitHub before it is
   sent again.

## Model

Local state is the source of truth. GitHub is read into a cache and written
to only at submit, and for PR comments and issues, which post at once.

```
Review       one per PR (or per local diff)
  repo, pr number, commit (pinned), base, head branch
  body, decision (comment | changes | approve)
  drafts[]
  submission: nil | { state = submitting | done, review_id, commit, at }

Draft
  id (stable), type (note | suggestion | issue | praise | question)
  anchor: { commit, path, side, line, line_end } | { commit, path } (file)
  reply_to: thread id, for replies to existing GitHub threads
  body, created, updated
  outdated: true when moving the review forward could not carry it

Cache        one per PR, replaced whole on each pull
  fetched_at, head_oid, title, body, state, author, base, head
  checks, reviews, threads[] (path, line, side, resolved, outdated,
  comments[]), timeline[] (comments, reviews, pushes), files[]
```

### Storage

`<repo>` is `owner/name` percent-encoded. For a PR on a server other than
github.com it is `host:owner/name`, and every gh request names that host; an
ssh alias is looked up with `ssh -G`.

JSON, a `version` field in every file, written atomically (temp file, then
rename). A file that exists but cannot be read is an error, never "no review",
and is not overwritten; only the cache replaces a corrupt one.

A branch in a file name has everything but letters, digits, `-`, `_` and `.`
percent-encoded; one longer than 200 bytes is cut and ends in `~` and a hash.

Several Neovims may have one review open. A save holds a lock file
(`<file>.lock`, for one read and write) and reads the file again first. When
it changed since this Neovim last read or wrote it, the two are merged by
draft id (`core/merge.lua`):

- What only one side changed is kept: drafts added there join, drafts deleted
  there go, the body and decision are ours if we changed them, else the
  file's. Two new drafts with one id both stay; ours gets a new id.
- A draft edited on one side and deleted on the other stays. When both
  rewrote its text ours stays and the other goes to the archive.
- A draft made on a commit (or, on the old side, a base) the other side moved
  the review past comes out outdated.
- A submit recorded by another Neovim wins (rule 5): drafts are frozen, and a
  second submit cannot begin. One cannot begin over a merge that changed the
  review either: the merge is saved, and you look before sending again.
- A review archived elsewhere is not brought back by a stale copy. Archiving
  a stale copy takes the drafts it did not know of along.

The file's `revision` counts its saves and its `uid` tells it from a later
review of the same PR or branch. A lock left by a Neovim that is gone is taken
over; waiting for a lock ends after a second with an error, nothing written.

| What | Where |
|---|---|
| Reviews | `~/.local/share/nvim/fathom/<repo>/pr-<n>.json`, `…/local-<branch>.json` |
| Archived (`<leader>x` on the finish screen; `dd` there, `<leader>vd` or `:Fathom delete` for one draft) | `…/<repo>/archive/` (`:Fathom restore`) |
| PR comments not posted yet | beside the review: `…/pr-<n>.comments.json` |
| Reviewed-file marks | beside the review: `…/pr-<n>.reviewed.json`, `…/local-<branch>.reviewed.json` |
| Cache | `~/.cache/fathom/<repo>/pr-<n>.json` |
| Worktrees | wherever `pr.worktree_cmd` puts them; kept after a review |

## Reading from GitHub: pull

- **One GraphQL query** fills the cache: PR fields, files, review threads
  with comments, your pending review if any, and issue comments. Measured at
  cost 1. Separate paginated queries only when a connection has more than 100.
- **When:** on open, in the background, after drawing from the cache;
  `R` in the overview; `:Fathom pull` (`<leader>vp`), which says when the
  pull lands or why it failed.
- **Picker:** opening it runs one fetch of every PR head
  (`+refs/pull/*/head:refs/fathom/origin/pr/*`) and one list query, both in
  the background. PR heads are kept outside `refs/remotes`, where a
  `git fetch --prune` would delete them and a branch of the remote could have
  the same name.
- **First open, no cache:** wait up to about 300ms for gh to name the base
  and head branches. If it has not answered, fetch only the PR head
  (`refs/pull/<n>/head`) and the remote's default branch, never every branch;
  if gh later names a different base, fetch it and reopen against it. A
  reopen you did not ask for waits until the review's tab is current, in
  Normal mode, with no float open and no key typed for a second; old-side
  drafts are carried to the new base.
- **A base branch that is gone** (a stacked PR's, after the one below merged):
  the rest is fetched, and the commit GitHub says the branch was last at
  (`refs/fathom/<remote>/base/<n>`) stands in for it.
- **`fathom prefetch <pr>`** (headless, `nvim -l`): fetch, worktree, cache.
  For agent hooks later; not wired to any hook in v1.

### The checkout of a PR

A review shows the PR's code, never that of a branch which only shares its
name. A checkout is used when its branch is the PR's by one of:

- its settings name the PR: fathom's mark (`branch.pr-<n>.fathom-pr`), or
  `refs/pull/<n>/head`, which `gh pr checkout` sets;
- it pulls from the PR's head branch, in the repository that branch is in,
  and has commits past the base;
- its commits are the PR's (not for a fork's PR, unless on `pr-<n>`).

Otherwise fathom makes a worktree: on the head branch when it is this
repository's and the name is free, else on `pr-<n>`. When GitHub has not said
whose the head branch is (an old cache, offline), only the commits count. A
`pr-<n>` that is not the PR's is refused. `:Fathom forward` asks the same
question before it moves a branch.

### Merged PRs

A review compares against a commit, read when it opens (`pr_base.lua`), not
against the base branch. So a merge during a review does not empty its diff.

The base branch already has a merged PR's commits, so their merge base is the
PR's own head. fathom reads the base from before the merge commit, or else
from the base GitHub names. A picker then says the PR is merged and lists
that commit ("whole PR") and the PR's own commits. Picking one of those shows
only what came after it. GitHub still compares the whole PR, so on submit
old-side drafts are carried to its old side, or go into the review body.
Old-side GitHub threads show on their file. Opening the review again against
another commit carries its old-side drafts there.

### The PR head moves

A pull that finds a new head says so ("#18 moved 2 commits ahead") and offers
to move the review forward. Moving is local: `git diff old..new` carries each
draft to its new line; a draft whose lines changed is marked outdated and
must be fixed or dropped before submit. Not moving submits against the
commit you read.

- `:Fathom forward` (`<leader>vf`, named in the notice) moves it. Old-side
  drafts are carried through the diff between the two merge bases when the
  base moved. The worktree fast-forwards to the new head and the diff
  reopens there.
- It is refused while the worktree has uncommitted changes (moving would
  carry them onto a commit they were not made on; the message says so and
  asks to commit or stash them) or unsaved buffers, is not on the review's
  branch and commit, has an ignored file the new head would replace, or a
  submit is recorded.
- A head that no longer contains the review's commit (force-pushed) is
  announced as rewritten. When the worktree has no commits of its own (its
  HEAD is a PR head the review saw), plain `:Fathom forward` follows it with
  `git reset --keep`, which is safe then. `:Fathom forward force` is needed
  only when the worktree has commits of its own, which the reset takes off
  its branch. The notice and the refusal name the command that applies.

## Writing to GitHub

### Submit (from the finish screen)

0. If the review's commit is not on GitHub (the worktree has commits the PR
   head does not), carry every draft from that commit to the PR head with the
   anchor-carrying code (diff review commit..PR head) and submit against the
   PR head. Drafts on lines that exist only in the unpushed commits go into
   the review body as `path:line`. The finish screen says so before you send:
   the header shows `N unpushed`, the send line names the commit and how many
   drafts move to the body, and those drafts are marked in the list. It never
   blocks; pushing first makes the note go away.
1. Check every anchor against the PR's diff at the review's commit, locally.
   A line outside the diff becomes a file-level comment
   (`subjectType: FILE`); a file outside the diff goes into the review body as
   `path:line`.
2. Record `submission = submitting`.
3. `addPullRequestReview` with `commitOID`, no event, and the new threads.
4. `addPullRequestReviewThreadReply` with the review id, for each reply.
5. `submitPullRequestReview` with the decision and body.
6. Record `submission = done`, archive the drafts.

Steps 3 to 5 are at most three requests. Aliased mutations are not
transactional: each alias maps back to one draft, so a partial failure
retries only what failed. If an interrupted submit is found on the next
open, fathom looks for your review on that commit before sending again.

How it is done (step 4):

- Every send starts with one check query: the PR's id, your pending review
  if any, the root comment of each thread, and the recorded review when
  there is one. Line threads go with `addPullRequestReview`; file-level
  threads (`DraftPullRequestReviewThread` has no `subjectType`) and replies
  go in one aliased request; then the submit. The body is sent only by the
  submit.
- GitHub keeps one pending review per user per PR. One that fathom did not
  start is reported in the status line and left alone (rule 3): submit or
  discard it on GitHub, then retry. fathom's own is the recorded review id,
  or, after a submit interrupted between sending the create and recording
  the id, your pending review on the commit being submitted, if it has no
  body and every comment in it is one of the drafts. Sending the create is
  recorded (`create_sent`) and saved just before it goes; without that mark
  no unrecorded pending review is fathom's, so a retry after a failed check
  or a reported foreign review never takes one over.
- Resuming compares fathom's pending review with the drafts (by path, text
  and line, then by path and text; a reply by its thread) and sends only what is missing. A
  recorded review that GitHub shows as submitted is marked done. If it lacks
  a draft, the decision or the body (it was submitted in the browser), the
  submit fails naming what it lacks, and the drafts stay, frozen, to copy or
  archive: a submitted review takes no more comments.
- A review is created only on proof that there is none. Any error in the
  check stops the submit, except NOT_FOUND for the recorded review, which
  means you discarded it. After a create whose answer was lost, your
  submitted reviews on the commit are read as well as the pending one.
- An answer is a refusal only with a known definite error type (NOT_FOUND,
  FORBIDDEN, UNPROCESSABLE, INSUFFICIENT_SCOPES, or an invalid variable).
  Anything else, a gh that does not answer in 30 seconds included, is an
  unknown outcome. When GitHub refuses the create over a line, the review is
  created without threads and they are added one by one, so the refused draft
  is named.
- One submit runs per PR in a Neovim; a second is refused and changes nothing.
- While a submit is recorded as interrupted the drafts stay frozen, but the
  body and decision may change: only the last request sends them, so an
  approve GitHub refused (your own PR) can become a comment.
- A line outside the diff becomes a FILE thread whose text starts with
  `path:line`; a draft of a type other than note starts with its label,
  e.g. `**[ISSUE]**`.
- The submission record holds the placed plan: commit, threads, files,
  replies and the entries added to the body. A resumed submit sends that plan,
  with the body and decision of now, whatever was committed or pushed since. A
  record without a plan (earlier versions) is placed again for the commit it
  names.

### PR comments and issues

Post at once. They show in the conversation immediately with "posting", then
settle; a failure keeps the text, and `c` reopens it. When the answer was
lost, posting the same text again first looks for it among the newest ones.

- A PR comment is kept in `pr-<n>.comments.json` beside the review from
  before the request until GitHub has it, so one that failed, or was still
  being posted when Neovim quit, is there on the next open. A failure starts
  a pull; a comment of yours with the same text in it counts as posted, so a
  request that timed out after GitHub took it is not sent twice.
- A PR comment that posts is also written into the cached snapshot's
  timeline, so it shows after the review is closed and before the next pull.
  A pull replaces the snapshot whole, as always.
- An issue made from a draft (`<leader>i` on the finish screen) links its lines at
  the review's commit. When that commit is not on GitHub (unpushed), the link
  points at the PR head instead: the draft's line carried there, or the file
  when the line cannot be carried (the PR when the file is not there). The
  body ends with "From the review of #N", linking the PR.

## Sending to the agent

`:Fathom` remembers the buffer it was called from. "Agent prompt" is offered,
and on by default, only when that buffer is detected as an agent's prompt;
otherwise it is hidden. The export is written into it, and Neovim exits with
status 0 (agents drop the edit on a non-zero exit).

| Agent | Detected by |
|---|---|
| Codex | the path `~/.codex/editor/.tmp*.md` |
| pi | the path `*/pi-editor-*/prompt.md`, or `AI_AGENT=pi` / `PI_CODING_AGENT` |
| Claude Code | `AI_AGENT=claude-code_*` or `CLAUDECODE=1` |

Environment variables count only when the buffer is a markdown file under a
temp directory (`$TMPDIR`, `/tmp`), so an editor an agent started on a source
file is never mistaken for its prompt.

Agents strip trailing whitespace; the export must not depend on it.

## Screens

### Finish screen (`:wq` in the review)

One box of two windows: a pinned header and the review as editable text.
(`proto/finish.lua` is the earlier version, with single keys over a
read-only list.)

- Header: `#18 title`; `repo  a1b2c3d ← branch`; the decisions, "Comment (<leader>c)",
  the chosen one filled, and the destinations (agent prompt, GitHub,
  clipboard; toggles), on one row where they fit; the send line, which says
  what sending will do and becomes the status while sending.
- List (`ui/finish_list.lua`): a normal buffer, so Vim's keys keep their
  meaning and every action is behind `<leader>`. The review body first, then
  each draft's text under a heading line that starts with its concealed id.
  The code and the flags are virtual text. Each change is read back into the
  review: `dd` on a heading deletes the draft, undo brings it back, and an
  edit that damages a heading is reverted.
- `<leader>Enter` sends, so a stray Enter cannot. Each destination reports in
  the header: spinner, `✓`, or `✗` with the reason. On success it closes; on
  failure it stays, the destinations that succeeded switch off, and
  `<leader>Enter` retries the rest.
- `<leader>q` pauses (drafts kept), `<leader>x` archives the drafts. Both only
  here. `<leader>x` is refused while a submit is recorded as interrupted, with
  a message saying to resume or finish it first (archiving would strand
  fathom's pending review). `:q` goes back to the diff.
- A draft GitHub keeps refusing (a reply to a deleted thread) stops the
  submit with an error naming the draft and a key that moves it into the
  review body.
- Outdated drafts are marked and block GitHub until fixed: `<leader>m`
  picks one and `:Fathom move` (`<leader>vm`) puts it on the cursor line,
  `<leader>b` moves it into the review body, `dd` deletes it. The agent prompt and the clipboard
  still take it, marked "(outdated)".
- `dd` on a heading does not delete for good: the draft goes to the archive,
  and `:Fathom restore` brings it back into the live review (an archived
  whole review comes back only when there is no live one). The restore runs
  in the PR's review with the finish screen closed, and lists that PR's
  archive; a draft whose commit the review has moved past comes back
  outdated.

Defaults:

| Opened from | Agent prompt | GitHub | Clipboard |
|---|---|---|---|
| An agent's Ctrl+G | on | off | off |
| `review` / `:Fathom pr` | hidden | on | off |

### PR overview (`<leader>vo`)

Prototype: `proto/pr.lua`. A large window over the diff (up to 130 columns,
full height), same two-window frame.

- Header: `#18 title` and state; author, `base ← head`, commit, diffstat;
  checks, review state, open threads, and freshness ("cached 4 min ago" with
  a spinner while refreshing, then "updated just now").
- Body: the description as "@author opened", then comments, reviews and
  pushes, oldest first. Light markdown: headings, bullets, fenced code;
  inline code from treesitter. Text wraps at 96 columns.
- Keys: `]]`/`[[` between entries, `c` comment, `R` refresh, `gx` open on
  GitHub, `q` close.

### Local reviews

`:Fathom open` (the working tree), `:Fathom commits A B` and `:Fathom branch`
are local reviews on the same core: drafts in `local-<key>.json`, the finish
screen with GitHub hidden (agent prompt when detected, clipboard), signs,
the thread float, `]n`/`[n`, `<leader>m`/`:Fathom move` and `:Fathom restore` as in a
PR review. `:q`/`:wq` in the last review window and `<leader>vq` open the
finish screen; closing the tab another way pauses.

- **Anchors.** The model is unchanged. A local review is pinned like a PR
  review, to one of:
  - the working tree: the commit is the literal `WORKTREE` (the files on
    disk). `:Fathom open` and notes on any file (`:Fathom note` outside a
    review) are keyed by the branch checked out, old side HEAD. `:Fathom
    branch` of the branch checked out is keyed `<branch>...<base>`, old side
    the merge base: its LEFT anchors name other lines than `:Fathom open`'s,
    so the two never share a review file.
  - a commit: the new side of `:Fathom commits A B` (keyed `A..B`, full
    hashes) or of `:Fathom branch` of a branch not checked out (keyed
    `<branch>...<base>`, like the same branch checked out).
- **Moving.** A local review reopened on another commit than it was pinned
  to (the branch moved, or it was reviewed once checked out and once not)
  carries its drafts there with the anchor-carrying code; `git diff A`
  carries to the working tree, `git diff -R B` from it. The old side moves
  as well, when HEAD or the merge base does: the review records the commit it
  was (`old_commit`), and old-side drafts are carried through the diff from it
  on open, and before a draft is added or moved. What cannot be
  carried is outdated, as after `:Fathom forward`. Notes on an edited and
  written file follow their lines, in working-tree reviews only.
- **Repository.** `<repo>` is owner/name from the upstream or origin remote;
  without one, `local/<checkout name>-<8 hex of git's common dir>`, so the
  worktrees of one repository share their reviews.
- Issues (`<leader>i`) need a pull request and are not offered.

### Threads in the diff

- Signs by default, in PR and local reviews and on ordinary file buffers;
  `ui.virtual_text = true` shows threads and drafts under their lines
  instead, with the other pane padded to stay aligned. Sign color: your draft, someone's open thread, resolved,
  outdated.
- `]n`/`[n` (fathom's existing keys) move between drafts and threads,
  across files.
- `<leader>vt` opens the thread on the current line in a float anchored
  under the line (prototype: `proto/thread.lua`): the thread's state in the
  title, comments separated by a dashed rule, your draft labelled "draft,
  sent with the review", resolved threads dimmed. Keys inside: `r` replies (a
  reply draft, sent with the review; on a thread that already has your reply
  draft, `r` edits that draft instead of adding a second), `e` edits your
  draft, `q` closes. While
  it is open, `]n`/`[n` move it to the next or previous thread. Near the
  bottom of the window it opens above the line instead.

### Keys

Review buffers are the real files and always editable: fixing a line while
reading is part of reviewing (the work is mostly an agent's, so fixing it on
the spot beats asking its author). There is no read-only mode.

Because they are editable, the line the cursor is on is not always a line of
the version drafts are anchored to (the review's commit, or the file on disk
in a working-tree review). `line_map.lua` diffs the two, and adding, looking
up, moving, navigating and drawing all go through it. A line that exists only
in the buffer cannot take a line comment: fathom refuses and says why, rather
than putting the comment on another line. GitHub's threads are drawn the same
way, from the PR head their lines are of; when that commit is not here they
show on the file.

Typed text is not lost. A write in the comment float saves the draft at once,
one that fails leaves the float open, and text left unsaved comes back when
the float opens on the same spot (until Neovim quits).

fathom never shadows a native key in a review buffer: no default is a
Normal or Visual mode command in Vim's `:help index`, a prefix of one, or one
of Neovim's default mappings (`]q`, `]b`, `]<Space>`, `gcc`, `grn`, ...); a
unit test checks the defaults against `$VIMRUNTIME/doc/index.txt` and
`nvim --clean`. `K` stays LSP hover; `]f` (Vim's `gf`) and `<Tab>`
(`CTRL-I`) are native, so they are not defaults.

The same holds for codediff's view keys. In a review's tab fathom removes the
ones that are Vim's commands or Neovim's default mappings (`q`, `t`, `gf`,
`]f`, `[f`, `-`, `gc`, `gm`, `g?`) and keeps codediff from mapping them again
on file switches and layout changes; an e2e test checks every buffer-local map
on the diff buffers. codediff's `]c`, `[c`, `do` and `dp` do what diff mode's
do, and stay, as do its other keys and any action its config moves to a free
key. The file panel is a list, not a file: codediff's own list keys stay
there. A tab opened with `:CodeDiff` is not a review and keeps every key.

One flat `keymaps` table; every action takes a key, a list of keys, or
`false`. Buffer-local in the review's diff buffers (and the file panel, for
marks and file navigation), removed when the review closes.

| Action | Default |
|---|---|
| comment on the line or selection (type picked in the popup) | `<leader>va` |
| comment on the file | `<leader>vF` |
| edit, delete the draft at the cursor | `<leader>ve`, `<leader>vd` |
| list the drafts | `<leader>vl` |
| export to the clipboard | `<leader>vy` |
| mark reviewed, go to the next unreviewed file | `<leader>vr` |
| file panel | `<leader>vb` |
| overview | `<leader>vo` |
| thread on this line | `<leader>vt` |
| move forward | `<leader>vf` |
| pull from GitHub | `<leader>vp` |
| move a picked draft | `<leader>vm` |
| finish (as `:q`/`:wq`) | `<leader>vq` |
| help | `<leader>v?` |
| next/previous draft or thread | `]n` / `[n` |
| next/previous unreviewed file | `]F` / `[F` |

Off by default: one key per comment type, archive all drafts, the reviewed
toggles that stay, hunks. `:q`, `:wq`, `:qa` and `:wqa` in the review open
the finish screen, however they are abbreviated. So does `ZZ` in the last
review window; it is not mapped, but noticed as Vim quits the window. `:wq`
saves its own file, `:wqa` every file. Plain single keys are used only inside fathom's own
read-only windows (overview, thread float); the finish screen's actions are
behind `<leader>`.

## Code layout

```
lua/fathom/
  core/
    review.lua     drafts and reviews: add, edit, move, archive; the rules
    storage.lua    versioned JSON, atomic writes, paths
    merge.lua      join what two Neovims changed in one review
    anchor.lua     check anchors against a diff; carry them across commits
    cache.lua      read and replace PR snapshots
  git.lua          async git: fetch, worktrees, diffs, line mapping
  github.lua       async gh api graphql: pull, submit, post comment/issue
  agent.lua        prompt-file detection and export
  pr_branch.lua    the refs and local branches of a PR
  drafts.lua       the review in progress: which review file, comment entry
  line_map.lua     buffer lines to the lines of the stored version, and back
  review_local.lua local reviews: what is reviewed, pinning, carrying
  repo.lua         sync repository queries: root, paths, branches, commits
  diff_tab.lua     the codediff tab of a review: panes, panel, cursor position
  keymaps.lua      the review actions and their buffer-local keys
  reviewed.lua     reviewed marks and moving between unreviewed files
  ui/
    finish.lua     finish screen
    finish_list.lua its editable list, as text
    overview.lua   PR overview
    thread.lua     thread view
    signs.lua      signs and virtual text from reviews and the cache
    frame.lua      the pinned-header two-window box, shared
    compose.lua    the float a draft is written in
    picker.lua     branch and commit pickers; the base of a merged PR
    panel.lua      marks, hunk counts and header on codediff's file panel
    help.lua       the key list
  cli.lua          prefetch, for nvim -l
```

`core/` has no UI and no network: plain functions over data, tested
directly. `git.lua` and `github.lua` take a runner, so tests stub the
processes. Everything that touches the network runs in the background and
reports through callbacks; nothing in `ui/` waits on it.

## Order of work

Each step is usable and tested on its own.

1. **Core:** `core/` with storage, the model, anchors and the rules. No UI.
2. **Open fast:** `git.lua`, cache, pull, persistent worktrees; the new open
   path in `pr.lua`. Measure the first and repeat open.
3. **Finish screen and agent prompt:** `ui/frame.lua`, `ui/finish.lua`,
   `agent.lua`; sending to the agent and clipboard.
4. **Submit to GitHub:** anchors checked against the diff, the three-step
   submit, the at-most-once record.
5. **Overview and threads:** `ui/overview.lua`, PR comments, `ui/signs.lua`,
   `ui/thread.lua`, replies.
6. **Move the head:** detection on pull, carrying drafts forward, outdated
   drafts on the finish screen.
7. **Switch over:** local reviews (working tree, commits, branch) onto the
   new core; delete the upstream modules; credit line to "inspired by".
   Done in part (7a): every draft, PR and local, is in a core review file;
   the comment store (`store.lua`, `storage.lua`, `comments.lua`,
   `export.lua`, `marks.lua`) is gone. Its files are left where they were.

## Testing

- **Unit tests** for `core/`: plain data in, data out, no processes.
- **Stubbed processes** for `git.lua` and `github.lua`: the runner is
  replaced, so tests can make gh hang, fail, or answer partway.
- **Live tests against GitHub**, `make test-live`, on a sandbox repository,
  `tjmisko/fathom-ops` (private, exists). They catch what stubs cannot: one pending review per
  PR, lines outside the diff, aliased mutations failing partway. Opt-in; they
  need `gh auth` and create PRs and reviews in the sandbox.
- **Interrupted submits:** after the review is created and before the
  replies; partway through the replies; after the submit and before it is
  recorded. Each must end with exactly one review on GitHub.
- **Carrying drafts to a new head:** a moved line is followed; an edited or
  deleted line marks the draft outdated; a renamed file is followed.
- **Timing is measured, not asserted.** The target is 100ms from `:Fathom`
  to the diff on screen for a cached PR. `make bench` times the open paths
  and flags a run that is slow on known-fast hardware; it never fails the
  test suite, because timing assertions are flaky.
- **Unusual inputs** (binary files, renames, deleted files, CRLF,
  pagination past 100, non-ASCII paths, forks, PRs closed mid-review) come
  later.

Existing comments and paused reviews from the current fathom are not
migrated; the new core starts clean and leaves the old files alone.

### Submit edge cases (decided)

- Comments on GitHub start with their type in bold (`**[ISSUE]**`), as in
  the agent export; notes have no label. A FILE thread for a line outside
  the diff starts with `path:line`.
- When GitHub definitely refuses the create (for example, one pending review
  per PR), fathom clears its "create sent" mark, so a retry never adopts a
  pending review it did not make. The mark stays when the pending review in
  the way may be from an earlier create whose answer was lost.
- A submit that fails before anything is sent clears the submission record,
  which unlocks the drafts.
- When gh answers late and names a head branch that was not fetched, fathom
  fetches it in the background, and a worktree branch created as `pr-<n>`
  is set to track it.
- "unpushed → body" marks show only when GitHub is on; a draft only partly on
  unpushed lines goes to the body; matching against GitHub reads every page
  of threads and comments.

## Open questions

- Whether `fathom prefetch` needs agent hooks, after measuring step 2.
