local M = {}

local config = require("fathom.config")
local highlights = require("fathom.highlights")
local hooks = require("fathom.hooks")
local keymaps = require("fathom.keymaps")
local drafts = require("fathom.drafts")

local initialized = false
local augroup = nil

---@param opts? FathomConfig
function M.setup(opts)
  if initialized then
    return
  end

  config.setup(opts)
  highlights.setup()

  -- Set up autocmd to detect CodeDiff sessions
  augroup = vim.api.nvim_create_augroup("fathom", { clear = true })

  vim.api.nvim_create_autocmd("TabEnter", {
    group = augroup,
    callback = function()
      vim.defer_fn(function()
        M._check_codediff_session()
      end, 100)
    end,
  })

  -- Only when the review's own tab went away: closing any other tab must
  -- leave its keymaps and autocmds alone.
  vim.api.nvim_create_autocmd("TabClosed", {
    group = augroup,
    callback = function()
      local tabpage = hooks.get_current_tabpage()
      local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
      if tabpage and vim.api.nvim_tabpage_is_valid(tabpage) and ok and lifecycle.get_session(tabpage) then
        return
      end
      hooks.on_session_closed()
    end,
  })

  -- Re-setup hooks when codediff recreates buffers (e.g. layout toggle)
  vim.api.nvim_create_autocmd("User", {
    group = augroup,
    pattern = "CodeDiffOpen",
    callback = function()
      vim.defer_fn(function()
        M._check_codediff_session()
      end, 100)
    end,
  })

  -- On file selection, only refresh marks and keymaps — don't refocus
  vim.api.nvim_create_autocmd("User", {
    group = augroup,
    pattern = "CodeDiffFileSelect",
    callback = function()
      vim.defer_fn(function()
        M._on_file_select()
      end, 100)
    end,
  })

  -- Notes live on ordinary files too: draw them whenever such a buffer shows up
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = augroup,
    callback = function(ev)
      if not hooks.plain_buffer_file(ev.buf) then
        return
      end
      local orig_buf, mod_buf = hooks.get_buffers()
      if ev.buf == orig_buf or ev.buf == mod_buf then
        return -- the session hooks render these
      end
      require("fathom.ui.signs").render_plain_buffer(ev.buf)
    end,
  })

  -- Edits move the signs; on write, move the drafts' lines with them
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = augroup,
    callback = function(ev)
      if hooks.plain_buffer_file(ev.buf) then
        require("fathom.ui.signs").sync_positions(ev.buf)
      end
    end,
  })

  initialized = true
end

-- Handle file selection: refresh hooks/keymaps without stealing focus
function M._on_file_select()
  local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
  if not ok then
    return
  end

  local tabpage = vim.api.nvim_get_current_tabpage()
  local sess = lifecycle.get_session(tabpage)
  if not sess then
    return
  end

  hooks.on_file_changed(tabpage)
  keymaps.setup_keymaps(tabpage)
end

-- Check if current tab is a CodeDiff session and set up hooks/keymaps
function M._check_codediff_session()
  local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
  if not ok then
    return
  end

  local tabpage = vim.api.nvim_get_current_tabpage()
  local sess = lifecycle.get_session(tabpage)
  if not sess then
    return
  end

  -- The tab a local review asked codediff for: start its session.
  local review_local = require("fathom.review_local")
  local pending = review_local.pending
  if pending and not review_local.session then
    review_local.pending = nil
    if vim.uv.now() - pending.at < review_local.PENDING_TIMEOUT_MS then
      review_local.session_start(tabpage, pending)
    end
  end

  -- Set up hooks
  hooks.on_session_created(tabpage)

  -- Set up keymaps (uses codediff's set_tab_keymap internally)
  keymaps.setup_keymaps(tabpage)
  require("fathom.reviewed").attach(tabpage)
end

---The file buffer :Fathom was called from; the finish screen offers it as
---the agent prompt when agent.agent_detect names its agent.
---@return integer|nil
local function prompt_buffer()
  local buf = vim.api.nvim_get_current_buf()
  if vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) ~= "" then
    return buf
  end
  return nil
end

---Open codediff on `opts.args` in a tab of its own. Unless `opts.session` is
---false (a PR review opens its diff this way), the tab is a local review:
---its drafts go to the review file of what it shows.
---@param opts { args: string[], session: boolean|nil } :CodeDiff arguments
local function open_codediff(opts)
  local ok, _ = pcall(require, "codediff")
  if not ok then
    vim.notify("codediff.nvim is required", vim.log.levels.ERROR, { title = "fathom.nvim" })
    return
  end

  local review_local = require("fathom.review_local")
  review_local.pending = nil
  if opts.session ~= false then
    local root = require("fathom.utils").git_root()
    local local_target, err = nil, "Not in a git repository"
    if root then
      local_target, err = review_local.target_for_args(root, opts.args)
    end
    if not local_target then
      vim.notify(tostring(err), vim.log.levels.ERROR, { title = "fathom.nvim" })
      return
    end
    review_local.setup()
    local pr_session = require("fathom.pr").session
    if pr_session and vim.api.nvim_tabpage_is_valid(pr_session.tab) then
      vim.api.nvim_set_current_tabpage(pr_session.tab)
      vim.notify("Already reviewing #" .. pr_session.number .. "; :wqa to finish it first", vim.log.levels.WARN, { title = "fathom.nvim" })
      return
    end
    if review_local.session and vim.api.nvim_tabpage_is_valid(review_local.session.tab) then
      vim.api.nvim_set_current_tabpage(review_local.session.tab)
      vim.notify("Already in a local review; finish it first (q)", vim.log.levels.WARN, { title = "fathom.nvim" })
      return
    end
    review_local.pending = {
      local_target = local_target,
      root = root,
      prompt_buf = prompt_buffer(),
      quit_after = vim.v.vim_did_enter == 0,
      at = vim.uv.now(),
    }
  end

  vim.cmd({ cmd = "CodeDiff", args = opts.args })

  -- Wait for CodeDiff to initialize, then set up our hooks
  local attempts = 0
  local max_attempts = 5
  local function try_setup()
    attempts = attempts + 1
    local lifecycle_ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
    if lifecycle_ok then
      local tabpage = vim.api.nvim_get_current_tabpage()
      local sess = lifecycle.get_session(tabpage)
      if sess then
        M._check_codediff_session()
        return
      end
    end
    if attempts < max_attempts then
      vim.defer_fn(try_setup, 100)
    end
  end
  vim.defer_fn(try_setup, 200)
end

local function open_codediff_with_revisions(rev1, rev2)
  if rev1 and rev2 then
    open_codediff({ args = { rev1, rev2 } })
  else
    open_codediff({ args = {} })
  end
end

---@return string|nil branch name, nil when not on a branch
local function current_branch()
  local result = vim.fn.systemlist({ "git", "rev-parse", "--abbrev-ref", "HEAD" })
  if vim.v.shell_error ~= 0 or not result[1] or result[1] == "HEAD" then
    return nil
  end
  return result[1]
end

---True for the checked-out branch and for its upstream (origin/feature while
---on feature), so both review the working tree rather than the pushed commit.
---@param name string
---@return boolean
local function is_current_branch(name)
  if name == current_branch() then
    return true
  end
  local upstream = vim.fn.systemlist({ "git", "rev-parse", "--abbrev-ref", "@{upstream}" })[1]
  return vim.v.shell_error == 0 and name == upstream
end

---@param ref string
---@return boolean
local function ref_exists(ref)
  vim.fn.system({ "git", "rev-parse", "--verify", "--quiet", ref .. "^{commit}" })
  return vim.v.shell_error == 0
end

---The branch a review is compared against: config.branch.base when set,
---else origin/HEAD, main, or master, whichever exists first.
---@return string|nil
local function default_base()
  local configured = config.get().branch.base
  if configured and configured ~= "" then
    return configured
  end
  local origin_head = vim.fn.systemlist({ "git", "symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD" })[1]
  if vim.v.shell_error == 0 and origin_head and ref_exists(origin_head) then
    return origin_head
  end
  for _, name in ipairs({ "main", "master" }) do
    if ref_exists(name) then
      return name
    end
  end
  return nil
end

---Review a branch against a base. With the checked-out branch as target the
---diff is `base...` (merge base vs working tree, so uncommitted work counts);
---with any other branch it's `base...target`, no checkout needed. Drafts are
---kept per branch reviewed.
---@param target? string branch to review; opens the configured picker flow when omitted
---@param base? string direct-invocation base; defaults to config.branch.base, main, or master
---@param opts? { session: boolean|nil } session false: no local review (a PR review's diff)
function M.open_branch(target, base, opts)
  local session = not (opts and opts.session == false)
  local function open(chosen, chosen_base)
    local resolved_base = chosen_base or default_base()
    if not resolved_base then
      vim.notify("No base branch found (set branch.base or create main/master)", vim.log.levels.WARN, { title = "fathom.nvim" })
      return
    end
    if chosen == resolved_base then
      vim.notify("Target and base are both " .. resolved_base, vim.log.levels.WARN, { title = "fathom.nvim" })
      return
    end
    local arg = is_current_branch(chosen) and (resolved_base .. "...") or (resolved_base .. "..." .. chosen)
    open_codediff({ args = { arg }, session = session })
  end

  if target then
    open(target, base)
    return
  end

  local picker = require("fathom.picker")
  picker.open_branches(function(chosen)
    if not chosen then
      return
    end
    if not config.get().branch.pick_base then
      open(chosen)
      return
    end

    picker.open_branches(function(chosen_base)
      if chosen_base then
        open(chosen, chosen_base)
      end
    end, {
      title = "Select base branch",
      exclude = chosen,
      preferred = default_base(),
    })
  end)
end

function M.open()
  open_codediff_with_revisions(nil, nil)
end

function M.open_commits(rev1, rev2)
  if rev1 then
    open_codediff_with_revisions(rev2 and rev1 or (rev1 .. "^"), rev2 or rev1)
    return
  end
  local picker = require("fathom.picker")
  picker.open(function(r1, r2)
    open_codediff_with_revisions(r1, r2)
  end)
end

---Finish the review: the finish screen, a PR's or a local review's (q in
---the diff, :Fathom close). Outside a review, says so.
function M.close()
  local session = drafts.session_active()
  if not session then
    vim.notify("Not in a review", vim.log.levels.WARN, { title = "fathom.nvim" })
    return
  end
  require("fathom.pr").exit(false)
end

---Copy the drafts to the clipboard and show them (C); nothing is cleared.
function M.export()
  drafts.export_clipboard()
end

function M.preview()
  drafts.preview()
end

---Archive the current review and its reviewed marks (:Fathom clear). The
---drafts go to the archive; :Fathom restore brings them back.
function M.clear()
  local reviewed = require("fathom.reviewed")
  local had_marks = reviewed.count() > 0
  local archived, err = drafts.review_archive_current()
  if err then
    vim.notify("Could not archive the review: " .. err, vim.log.levels.WARN, { title = "fathom.nvim" })
    return
  end
  reviewed.clear()
  pcall(function()
    require("fathom.ui.signs").refresh()
  end)
  local message = archived and "All comments archived and cleared"
    or had_marks and "Reviewed marks cleared"
    or "No comments to clear"
  vim.notify(message, vim.log.levels.INFO, { title = "fathom.nvim" })
end

---@return integer drafts in the current review
function M.count()
  return drafts.count()
end

function M.add_note()
  drafts.add_at_cursor("note")
end

function M.add_suggestion()
  drafts.add_at_cursor("suggestion")
end

function M.add_issue()
  drafts.add_at_cursor("issue")
end

function M.add_praise()
  drafts.add_at_cursor("praise")
end

function M.toggle_readonly()
  local cfg = config.get()
  cfg.codediff.readonly = not cfg.codediff.readonly

  local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
  if not ok then
    return
  end

  local tabpage = hooks.get_current_tabpage()
  if not tabpage then
    return
  end

  local orig_buf, mod_buf = lifecycle.get_buffers(tabpage)

  -- Update buffer readonly state
  if orig_buf and vim.api.nvim_buf_is_valid(orig_buf) then
    vim.api.nvim_set_option_value("modifiable", not cfg.codediff.readonly, { buf = orig_buf })
    vim.api.nvim_set_option_value("readonly", cfg.codediff.readonly, { buf = orig_buf })
  end
  if mod_buf and vim.api.nvim_buf_is_valid(mod_buf) then
    vim.api.nvim_set_option_value("modifiable", not cfg.codediff.readonly, { buf = mod_buf })
    vim.api.nvim_set_option_value("readonly", cfg.codediff.readonly, { buf = mod_buf })
  end

  -- Re-setup keymaps with new readonly state
  keymaps.clear_keymaps()
  keymaps.setup_keymaps(tabpage)

  local mode = cfg.codediff.readonly and "readonly" or "edit"
  vim.notify("Switched to " .. mode .. " mode", vim.log.levels.INFO, { title = "fathom.nvim" })
end

return M
