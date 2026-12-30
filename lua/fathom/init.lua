-- fathom.nvim: setup, and the local reviews' entry points (:Fathom open,
-- :Fathom commits, :Fathom branch) with the actions on the review open now.
-- Pull request reviews start in pr.lua.
local M = {}

local config = require("fathom.config")
local diff_tab = require("fathom.diff_tab")
local repo = require("fathom.repo")

-- After codediff opens a tab, how long fathom looks for its session.
M.ATTACH_DELAY_MS = 200
M.ATTACH_POLL_MS = 100
M.ATTACH_TRIES = 5
-- codediff's events fire before its buffers are ready.
M.EVENT_DELAY_MS = 100

---@param message string
---@param level integer|nil
local function notify(message, level)
  vim.notify(message, level or vim.log.levels.INFO, { title = "fathom.nvim" })
end

local setup_done = false

---Draw the drafts on an ordinary file buffer as it shows. The review's own
---panes are drawn by diff_tab.
---@param event { buf: integer }
local function notes_draw(event)
  if not diff_tab.file_plain(event.buf) then
    return
  end
  local buf_old, buf_new = diff_tab.buffers()
  if event.buf == buf_old or event.buf == buf_new then
    return
  end
  require("fathom.ui.signs").render_plain_buffer(event.buf)
end

---After a write, move the drafts on an ordinary file with their lines.
---@param event { buf: integer }
local function notes_follow_write(event)
  if diff_tab.file_plain(event.buf) then
    require("fathom.ui.signs").sync_positions(event.buf)
  end
end

---@param fn fun()
---@return fun()
local function after_codediff_event(fn)
  return function()
    vim.defer_fn(fn, M.EVENT_DELAY_MS)
  end
end

---What fathom listens to: codediff tabs opening, entered, switching file and
---closing; ordinary file buffers showing and being written.
---@type { event: string, pattern: string|nil, run: fun(event: table) }[]
local LISTENERS = {
  { event = "TabEnter", run = after_codediff_event(diff_tab.attach_current) },
  -- codediff makes its buffers again on some changes (a layout toggle).
  { event = "User", pattern = "CodeDiffOpen", run = after_codediff_event(diff_tab.attach_current) },
  -- A file picked: its buffers and keys, without moving the cursor.
  { event = "User", pattern = "CodeDiffFileSelect", run = after_codediff_event(diff_tab.file_select_current) },
  { event = "TabClosed", run = diff_tab.tab_closed },
  { event = "BufWinEnter", run = notes_draw },
  { event = "BufWritePost", run = notes_follow_write },
}

---Set fathom up once: options, highlights, and the listeners that attach it
---to codediff tabs and draw notes on ordinary files.
---@param options_user FathomConfig|nil
function M.setup(options_user)
  if setup_done then
    return
  end
  setup_done = true
  config.setup(options_user)
  require("fathom.highlights").setup()
  local augroup_listeners = vim.api.nvim_create_augroup("fathom", { clear = true })
  for _, listener in ipairs(LISTENERS) do
    local run = listener.run
    vim.api.nvim_create_autocmd(listener.event, {
      group = augroup_listeners,
      pattern = listener.pattern,
      -- A callback returning true would delete the autocmd.
      callback = function(event)
        run(event)
      end,
    })
  end
end

---The file buffer :Fathom was called from; the finish screen offers it as
---the agent prompt when agent.lua recognizes it.
---@return integer|nil
local function prompt_buffer()
  local buf = vim.api.nvim_get_current_buf()
  if vim.bo[buf].buftype ~= "" or vim.api.nvim_buf_get_name(buf) == "" then
    return nil
  end
  return buf
end

---Poll for the session of the tab codediff just opened, then attach.
local function attach_when_open()
  local tries = 0
  local function poll()
    tries = tries + 1
    if diff_tab.session(vim.api.nvim_get_current_tabpage()) then
      diff_tab.attach_current()
      return
    end
    if tries < M.ATTACH_TRIES then
      vim.defer_fn(poll, M.ATTACH_POLL_MS)
    end
  end
  vim.defer_fn(poll, M.ATTACH_DELAY_MS)
end

---The local review to start in the tab about to open, or nil after saying
---why none can (another review is open, or nothing to review).
---@param codediff_args string[]
---@return table|nil pending for review_local.pending
local function local_review_pending(codediff_args)
  local root = repo.root()
  if not root then
    notify("Not in a git repository", vim.log.levels.ERROR)
    return nil
  end
  local review_local = require("fathom.review_local")
  local target, err = review_local.target_for_args(root, codediff_args)
  if not target then
    notify(tostring(err), vim.log.levels.ERROR)
    return nil
  end
  review_local.setup()

  local pr_session = require("fathom.pr").session
  if pr_session and vim.api.nvim_tabpage_is_valid(pr_session.tab) then
    vim.api.nvim_set_current_tabpage(pr_session.tab)
    notify("Already reviewing #" .. pr_session.number .. "; :wqa to finish it first", vim.log.levels.WARN)
    return nil
  end
  local session = review_local.session
  if session and vim.api.nvim_tabpage_is_valid(session.tab) then
    vim.api.nvim_set_current_tabpage(session.tab)
    notify("Already in a local review; :wqa to finish it first", vim.log.levels.WARN)
    return nil
  end
  if require("fathom.pr").opening_blocks() then
    return nil
  end
  local tabs_before = {}
  for _, tabpage in ipairs(vim.api.nvim_list_tabpages()) do
    tabs_before[tabpage] = true
  end
  return {
    local_target = target,
    root = root,
    tabs_before = tabs_before,
    prompt_buf = prompt_buffer(),
    quit_after = vim.v.vim_did_enter == 0,
    at = vim.uv.now(),
  }
end

---Drop a local review that has nothing to show: codediff opens no tab for it,
---and a :CodeDiff of your own soon after would be taken for it. Asked of git,
---because codediff only tells the user.
---@param pending FathomLocalPending
local function pending_drop_when_empty(pending)
  local git = require("fathom.git")
  local review_local = require("fathom.review_local")
  local target = pending.local_target
  local function drop()
    if review_local.pending == pending then
      review_local.pending = nil
    end
  end
  local on_disk = target.target.commit == review_local.WORKTREE
  local diff = { "diff", "--quiet", "--no-ext-diff", target.base or "HEAD" }
  if not on_disk then
    table.insert(diff, target.target.commit)
  end
  table.insert(diff, "--")
  git.git_run(pending.root, diff, nil, function(changed)
    if changed then
      return
    end
    if not on_disk then
      drop()
      return
    end
    git.git_run(pending.root, { "status", "--porcelain" }, nil, function(err, stdout)
      if not err and vim.trim(stdout or "") == "" then
        drop()
      end
    end)
  end)
end

---Open codediff on `codediff_args` in a tab of its own and attach fathom.
---Unless `as_local_review` is false (a PR review opens its diff this way),
---the tab is a local review: its drafts go to the review file of what it shows.
---@param codediff_args string[] :CodeDiff's arguments
---@param as_local_review boolean
local function diff_open(codediff_args, as_local_review)
  if not pcall(require, "codediff") then
    notify("codediff.nvim is required", vim.log.levels.ERROR)
    return
  end
  local review_local = require("fathom.review_local")
  review_local.pending = nil
  if as_local_review then
    local pending = local_review_pending(codediff_args)
    if not pending then
      return
    end
    review_local.pending = pending
  end
  vim.cmd({ cmd = "CodeDiff", args = codediff_args })
  if review_local.pending then
    pending_drop_when_empty(review_local.pending)
  end
  attach_when_open()
end

---Review the working tree against HEAD.
function M.open()
  diff_open({}, true)
end

---Review commits: `rev_old`..`rev_new`; one revision alone reviews that
---commit; none opens the commit picker.
---@param rev_old string|nil
---@param rev_new string|nil
function M.open_commits(rev_old, rev_new)
  if rev_old and rev_new then
    diff_open({ rev_old, rev_new }, true)
    return
  end
  if rev_old then
    local root = repo.root()
    diff_open({ root and require("fathom.ui.picker").revision_before(root, rev_old) or rev_old .. "^", rev_old }, true)
    return
  end
  require("fathom.ui.picker").commits_pick(function(picked_old, picked_new)
    diff_open({ picked_old, picked_new }, true)
  end)
end

---Review `target` against `base` from their merge base. The branch checked
---out (or its upstream) is compared as the working tree, so uncommitted
---work counts; any other branch as its commit, with nothing checked out.
---@param target string
---@param base string|nil default: branch.base, origin/HEAD, main or master
---@param as_local_review boolean
local function branch_open(target, base, as_local_review)
  base = base or repo.base_default(config.get().branch.base)
  if not base then
    notify("No base branch found (set branch.base or create main/master)", vim.log.levels.WARN)
    return
  end
  if target == base then
    notify("Target and base are both " .. base, vim.log.levels.WARN)
    return
  end
  local range = repo.branch_is_checked_out(target) and (base .. "...") or (base .. "..." .. target)
  diff_open({ range }, as_local_review)
end

---Pick the target (and, with branch.pick_base, the base after it), then
---open the branch review.
---@param as_local_review boolean
local function branch_pick_then_open(as_local_review)
  local picker = require("fathom.ui.picker")
  picker.branch_pick(function(target_picked)
    if not target_picked then
      return
    end
    local branch_options = config.get().branch
    if not branch_options.pick_base then
      branch_open(target_picked, nil, as_local_review)
      return
    end
    local base_suggested = repo.base_default(branch_options.base)
    picker.branch_pick(function(base_picked)
      if not base_picked then
        return
      end
      branch_open(target_picked, base_picked, as_local_review)
    end, { title = "Pick the base branch", exclude = target_picked, preferred = base_suggested })
  end)
end

---Review a branch against its base. Without a target, pick one (and, with
---branch.pick_base, the base after it). Drafts are kept per branch reviewed.
---@param target string|nil
---@param base string|nil
---@param opts { session: boolean|nil }|nil session = false: open the diff only (a PR review's)
function M.open_branch(target, base, opts)
  local as_local_review = not (opts and opts.session == false)
  if not target then
    branch_pick_then_open(as_local_review)
    return
  end
  branch_open(target, base, as_local_review)
end

return M
