-- make bench: time :Fathom to the diff on screen, on a local fixture
-- repository, for a cached PR and for a first open (no worktree, no cache,
-- PR ref never fetched) with gh stubbed to hang, and for a first open with
-- gh answering at once. Each run is a fresh child Neovim, as `review 7` from
-- the shell would be. A first open with gh hanging includes the wait for gh
-- (pr.first_open_wait_ms).
--
-- Timing is measured, not asserted: this prints the times and a SLOW warning
-- when the cached open misses its target, and never fails.

local TARGET_CACHED_MS = 100
local RUNS_CACHED = 5
local RUNS_FIRST = 3

local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local saved_path = vim.env.PATH
local sandbox = E.sandbox()

-- Hangs until its fixture dir is deleted, so no stub outlives the bench.
local GH = [[#!/usr/bin/env bash
dir=$(dirname "$0")/..
while [ -d "$dir" ]; do sleep 0.2; done
]]

-- Answers the PR query at once.
local GH_ANSWERS = [[#!/usr/bin/env bash
cat <<'JSON'
{"data":{"rateLimit":{"cost":1,"remaining":4999},"repository":{"pullRequest":{"id":"PR_7","title":"Bench","body":"","headRefOid":"0000000000000000000000000000000000000007","baseRefOid":"0000000000000000000000000000000000000000","headRefName":"feature","baseRefName":"main","state":"OPEN","author":{"login":"a"}}}}}
JSON
]]

local function out(line)
  io.stdout:write(line .. "\n")
  io.stdout:flush()
end

---origin with main and feature, PR 7 on feature; repo is a clone on main.
---@param gh string|nil the gh stub; default hangs
---@return { dir: string, origin: string, repo: string }
local function fixture(gh)
  local dir = E.tempdir()
  vim.fn.mkdir(dir .. "/bin", "p")
  vim.fn.writefile(vim.split(gh or GH, "\n"), dir .. "/bin/gh")
  vim.fn.setfperm(dir .. "/bin/gh", "rwxr-xr-x")
  local origin = dir .. "/origin.git"
  vim.fn.system({ "git", "init", "-q", "--bare", origin })
  local seed = dir .. "/seed"
  vim.fn.mkdir(seed, "p")
  E.git(seed, "init", "-q", "--initial-branch=main")
  local lines = {}
  for i = 1, 200 do
    lines[i] = "line " .. i
  end
  vim.fn.writefile(lines, seed .. "/a.txt")
  E.git(seed, "add", ".")
  E.git(seed, "commit", "-q", "-m", "base")
  E.git(seed, "checkout", "-q", "-b", "feature")
  lines[100] = "changed"
  vim.fn.writefile(lines, seed .. "/a.txt")
  E.git(seed, "commit", "-q", "-am", "feature")
  E.git(seed, "push", "-q", origin, "main", "feature")
  E.git(origin, "update-ref", "refs/pull/7/head", "refs/heads/feature")
  local repo = dir .. "/repo"
  vim.fn.system({ "git", "clone", "-q", origin, repo })
  return { dir = dir, origin = origin, repo = repo }
end

-- In the child: start a 1ms poll for the diff on screen, then :Fathom 7.
local MEASURE = [[
  local function lines(buf)
    return buf and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_line_count(buf) or 0
  end
  local function diff_on_screen()
    local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
    if not ok then return false end
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      local original, modified = lifecycle.get_buffers(tab)
      if lines(original) > 1 and lines(modified) > 1 and vim.fn.bufwinid(modified) ~= -1 then
        return true
      end
    end
    return false
  end
  _G.bench = { started = vim.uv.hrtime() }
  local timer = vim.uv.new_timer()
  timer:start(1, 1, vim.schedule_wrap(function()
    if _G.bench.drawn or not diff_on_screen() then return end
    _G.bench.drawn = vim.uv.hrtime()
    timer:stop()
  end))
  vim.cmd("Fathom 7")
]]

---One run in a fresh child; ms from :Fathom to the diff, nil on timeout.
---@param repo string
---@param before fun()|nil runs in the child before timing starts
---@return number|nil
local function time_open(repo, before)
  E.restart(repo)
  child.lua([[vim.notify = function() end]])
  if before then
    before()
  end
  child.lua(MEASURE)
  local deadline = vim.uv.now() + 20000
  while vim.uv.now() < deadline do
    local drawn = child.lua_get([[_G.bench.drawn and (_G.bench.drawn - _G.bench.started) / 1e6 or false]])
    if drawn then
      return drawn
    end
    vim.uv.sleep(10)
  end
  return nil
end

---@param times number[]
---@return number|nil median
local function median(times)
  if #times == 0 then
    return nil
  end
  local sorted = vim.deepcopy(times)
  table.sort(sorted)
  return sorted[math.ceil(#sorted / 2)]
end

---@param label string
---@param times number[]
---@param runs integer
---@return number|nil
local function report(label, times, runs)
  local each = vim.tbl_map(function(t)
    return string.format("%.0f", t)
  end, times)
  local m = median(times)
  if not m then
    out(string.format("  %-15s no run drew the diff (%d tried)", label, runs))
    return nil
  end
  out(string.format("  %-15s median %4.0fms  min %4.0fms  runs: %s%s", label, m, math.min(unpack(times)), table.concat(each, " "),
    #times < runs and string.format("  (%d timed out)", runs - #times) or ""))
  return m
end

local function bench_cached()
  local f = fixture()
  vim.env.PATH = f.dir .. "/bin:" .. saved_path
  -- A previous open left the worktree, the PR ref and the cache behind.
  E.git(f.repo, "fetch", "-q", "origin", "+refs/pull/7/head:refs/remotes/origin/pr/7")
  E.git(f.repo, "worktree", "add", "-q", f.dir .. "/repo-feature", "-b", "feature", "origin/pr/7")
  local slug = require("fathom.pr").slug_of(f.origin)
  local times = {}
  for _ = 1, RUNS_CACHED do
    local ms = time_open(f.repo, function()
      child.lua([[
        assert(require("fathom.core.cache").cache_replace(..., 7, {
          head_oid = "cafe", title = "Bench", base = "main", head = "feature",
        }))
      ]], { slug })
    end)
    if ms then
      table.insert(times, ms)
    end
    child.stop()
  end
  vim.fn.delete(f.dir, "rf")
  return times
end

---@param gh string|nil
local function bench_first(gh)
  local times = {}
  for _ = 1, RUNS_FIRST do
    local f = fixture(gh)
    vim.env.PATH = f.dir .. "/bin:" .. saved_path
    local ms = time_open(f.repo)
    if ms then
      table.insert(times, ms)
    end
    child.stop()
    vim.fn.delete(f.dir, "rf")
  end
  return times
end

local ok, err = pcall(function()
  out("fathom bench: :Fathom 7 to the diff on screen, local fixture repo")
  local cached = report("cached open", bench_cached(), RUNS_CACHED)
  report("first, gh hangs", bench_first(), RUNS_FIRST)
  report("first, gh ok", bench_first(GH_ANSWERS), RUNS_FIRST)
  if cached and cached > TARGET_CACHED_MS then
    out(string.format("SLOW: the cached open took %.0fms, over the %dms target", cached, TARGET_CACHED_MS))
  end
end)
if not ok then
  out("fathom bench: could not run: " .. tostring(err))
end
pcall(child.stop)
vim.env.PATH = saved_path
vim.fn.delete(sandbox, "rf")
