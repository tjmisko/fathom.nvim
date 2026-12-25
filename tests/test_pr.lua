local H = dofile("tests/helpers.lua")
local eq, neq, expect_match, expect_no_match = H.eq, H.neq, H.expect_match, H.expect_no_match
local pr = require("fathom.pr")

local T = MiniTest.new_set()

T["parse_spec"] = MiniTest.new_set()

T["parse_spec"]["should return nil when there is no argument"] = function()
  eq(pr.parse_spec(nil), nil)
  eq(pr.parse_spec(""), nil)
  eq(pr.parse_spec("  "), nil)
end

T["parse_spec"]["should read a number with or without a hash"] = function()
  eq(pr.parse_spec("18"), { number = 18 })
  eq(pr.parse_spec("#18"), { number = 18 })
  eq(pr.parse_spec(" 18 "), { number = 18 })
end

T["parse_spec"]["should read owner/repo#number"] = function()
  eq(pr.parse_spec("tjmisko/fathom.nvim#18"), { number = 18, slug = "tjmisko/fathom.nvim" })
end

T["parse_spec"]["should return an error for anything else"] = function()
  for _, arg in ipairs({ "open", "18a", "owner/repo", "owner#18", "a/b/c#1", "owner/repo#" }) do
    local spec, err = pr.parse_spec(arg)
    eq(spec, nil)
    eq(type(err), "string")
  end
end

T["slug_of"] = MiniTest.new_set()

T["slug_of"]["should read owner/name from each remote form"] = function()
  eq(pr.slug_of("https://github.com/owner/name.git"), "owner/name")
  eq(pr.slug_of("https://github.com/owner/name"), "owner/name")
  eq(pr.slug_of("https://github.com/owner/name/"), "owner/name")
  eq(pr.slug_of("git@github.com:owner/name.git"), "owner/name")
  eq(pr.slug_of("ssh://git@github.com/owner/name.git"), "owner/name")
end

T["fetch_refspecs"] = MiniTest.new_set()

T["fetch_refspecs"]["should fetch the pr head, the base and a glob of the head branch when names are known"] = function()
  eq(pr.fetch_refspecs("origin", 18, { head = "feat/x", base = "main" }), {
    "+refs/pull/18/head:refs/fathom/origin/pr/18",
    "+refs/heads/main:refs/remotes/origin/main",
    "+refs/heads/feat/x*:refs/remotes/origin/feat/x*",
  })
end

T["fetch_refspecs"]["should fetch only the pr head, never every branch, when names are not known"] = function()
  eq(pr.fetch_refspecs("upstream", 3, nil), { "+refs/pull/3/head:refs/fathom/upstream/pr/3" })
  eq(pr.fetch_refspecs("origin", 3, { head = "", base = "" }), { "+refs/pull/3/head:refs/fathom/origin/pr/3" })
  for _, refspec in ipairs(pr.fetch_refspecs("origin", 3, { head = "", base = "main" })) do
    eq(refspec:find("*", 1, true), nil)
  end
end

T["fetch_refspecs"]["should skip the head branch when it is unknown or the base itself"] = function()
  eq(pr.fetch_refspecs("origin", 1, { head = "", base = "main" }), {
    "+refs/pull/1/head:refs/fathom/origin/pr/1",
    "+refs/heads/main:refs/remotes/origin/main",
  })
  eq(#pr.fetch_refspecs("origin", 1, { head = "main", base = "main" }), 2)
end

T["first_open_wait_ms"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      require("fathom.config").get().pr.first_open_wait_ms = 300
    end,
  },
})

T["first_open_wait_ms"]["should default to 300ms"] = function()
  eq(pr.first_open_wait_ms(), 300)
end

T["first_open_wait_ms"]["should take pr.first_open_wait_ms, including 0"] = function()
  local cfg = require("fathom.config").get()
  cfg.pr.first_open_wait_ms = 50
  eq(pr.first_open_wait_ms(), 50)
  cfg.pr.first_open_wait_ms = 0
  eq(pr.first_open_wait_ms(), 0)
end

T["first_open_wait_ms"]["should fall back to the default for a value that is not a usable wait"] = function()
  local cfg = require("fathom.config").get()
  for _, value in ipairs({ -1, "300", 0 / 0, true }) do
    cfg.pr.first_open_wait_ms = value
    eq(pr.first_open_wait_ms(), pr.FIRST_OPEN_WAIT_MS)
  end
  cfg.pr.first_open_wait_ms = math.huge
  eq(pr.first_open_wait_ms(), pr.FETCH_TIMEOUT_MS)
end

T["refresh_wait"] = MiniTest.new_set()

-- Run _refresh_wait in a coroutine; returns a record filled when it returns.
local function refresh_wait_start(refresh, ms)
  local record = { returned = false }
  coroutine.wrap(function()
    record.started = vim.uv.hrtime()
    record.landed = pr._refresh_wait(refresh, ms)
    record.ms = (vim.uv.hrtime() - record.started) / 1e6
    record.returned = true
  end)()
  return record
end

T["refresh_wait"]["should return at once when the refresh already landed"] = function()
  local record = refresh_wait_start({ done = true }, 5000)
  eq(record.returned, true)
  eq(record.landed, true)
end

T["refresh_wait"]["should return as soon as the refresh lands, before the wait is up"] = function()
  local refresh = { done = false }
  local record = refresh_wait_start(refresh, 5000)
  eq(record.returned, false)
  vim.defer_fn(function()
    refresh.done = true
    refresh.on_done()
  end, 20)
  vim.wait(2000, function()
    return record.returned
  end, 5)
  eq(record.landed, true)
  eq(record.ms < 1000, true)
  -- The open sets its own on_done afterwards.
  eq(refresh.on_done, nil)
end

T["refresh_wait"]["should give up after the wait when gh does not answer"] = function()
  local refresh = { done = false }
  local record = refresh_wait_start(refresh, 40)
  vim.wait(2000, function()
    return record.returned
  end, 5)
  eq(record.landed, false)
  eq(record.ms >= 35, true)
  eq(refresh.on_done, nil)
  -- A late answer after giving up resumes nothing.
  refresh.done = true
  eq(refresh.on_done, nil)
end

T["refresh_wait"]["should not wait at all when the wait is 0"] = function()
  local record = refresh_wait_start({ done = false }, 0)
  eq(record.returned, true)
  eq(record.landed, false)
end

T["refresh_wait"]["should keep the main loop running while it waits"] = function()
  local refresh = { done = false }
  local record = refresh_wait_start(refresh, 200)
  local ticked = false
  vim.schedule(function()
    ticked = true
  end)
  vim.wait(100, function()
    return ticked
  end, 5)
  eq(ticked, true)
  eq(record.returned, false)
  vim.wait(2000, function()
    return record.returned
  end, 5)
end

T["state_root"] = MiniTest.new_set()

T["state_root"]["should name the dir after the remote url like the review script did"] = function()
  local saved = vim.env.XDG_STATE_HOME
  vim.env.XDG_STATE_HOME = "/s"
  eq(pr.state_root("git@github.com:owner/name.git"), "/s/fathom/git_github.com_owner_name.git")
  vim.env.XDG_STATE_HOME = saved
end

-- A fake /proc: { [pid] = { comm, cwd, ppid } }.
local function fake_proc(procs)
  local dir = vim.fn.tempname()
  for pid, p in pairs(procs) do
    local pdir = dir .. "/" .. pid
    vim.fn.mkdir(pdir, "p")
    vim.fn.writefile({ p.comm }, pdir .. "/comm")
    vim.fn.writefile({ string.format("%d (%s) S %d 1 1", pid, p.comm, p.ppid or 1) }, pdir .. "/stat")
    if p.cwd then
      vim.uv.fs_symlink(p.cwd, pdir .. "/cwd")
    end
  end
  return dir
end

T["agent_running"] = MiniTest.new_set()

T["agent_running"]["should be true when a claude process runs in the dir or below it"] = function()
  local wt = vim.uv.fs_realpath(vim.fn.tempname()) or vim.fn.tempname()
  vim.fn.mkdir(wt .. "/sub", "p")
  wt = vim.uv.fs_realpath(wt)
  eq(pr.agent_running(wt, fake_proc({ [40] = { comm = "claude", cwd = wt } }), {}), true)
  eq(pr.agent_running(wt, fake_proc({ [40] = { comm = "claude", cwd = wt .. "/sub" } }), {}), true)
end

T["agent_running"]["should ignore other dirs, sibling prefixes and other programs"] = function()
  local wt = vim.fn.tempname()
  vim.fn.mkdir(wt, "p")
  wt = vim.uv.fs_realpath(wt)
  local proc = fake_proc({
    [40] = { comm = "claude", cwd = "/elsewhere" },
    [41] = { comm = "claude", cwd = wt .. "-other" },
    [42] = { comm = "bash", cwd = wt },
  })
  eq(pr.agent_running(wt, proc, {}), false)
end

T["agent_running"]["should skip a claude process that started this Neovim"] = function()
  local wt = vim.fn.tempname()
  vim.fn.mkdir(wt, "p")
  wt = vim.uv.fs_realpath(wt)
  local proc = fake_proc({
    [40] = { comm = "claude", cwd = wt, ppid = 10 },
    [50] = { comm = "nvim", cwd = wt, ppid = 40 },
  })
  local skip = pr.ancestors(proc, 50)
  eq(skip[40], true)
  eq(pr.agent_running(wt, proc, skip), false)
end

T["ancestors"] = MiniTest.new_set()

T["ancestors"]["should stop at a missing process or a loop"] = function()
  eq(pr.ancestors(fake_proc({ [50] = { comm = "nvim", ppid = 40 } }), 50), { [50] = true, [40] = true })
  local looped = pr.ancestors(fake_proc({ [50] = { comm = "a", ppid = 60 }, [60] = { comm = "b", ppid = 50 } }), 50)
  eq(looped, { [50] = true, [60] = true })
end

T["ancestors"]["should read a parent when the command name has spaces and parens"] = function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir .. "/50", "p")
  vim.fn.writefile({ "50 (a (b) c) S 40 1 1" }, dir .. "/50/stat")
  eq(pr.ancestors(dir, 50)[40], true)
end

-- The spinner shown while gh and git run.
local progress = pr._progress

local function floats()
  return vim.tbl_filter(function(win)
    return vim.api.nvim_win_get_config(win).relative ~= ""
  end, vim.api.nvim_list_wins())
end

local function spinner_lines()
  return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(progress.win()), 0, -1, false)
end

local function idle(ms)
  vim.wait(ms, function() return false end)
end

T["progress"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      progress.stop()
    end,
  },
})

T["progress"]["should show one line in one window however often the step changes"] = function()
  progress.set("Review #7: reading the pull request…")
  progress.set("Review #7: fetching…")
  progress.set("Review #7: finding the checkout…")
  eq(#floats(), 1)
  local lines = spinner_lines()
  eq(#lines, 1)
  expect_match(lines[1], "finding the checkout", true)
  eq(lines[1]:find("fetching", 1, true), nil)
end

T["progress"]["should keep animating on a single line"] = function()
  progress.set("Review #7: fetching…")
  local first = spinner_lines()[1]
  idle(350)
  eq(#floats(), 1)
  local lines = spinner_lines()
  eq(#lines, 1)
  neq(lines[1], first)
  expect_match(lines[1], "Review #7: fetching…", true)
end

T["progress"]["should write nothing to the message area"] = function()
  local echoed = 0
  local real_echo = vim.api.nvim_echo
  vim.api.nvim_echo = function(...)
    echoed = echoed + 1
    return real_echo(...)
  end
  local ok, err = pcall(function()
    progress.set("Review #7: fetching…")
    idle(250)
    progress.stop()
  end)
  vim.api.nvim_echo = real_echo
  assert(ok, err)
  eq(echoed, 0)
end

T["progress"]["should leave nothing on screen when it stops"] = function()
  progress.set("Review #7: fetching…")
  progress.stop()
  eq(#floats(), 0)
  eq(progress.win(), nil)
  idle(250) -- a tick already queued must not bring it back
  eq(#floats(), 0)
end

T["progress"]["should neither take focus nor accept it"] = function()
  local win = vim.api.nvim_get_current_win()
  progress.set("Review #7: fetching…")
  eq(vim.api.nvim_get_current_win(), win)
  eq(vim.api.nvim_win_get_config(progress.win()).focusable, false)
end

T["progress"]["should not fail when stopped twice or before it started"] = function()
  progress.stop()
  progress.set("a")
  progress.stop()
  progress.stop()
  eq(#floats(), 0)
end

T["progress"]["should come back when something else closed its window"] = function()
  progress.set("Review #7: fetching…")
  vim.api.nvim_win_close(progress.win(), true)
  progress.set("Review #7: finding the checkout…")
  eq(#floats(), 1)
  expect_match(spinner_lines()[1], "finding the checkout", true)
end

T["progress"]["should fit a screen narrower than the text"] = function()
  local columns = vim.o.columns
  vim.o.columns = 20
  local ok, err = pcall(progress.set, string.rep("x", 200))
  local width = ok and vim.api.nvim_win_get_width(progress.win())
  vim.o.columns = columns
  assert(ok, err)
  eq(width <= 20, true)
end

T["counts"] = MiniTest.new_set()

local function state_with(files)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  for name, data in pairs(files) do
    vim.fn.writefile({ vim.json.encode(data) }, dir .. "/" .. name)
  end
  return dir
end

---Core roots in a temp dir for one case; returns a function that restores them.
local function core_roots_temp()
  local core_storage = require("fathom.core.storage")
  local root = vim.fn.tempname()
  core_storage.roots_set(root .. "/data", root .. "/cache")
  return function()
    core_storage.roots_set(nil, nil)
    vim.fn.delete(root, "rf")
  end
end

T["counts"]["should count the drafts of the review file and the reviewed marks beside it"] = function()
  local restore = core_roots_temp()
  local core_review = require("fathom.core.review")
  local core_storage = require("fathom.core.storage")
  local review = assert(core_review.review_new({ repo = "o/r", pr = 3, commit = "abc" }))
  for _, body in ipairs({ "one", "two", "three" }) do
    assert(core_review.review_draft_add(review, { anchor = { path = "a.txt", side = "RIGHT", line = 1 }, body = body }))
  end
  assert(core_review.review_save(review))
  local marks = core_storage.review_pr_path("o/r", 3):gsub("%.json$", ".reviewed.json")
  assert(core_storage.json_write(marks, { marks = { ["x y a.txt"] = 1 } }, 1))
  local ok, err = pcall(function()
    eq(pr.counts("o/r", 3, state_with({})), { comments = 3, reviewed = 1, edits = 0 })
  end)
  restore()
  assert(ok, err)
end

T["counts"]["should ignore the comment store an earlier fathom left in the state dir"] = function()
  local restore = core_roots_temp()
  local dir = state_with({
    ["comments.json"] = { ["a.txt"] = { { text = "one" } } },
    ["reviewed.json"] = { ["a.txt"] = true },
  })
  local ok, err = pcall(function()
    eq(pr.counts("o/r", 3, dir), { comments = 0, reviewed = 0, edits = 0 })
  end)
  restore()
  assert(ok, err)
end

T["counts"]["should count nothing when the review file is damaged or the repo is not owner/name"] = function()
  local restore = core_roots_temp()
  local path = require("fathom.core.storage").review_pr_path("o/r", 4)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile({ "{" }, path)
  local ok, err = pcall(function()
    eq(pr.counts("o/r", 4, state_with({})), { comments = 0, reviewed = 0, edits = 0 })
    eq(pr.counts("weird", 4, state_with({})), { comments = 0, reviewed = 0, edits = 0 })
  end)
  restore()
  assert(ok, err)
  eq(vim.fn.filereadable(path), 0) -- the temp root is gone, nothing else touched it
end

T["moved_message"] = MiniTest.new_set()

local PINNED = "a1b2c3d4e5f6"
local NEW = "f6e5d4c3b2a1"

T["moved_message"]["should say how many commits the head moved and how to move the review"] = function()
  eq(pr.moved_message(18, { oid = NEW, count = 2, rewritten = false }, PINNED, "<leader>vf"),
    "#18 moved 2 commits ahead; <leader>vf or :Fathom forward moves the review to it, or keep reviewing a1b2c3d")
end

T["moved_message"]["should use the singular for one commit and name only the command without a key"] = function()
  eq(pr.moved_message(7, { oid = NEW, count = 1, rewritten = false }, PINNED, nil),
    "#7 moved 1 commit ahead; :Fathom forward moves the review to it, or keep reviewing a1b2c3d")
end

T["moved_message"]["should offer plain forward when the head was rewritten and the worktree has no commits of its own"] = function()
  eq(pr.moved_message(7, { oid = NEW, count = 3, rewritten = true, own = false }, PINNED, "<leader>vf"),
    "#7 was rewritten (now f6e5d4c); <leader>vf or :Fathom forward moves the review to it, or keep reviewing a1b2c3d")
  expect_no_match(pr.moved_message(7, { oid = NEW, rewritten = true }, PINNED, nil), "force")
end

T["moved_message"]["should offer only force when the head was rewritten and the worktree has commits of its own"] = function()
  local message = pr.moved_message(7, { oid = NEW, count = 3, rewritten = true, own = true }, PINNED, "<leader>vf")
  eq(message, "#7 was rewritten (now f6e5d4c) and the worktree has commits of its own; :Fathom forward force moves the review to it and takes them off the branch, or keep reviewing a1b2c3d")
  expect_no_match(message, "<leader>vf", true)
end

T["moved_message"]["should ignore own commits when the head only moved ahead"] = function()
  eq(pr.moved_message(7, { oid = NEW, count = 1, rewritten = false, own = true }, PINNED, nil),
    "#7 moved 1 commit ahead; :Fathom forward moves the review to it, or keep reviewing a1b2c3d")
end

T["moved_message"]["should name the new commit when the count is unknown"] = function()
  expect_match(pr.moved_message(7, { oid = NEW, rewritten = false }, PINNED, nil), "^#7 moved to f6e5d4c;")
end

T["restore_items"] = MiniTest.new_set()

T["restore_items"]["should label this pr's deleted drafts and archived reviews, newest first"] = function()
  local core_storage = require("fathom.core.storage")
  local core_review = require("fathom.core.review")
  local root = vim.fn.tempname()
  core_storage.roots_set(root .. "/data", root .. "/cache")
  local ok, err = pcall(function()
    local stamp = os.time({ year = 2026, month = 12, day = 11, hour = 9, min = 30, sec = 0 })
    local review = assert(core_review.review_new({ repo = "o/r", pr = 1, commit = "A" }, stamp))
    local draft = assert(core_review.review_draft_add(review, { type = "issue", body = "Wrong here\nmore", anchor = { path = "a.lua", side = "LEFT", line = 4 } }))
    local reply = assert(core_review.review_draft_add(review, { body = "agreed", reply_to = "PRRT_1" }))
    assert(core_review.review_draft_archive(review, draft, stamp))
    assert(core_review.review_draft_archive(review, reply, stamp + 60))
    review.updated = stamp - 60
    assert(core_review.review_archive(review, stamp - 60))
    -- Another PR whose number starts the same, and a damaged file: left out.
    assert(core_review.review_archive(assert(core_review.review_new({ repo = "o/r", pr = 18, commit = "A" })), stamp))
    vim.fn.writefile({ "{" }, core_storage.archive_dir("o/r") .. "/pr-1-draft-20261211-100000.json")
    local labels = vim.tbl_map(function(item) return item.label end, pr.restore_items("o/r", 1))
    eq(labels, {
      "note reply - agreed (deleted " .. os.date("%Y-%m-%d %H:%M", stamp + 60) .. ")",
      "issue a.lua:~4 - Wrong here (deleted " .. os.date("%Y-%m-%d %H:%M", stamp) .. ")",
      "review, 2 drafts (archived " .. os.date("%Y-%m-%d %H:%M", stamp - 60) .. ")",
    })
    eq(pr.restore_items("o/r", 2), {})
    eq(pr.restore_items("bad", 1), {})
  end)
  core_storage.roots_set(nil, nil)
  vim.fn.delete(root, "rf")
  if not ok then
    error(err, 0)
  end
end

T["restore_items"]["should list a local review's archive by its file stem, not a branch whose name starts the same"] = function()
  local core_storage = require("fathom.core.storage")
  local core_review = require("fathom.core.review")
  local root = vim.fn.tempname()
  core_storage.roots_set(root .. "/data", root .. "/cache")
  local ok, err = pcall(function()
    local slug = "local/app-1234abcd"
    local main = assert(core_review.review_new({ repo = slug, branch = "main", commit = "WORKTREE" }))
    local draft = assert(core_review.review_draft_add(main, { body = "on main", anchor = { path = "a.lua", side = "RIGHT", line = 2 } }))
    assert(core_review.review_draft_archive(main, draft))
    local other = assert(core_review.review_new({ repo = slug, branch = "main-x", commit = "WORKTREE" }))
    local other_draft = assert(core_review.review_draft_add(other, { body = "on main-x", anchor = { path = "a.lua", side = "RIGHT", line = 2 } }))
    assert(core_review.review_draft_archive(other, other_draft))
    local labels = vim.tbl_map(function(item) return item.label end, pr.restore_items(slug, "local-main"))
    eq(#labels, 1)
    expect_match(labels[1], "^note a%.lua:2 %- on main %(deleted ")
    eq(#pr.restore_items(slug, "local-main-x"), 1)
    eq(pr.restore_items(slug, ""), {})
    eq(pr.restore_items(slug, nil), {})
  end)
  core_storage.roots_set(nil, nil)
  vim.fn.delete(root, "rf")
  if not ok then
    error(err, 0)
  end
end

T["forward"] = MiniTest.new_set()

T["forward"]["should refuse outside a review and with an unknown option"] = function()
  local notes = {}
  local notify = vim.notify
  vim.notify = function(msg) table.insert(notes, msg) end
  local session = pr.session
  pr.session = nil
  pr.forward()
  pr.draft_move()
  pr.session = { number = 7 }
  pr.forward("sideways")
  pr.draft_move()
  pr.session = session
  vim.notify = notify
  eq(notes, {
    "Not in a pull request review",
    "Not in a review",
    "Unknown forward option: sideways (try :Fathom forward force)",
    "Nothing to move: press <leader>m on a draft on the finish screen first",
  })
end

T["refresh"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      pr.session = nil
      require("fathom.github").runner_set(nil)
    end,
  },
})

T["refresh"]["should start one pull at a time and record when it lands or why it failed"] = function()
  local github = require("fathom.github")
  local answers = {}
  github.runner_set(function(_, _, on_exit)
    table.insert(answers, on_exit)
    return {}
  end)
  -- With a cached snapshot a failed pull is shown in the overview, not notified.
  local session = { number = 7, repo = { slug = "o/r", remote = "origin", root = "/nonexistent" }, pr_oid = "x", snapshot = { head_oid = "x" } }
  pr.session = session
  eq(pr.refresh(session), true)
  eq(session.refresh_running, true)
  eq(pr.refresh(session), false)
  eq(#answers, 1)
  answers[1]({ code = 1, stdout = "", stderr = "HTTP 502" })
  vim.wait(500, function()
    return not session.refresh_running
  end, 5)
  eq(session.refresh_running, false)
  expect_match(session.refresh_error, "HTTP 502", true)
  eq(session.refreshed_at, nil)
end

T["refresh"]["should not start for a session that is no longer the current one"] = function()
  local session = { number = 7, repo = { slug = "o/r" } }
  pr.session = nil
  eq(pr.refresh(session), false)
  eq(session.refresh_running, nil)
end

T["pull"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      pr.session = nil
      require("fathom.github").runner_set(nil)
    end,
  },
})

---Run `fn` with vim.notify recorded; returns the messages.
---@param fn fun()
---@return string[]
local function notes_of(fn)
  local notes = {}
  local notify = vim.notify
  vim.notify = function(msg) table.insert(notes, msg) end
  local ok, err = pcall(fn)
  vim.notify = notify
  if not ok then
    error(err)
  end
  return notes
end

---A PR session with a cached snapshot; gh's answers are queued in `answers`.
local function pull_session_start(answers)
  require("fathom.github").runner_set(function(_, _, on_exit)
    table.insert(answers, on_exit)
    return {}
  end)
  local session = { number = 7, repo = { slug = "o/r", remote = "origin", root = "/nonexistent" }, pr_oid = "x", snapshot = { head_oid = "x" } }
  pr.session = session
  return session
end

T["pull"]["should refuse and start nothing when no pull request review is open"] = function()
  local answers = {}
  require("fathom.github").runner_set(function(_, _, on_exit)
    table.insert(answers, on_exit)
    return {}
  end)
  pr.session = nil
  local started
  local notes = notes_of(function()
    started = pr.pull()
  end)
  eq(started, false)
  eq(notes, { "Not in a pull request review" })
  eq(#answers, 0)
end

T["pull"]["should say why when the pull fails even with a cached snapshot"] = function()
  local answers = {}
  local session = pull_session_start(answers)
  local notes = notes_of(function()
    eq(pr.pull(), true)
    eq(session.refresh_running, true)
    eq(#answers, 1)
    answers[1]({ code = 1, stdout = "", stderr = "HTTP 502" })
    vim.wait(500, function()
      return not session.refresh_running
    end, 5)
  end)
  eq(#notes, 1)
  expect_match(notes[1], "^Could not pull #7: .*HTTP 502")
  expect_match(session.refresh_error, "HTTP 502", true)
  eq(session.pull_report, nil)
end

T["pull"]["should say the pull landed and record the snapshot when GitHub answers"] = function()
  local github = require("fathom.github")
  local real_pull = github.pull
  local landed
  github.pull = function(_, _, _, callback)
    landed = callback
  end
  local session = pull_session_start({})
  local notes = notes_of(function()
    eq(pr.pull(), true)
    landed(nil, { head_oid = "x", base = "", head = "", title = "New title", body = "" })
    vim.wait(500, function()
      return not session.refresh_running
    end, 5)
  end)
  github.pull = real_pull
  eq(notes, { "Pulled #7 from GitHub" })
  eq(session.title, "New title")
  eq(type(session.refreshed_at), "number")
end

T["pull"]["should report the pull already running and not start a second when pulled twice"] = function()
  local answers = {}
  local session = pull_session_start(answers)
  local notes = notes_of(function()
    eq(pr.pull(), true)
    eq(pr.pull(), true)
    eq(#answers, 1)
    answers[1]({ code = 1, stdout = "", stderr = "timeout" })
    vim.wait(500, function()
      return not session.refresh_running
    end, 5)
  end)
  eq(#notes, 1)
  expect_match(notes[1], "^Could not pull #7")
end

T["pull"]["should stay quiet on a background refresh with a snapshot when :Fathom pull was not run"] = function()
  local answers = {}
  local session = pull_session_start(answers)
  local notes = notes_of(function()
    eq(pr.refresh(session), true)
    answers[1]({ code = 1, stdout = "", stderr = "HTTP 502" })
    vim.wait(500, function()
      return not session.refresh_running
    end, 5)
  end)
  eq(notes, {})
end

T["host_of"] = MiniTest.new_set()

T["host_of"]["should read the host from each remote form, and none from a path"] = function()
  local cases = {
    ["https://github.com/o/r.git"] = { "github.com", false },
    ["https://user:p@ss@GHE.corp.example:8443/o/r"] = { "ghe.corp.example", false },
    ["git@ghe.corp.example:o/r.git"] = { "ghe.corp.example", true },
    ["ssh://git@ghe.corp.example:2222/o/r.git"] = { "ghe.corp.example", true },
    ["github-work:o/r"] = { "github-work", true },
    ["/srv/git/o/r.git"] = { nil, false },
    ["../o/r"] = { nil, false },
    ["file:///srv/o/r.git"] = { nil, false },
    ["-oProxyCommand=x:o/r"] = { nil, false },
  }
  for url, want in pairs(cases) do
    eq({ pr.host_of(url) }, want)
  end
end

return T
