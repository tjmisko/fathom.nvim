local H = dofile("tests/helpers.lua")
local eq = H.eq
local pr = require("review.pr")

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
  eq(pr.parse_spec("tjmisko/review.nvim#18"), { number = 18, slug = "tjmisko/review.nvim" })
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

T["state_root"] = MiniTest.new_set()

T["state_root"]["should name the dir after the remote url like the review script did"] = function()
  local saved = vim.env.XDG_STATE_HOME
  vim.env.XDG_STATE_HOME = "/s"
  eq(pr.state_root("git@github.com:owner/name.git"), "/s/review/git_github.com_owner_name.git")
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

return T
