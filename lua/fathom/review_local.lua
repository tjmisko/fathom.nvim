-- Local reviews: the working tree, a range of commits, or a branch, shown in
-- codediff, with the drafts in a core review file (local-<key>.json, see
-- core/storage) and the finish screen with GitHub hidden.
--
-- A local review is pinned like a PR review (rule 4), to one of:
--   - the working tree: commit "WORKTREE". `:Fathom open` and notes on any
--     file are keyed by the branch checked out, with HEAD as the old side;
--     `:Fathom branch` of the branch checked out is keyed "<branch>...<base>",
--     with the merge base as the old side, so LEFT anchors of the two never
--     share a file while naming different old sides
--   - a commit: the new side of `:Fathom commits A B` (keyed "A..B") or of a
--     branch that is not checked out (keyed "<branch>...<base>")
-- A review reopened on another commit than it was pinned to (a branch that
-- moved, or reviewed once checked out and once not) carries its drafts there
-- with the core's anchor carrying, marking what cannot be carried outdated.
-- The old side moves too (HEAD after a commit, the merge base after a merge):
-- the review records its commit, and old-side drafts are carried the same way.
--
-- Git runs here synchronously and locally, like the rest of the local open
-- path; nothing here touches the network.
local M = {}

-- The commit a working-tree review is pinned to: no commit, the files on disk.
M.WORKTREE = "WORKTREE"

-- How long the working-tree target for notes outside a review is reused.
M.TARGET_CACHE_MS = 2000

-- How long a local review waits for codediff's tab before it is dropped.
M.PENDING_TIMEOUT_MS = 30000

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "fathom.nvim" })
end

---@class FathomLocalRepo
---@field slug string owner/name, or "local/<name>-<hash>" without a GitHub-style remote
---@field root string the checkout git runs in
---@field name string what the finish screen calls it

---@class FathomLocalSession
---@field kind "local"
---@field target fathom.ReviewTarget
---@field repo FathomLocalRepo
---@field worktree string the checkout, for git and the working-tree files
---@field base string|nil the revision the old side shows, for code snippets
---@field title string what is reviewed, e.g. "working tree" or "a1b2c3d..e4f5a6b"
---@field tab integer
---@field prompt_buf integer|nil the file buffer :Fathom was called from; an agent prompt when detected
---@field quit_after boolean :Fathom ran from the command line
---@field windows integer[]|nil the review windows last seen (pr.review_windows)
---@field move_pending { id: string }|nil the draft m on the finish screen picked

---@type FathomLocalSession|nil
M.session = nil

---`git -C root <args>`, trimmed stdout; nil when git fails.
---@param root string
---@param args string[]
---@return string|nil
local function git_out(root, args)
  local cmd = { "git", "-C", root }
  vim.list_extend(cmd, args)
  local ok, result = pcall(function()
    return vim.system(cmd, { text = true }):wait(10000)
  end)
  if not ok or not result or result.code ~= 0 then
    return nil
  end
  return vim.trim(result.stdout or "")
end

---The commit `rev` names, nil when none.
---@param root string
---@param rev string
---@return string|nil
local function commit_of(root, rev)
  local oid = git_out(root, { "rev-parse", "--verify", "--quiet", rev .. "^{commit}" })
  return oid ~= "" and oid or nil
end

---@type table<string, FathomLocalRepo>
local repo_cache = {}

---The repository a local review belongs to: owner/name from the upstream or
---origin remote when it reads as one, else "local/<dir name>-<hash>" from
---git's common dir, so worktrees of one repository share their reviews and
---two repositories with the same name do not.
---@param root string
---@return FathomLocalRepo|nil
function M.repo_identity(root)
  if type(root) ~= "string" or root == "" then
    return nil
  end
  if repo_cache[root] then
    return repo_cache[root]
  end
  local storage = require("fathom.core.storage")
  local name = vim.fs.basename(root)
  for _, remote in ipairs({ "upstream", "origin" }) do
    local url = git_out(root, { "config", "--get", "remote." .. remote .. ".url" })
    local slug = url and url ~= "" and require("fathom.pr").slug_of(url) or nil
    if slug and storage.repo_slug(slug) then
      repo_cache[root] = { slug = slug, root = root, name = slug }
      return repo_cache[root]
    end
  end
  local common = git_out(root, { "rev-parse", "--path-format=absolute", "--git-common-dir" }) or root
  -- The main checkout's name, so every worktree of it is named alike.
  if vim.fs.basename(common) == ".git" then
    name = vim.fs.basename(vim.fs.dirname(common))
  else
    name = (vim.fs.basename(common):gsub("%.git$", ""))
  end
  local safe_name = name:gsub("[^%w%-_.]", "_")
  local slug = string.format("local/%s-%s", safe_name, vim.fn.sha256(common):sub(1, 8))
  repo_cache[root] = { slug = slug, root = root, name = name }
  return repo_cache[root]
end

---The branch checked out in `root`; "HEAD" when detached.
---@param root string
---@return string|nil
local function branch_current(root)
  local branch = git_out(root, { "rev-parse", "--abbrev-ref", "HEAD" })
  if not branch or branch == "" then
    return nil
  end
  return branch
end

---@class FathomLocalTarget
---@field target fathom.ReviewTarget
---@field repo FathomLocalRepo
---@field base string|nil the revision the old side shows
---@field title string

---The working tree of the branch checked out: what `:Fathom open` reviews,
---and where notes on any file go.
---@param root string
---@return FathomLocalTarget|nil
---@return string|nil err
function M.target_worktree(root)
  local repo = M.repo_identity(root)
  if not repo then
    return nil, "Not in a git repository"
  end
  local branch = branch_current(root)
  if not branch then
    return nil, "No commit checked out in " .. root
  end
  return {
    target = {
      kind = "local",
      repo = repo.slug,
      key = branch,
      commit = M.WORKTREE,
      base = "HEAD",
      old_commit = commit_of(root, "HEAD"),
      root = root,
    },
    repo = repo,
    base = "HEAD",
    title = branch == "HEAD" and "working tree" or ("working tree of " .. branch),
  }
end

---`:Fathom commits A B`: pinned to B, keyed by the range.
---@param root string
---@param rev_old string
---@param rev_new string
---@return FathomLocalTarget|nil
---@return string|nil err
function M.target_commits(root, rev_old, rev_new)
  local repo = M.repo_identity(root)
  if not repo then
    return nil, "Not in a git repository"
  end
  -- A tree, not a commit: the empty one, before the first commit.
  local old = commit_of(root, rev_old) or git_out(root, { "rev-parse", "--verify", "--quiet", rev_old .. "^{tree}" })
  local new = commit_of(root, rev_new)
  if not old or not new then
    return nil, string.format("No commit %s", not old and rev_old or rev_new)
  end
  return {
    target = { kind = "local", repo = repo.slug, key = old .. ".." .. new, commit = new, base = old, old_commit = old, root = root },
    repo = repo,
    base = old,
    title = old:sub(1, 7) .. ".." .. new:sub(1, 7),
  }
end

---The key of a branch review: the branch and what it is compared against.
---@param branch string
---@param base string
---@return string
function M.key_branch(branch, base)
  return branch .. "..." .. base
end

---`:Fathom branch`: `base...` (the branch checked out, with its uncommitted
---work) is the working tree; `base...target` is pinned to target's commit.
---Both are keyed "<branch>...<base>": their old side is the merge base, not
---the HEAD `:Fathom open` shows, so they must not share its review file.
---@param root string
---@param base string
---@param target string|nil nil for the branch checked out
---@return FathomLocalTarget|nil
---@return string|nil err
function M.target_branch(root, base, target)
  local repo = M.repo_identity(root)
  if not repo then
    return nil, "Not in a git repository"
  end
  if not target then
    local worktree, err = M.target_worktree(root)
    if not worktree then
      return nil, err
    end
    local merge_base = git_out(root, { "merge-base", base, "HEAD" })
    worktree.base = merge_base ~= "" and merge_base or base
    worktree.target.base = base
    worktree.target.old_commit = commit_of(root, worktree.base)
    worktree.title = worktree.target.key .. " against " .. base
    worktree.target.key = M.key_branch(worktree.target.key, base)
    return worktree
  end
  local commit = commit_of(root, target)
  if not commit then
    return nil, "No branch " .. target
  end
  local merge_base = git_out(root, { "merge-base", base, commit })
  local old_side = (merge_base and merge_base ~= "") and merge_base or base
  return {
    target = {
      kind = "local",
      repo = repo.slug,
      key = M.key_branch(target, base),
      commit = commit,
      base = base,
      old_commit = commit_of(root, old_side),
      root = root,
    },
    repo = repo,
    base = old_side,
    title = target .. " against " .. base,
  }
end

---What codediff is asked to show, as the target it is reviewed as: no
---arguments is the working tree, `A B` a range of commits, `base...` or
---`base...target` a branch.
---@param root string
---@param args string[]
---@return FathomLocalTarget|nil
---@return string|nil err
function M.target_for_args(root, args)
  if #args == 0 then
    return M.target_worktree(root)
  end
  if #args == 2 then
    return M.target_commits(root, args[1], args[2])
  end
  local base, target = (args[1] or ""):match("^(.-)%.%.%.(.*)$")
  if base and base ~= "" then
    return M.target_branch(root, base, target ~= "" and target or nil)
  end
  return nil, "Cannot review " .. table.concat(args, " ")
end

---@type { root: string, at: integer, value: FathomLocalTarget }|nil
local worktree_cached = nil

---The working-tree target of the cwd's repository, reused for a moment: it
---is asked for on every explorer render and every ordinary buffer shown.
---@return FathomLocalTarget|nil
---@return string|nil err
function M.target_worktree_cached()
  local root = require("fathom.repo").root()
  if not root then
    return nil, "Not in a git repository"
  end
  local now = vim.uv.now()
  if worktree_cached and worktree_cached.root == root and now - worktree_cached.at < M.TARGET_CACHE_MS then
    return worktree_cached.value
  end
  local value, err = M.target_worktree(root)
  if not value then
    return nil, err
  end
  worktree_cached = { root = root, at = now, value = value }
  return value
end

---Forget the cached working-tree target (tests, or after a checkout).
function M.target_cache_clear()
  worktree_cached = nil
  repo_cache = {}
end

---`git diff` from one pin to another; WORKTREE is the files on disk.
---@param root string
---@param from string
---@param to string
---@return string|nil
local function diff_between(root, from, to)
  local args = vim.list_extend({ "diff" }, require("fathom.core.anchor").DIFF_ARGS)
  if from == M.WORKTREE and to == M.WORKTREE then
    return ""
  end
  if to == M.WORKTREE then
    table.insert(args, from)
  elseif from == M.WORKTREE then
    -- -R swaps the prefixes as well; swapped twice they come out as usual.
    vim.list_extend(args, { "-R", "--src-prefix=b/", "--dst-prefix=a/", to })
  else
    vim.list_extend(args, { from, to })
  end
  table.insert(args, "--")
  local cmd = { "git", "-C", root }
  vim.list_extend(cmd, args)
  local ok, result = pcall(function()
    return vim.system(cmd, { text = true }):wait(10000)
  end)
  if not ok or not result or result.code ~= 0 then
    return nil
  end
  return result.stdout or ""
end

---How the old side of a review moved to the commit `old_now`: the diff its
---old-side drafts are carried through, nil when it did not move. When git
---cannot tell (the old commit is gone) those drafts are marked outdated here.
---@param root string
---@param review fathom.Review
---@param old_now string|nil
---@return string|nil base_diff
---@return boolean moved
local function old_side_diff(root, review, old_now)
  if not old_now or not review.old_commit or review.old_commit == old_now then
    return nil, false
  end
  local base_diff = diff_between(root, review.old_commit, old_now)
  for _, draft in ipairs(base_diff and {} or review.drafts) do
    if draft.anchor and draft.anchor.line and draft.anchor.side == "LEFT" then
      draft.outdated = true
    end
  end
  return base_diff, true
end

---Before a draft is placed: carry the old-side drafts to the old side as it is
---now, so all of them count from one commit. Only `:Fathom open` shows a HEAD
---that moves while it is open; the others show the commit they opened with.
---Changes `review`; the caller saves it.
---@param review fathom.Review
---@param target fathom.ReviewTarget
function M.old_side_follow(review, target)
  if target.kind ~= "local" or not target.root or review.submission then
    return
  end
  local old_now = target.base == "HEAD" and commit_of(target.root, "HEAD") or target.old_commit
  local base_diff, moved = old_side_diff(target.root, review, old_now)
  if moved then
    require("fathom.core.review").review_carry(review, review.commit, "", nil, { base_diff = base_diff })
  end
  review.old_commit = old_now or review.old_commit
end

---Bring a saved local review to the commits it is opened on, both sides:
---carry its drafts there, or mark them outdated when the diff cannot be read.
---Saves when it moved. A review with a submit recorded is left alone.
---@param root string
---@param target fathom.ReviewTarget
---@return string|nil message what happened, for a notification
function M.review_carry_to(root, target)
  local core_review = require("fathom.core.review")
  local review = core_review.review_load_local(target.repo, target.key)
  if not review or review.submission then
    return nil
  end
  local base_diff, old_moved = old_side_diff(root, review, target.old_commit)
  local new_moved = review.commit ~= target.commit
  -- Not recorded by an earlier fathom: from here on it is.
  local old_unknown = review.old_commit == nil and target.old_commit ~= nil
  if not new_moved and not old_moved and not old_unknown then
    return nil
  end
  review.old_commit = target.old_commit or review.old_commit
  local diff = not new_moved and "" or diff_between(root, review.commit, target.commit)
  local result
  if diff then
    result = core_review.review_carry(review, target.commit, diff, nil, { base_diff = base_diff })
  else
    -- The old commit is gone: nothing can be carried.
    result = { carried = {}, outdated = {} }
    for _, draft in ipairs(review.drafts) do
      if draft.anchor then
        draft.outdated = true
        table.insert(result.outdated, draft.id)
      end
    end
    review.commit = target.commit
  end
  if not result then
    return nil
  end
  local ok, err = core_review.review_save(review)
  if not ok then
    return "Could not save the review: " .. tostring(err)
  end
  if #result.outdated == 0 or not (new_moved or old_moved) then
    return nil
  end
  if not new_moved then
    return string.format("The old side moved to %s: %d outdated (the finish screen marks them)", target.old_commit:sub(1, 7), #result.outdated)
  end
  return string.format(
    "The review moved to %s: %d draft%s carried, %d outdated (the finish screen marks them)",
    target.commit == M.WORKTREE and "the working tree" or target.commit:sub(1, 7),
    #result.carried,
    #result.carried == 1 and "" or "s",
    #result.outdated
  )
end

---@class FathomLocalPending
---@field local_target FathomLocalTarget
---@field root string
---@field prompt_buf integer|nil
---@field quit_after boolean
---@field at integer when it was asked for (vim.uv.now)
---@field tabs_before table<integer, true>|nil the tabs open then; none of them is its tab

---A local review whose codediff tab has not opened yet.
---@type FathomLocalPending|nil
M.pending = nil

---Start the local review session on codediff's new tab.
---@param tab integer
---@param pending FathomLocalPending
---@return FathomLocalSession
function M.session_start(tab, pending)
  local local_target = pending.local_target
  local message = M.review_carry_to(pending.root, local_target.target)
  if message then
    notify(message, vim.log.levels.WARN)
  end
  ---@type FathomLocalSession
  local session = {
    kind = "local",
    target = local_target.target,
    repo = local_target.repo,
    worktree = pending.root,
    base = local_target.base,
    title = local_target.title,
    tab = tab,
    prompt_buf = pending.prompt_buf,
    quit_after = pending.quit_after,
  }
  M.session = session
  require("fathom.keymaps").native_keys_keep(tab)
  require("fathom.reviewed").reset()
  require("fathom.pr")._enter_map()
  require("fathom.pr").review_windows(session)
  return session
end

---Forget the session without touching its tab (the tab is gone).
function M.session_forget()
  if not M.session then
    return
  end
  M.session = nil
  require("fathom.pr")._enter_unmap()
  pcall(function()
    require("fathom.ui.thread").close()
    require("fathom.ui.signs").clear_all()
  end)
  require("fathom.reviewed").reset()
end

---Close the local review's tab and forget it. Quits Neovim when :Fathom ran
---from the command line.
---@param ended FathomLocalSession|nil the session to close; nothing happens when it is not the open one. nil closes the open one
function M.session_close(ended)
  local session = M.session
  if not session or (ended ~= nil and ended ~= session) then
    return
  end
  M.session_forget()
  if vim.api.nvim_tabpage_is_valid(session.tab) and #vim.api.nvim_list_tabpages() > 1 then
    vim.api.nvim_set_current_tabpage(session.tab)
    vim.cmd("tabclose")
  end
  require("fathom.diff_tab").session_detach()
  if session.quit_after then
    vim.cmd("silent! wall")
    vim.cmd("qa")
  end
end

local setup_done = false

---Forget the session when its tab is closed some other way (a pause).
function M.setup()
  if setup_done then
    return
  end
  setup_done = true
  vim.api.nvim_create_autocmd("TabClosed", {
    group = vim.api.nvim_create_augroup("fathom_review_local", { clear = true }),
    callback = function()
      if M.session and not vim.api.nvim_tabpage_is_valid(M.session.tab) then
        M.session_forget()
      end
    end,
  })
end

return M
