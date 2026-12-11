local H = dofile("tests/helpers.lua")
local eq, neq, expect_match = H.eq, H.neq, H.expect_match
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
    "+refs/pull/18/head:refs/remotes/origin/pr/18",
    "+refs/heads/main:refs/remotes/origin/main",
    "+refs/heads/feat/x*:refs/remotes/origin/feat/x*",
  })
end

T["fetch_refspecs"]["should fetch the pr head and every branch when names are not known"] = function()
  eq(pr.fetch_refspecs("upstream", 3, nil), {
    "+refs/pull/3/head:refs/remotes/upstream/pr/3",
    "+refs/heads/*:refs/remotes/upstream/*",
  })
end

T["fetch_refspecs"]["should skip the head branch when it is unknown or the base itself"] = function()
  eq(pr.fetch_refspecs("origin", 1, { head = "", base = "main" }), {
    "+refs/pull/1/head:refs/remotes/origin/pr/1",
    "+refs/heads/main:refs/remotes/origin/main",
  })
  eq(#pr.fetch_refspecs("origin", 1, { head = "main", base = "main" }), 2)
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

T["counts"]["should count the comments of every file in comments.json"] = function()
  local dir = state_with({
    ["comments.json"] = { ["a.txt"] = { { text = "one" }, { text = "two" } }, ["b.txt"] = { { text = "three" } } },
    ["reviewed.json"] = { ["a.txt"] = true },
  })
  eq(pr.counts(dir), { comments = 3, reviewed = 1, edits = 0 })
end

T["counts"]["should count nothing when the state dir is empty or malformed"] = function()
  eq(pr.counts(state_with({})), { comments = 0, reviewed = 0, edits = 0 })
  eq(pr.counts(state_with({ ["comments.json"] = "not a table" })).comments, 0)
  eq(pr.counts(state_with({ ["comments.json"] = { ["a.txt"] = "not a list" } })).comments, 0)
end

return T
