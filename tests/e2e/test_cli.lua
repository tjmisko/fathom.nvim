-- `nvim -l lua/fathom/cli.lua prefetch <pr>`, run as a real process on a
-- fixture repository with gh stubbed.
local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match

local CLI = vim.fn.getcwd() .. "/lua/fathom/cli.lua"

local T_DIR, origin, repo

local GH = [[#!/usr/bin/env bash
dir=$(dirname "$0")/..
case "$1 $2" in
  "api graphql")
    [ -f "$dir/gh.fail" ] && { echo "gh: offline" >&2; exit 1; }
    cat "$dir/graphql.json" ;;
  *) echo "unexpected gh $*" >&2; exit 1 ;;
esac
]]

local function git(dir, ...)
  local cmd = { "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", ... }
  local out = vim.fn.system(cmd)
  assert(vim.v.shell_error == 0, table.concat(cmd, " ") .. "\n" .. out)
  return out
end

local function setup_repos()
  T_DIR = vim.uv.fs_realpath(vim.fn.tempname()) or vim.fn.tempname()
  vim.fn.mkdir(T_DIR .. "/bin", "p")
  T_DIR = vim.uv.fs_realpath(T_DIR)
  vim.fn.writefile(vim.split(GH, "\n"), T_DIR .. "/bin/gh")
  vim.fn.setfperm(T_DIR .. "/bin/gh", "rwxr-xr-x")
  -- GitHub says the head branch is "topic", which is also on the remote.
  vim.fn.writefile({
    vim.json.encode({
      data = {
        rateLimit = { cost = 1, remaining = 1 },
        repository = {
          pullRequest = { headRefOid = "abc", title = "Topic", headRefName = "topic", baseRefName = "main", body = "" },
        },
      },
    }),
  }, T_DIR .. "/graphql.json")
  origin = T_DIR .. "/origin.git"
  vim.fn.system({ "git", "init", "-q", "--bare", origin })
  local seed = T_DIR .. "/seed"
  vim.fn.system({ "git", "init", "-q", "--initial-branch=main", seed })
  vim.fn.writefile({ "one" }, seed .. "/a.txt")
  git(seed, "add", ".")
  git(seed, "commit", "-q", "-m", "base")
  git(seed, "checkout", "-q", "-b", "topic")
  vim.fn.writefile({ "two" }, seed .. "/a.txt")
  git(seed, "commit", "-q", "-am", "topic")
  git(seed, "push", "-q", origin, "main", "topic")
  git(origin, "update-ref", "refs/pull/5/head", "refs/heads/topic")
  repo = T_DIR .. "/repo"
  vim.fn.system({ "git", "clone", "-q", origin, repo })
end

---@return vim.SystemCompleted
local function cli(...)
  local env = {
    PATH = T_DIR .. "/bin:" .. vim.env.PATH,
    XDG_DATA_HOME = T_DIR .. "/xdg/data",
    XDG_STATE_HOME = T_DIR .. "/xdg/state",
    XDG_CACHE_HOME = T_DIR .. "/xdg/cache",
    XDG_CONFIG_HOME = T_DIR .. "/xdg/config",
  }
  return vim.system({ "nvim", "--clean", "-l", CLI, ... }, { cwd = repo, env = env, text = true }):wait(60000)
end

local function cache_file()
  local slug = require("fathom.pr").slug_of(origin):gsub("/", "%%2F")
  return T_DIR .. "/xdg/cache/nvim/fathom/" .. slug .. "/pr-5.json"
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = setup_repos,
    post_case = function()
      vim.fn.delete(T_DIR, "rf")
    end,
  },
})

T["prefetch"] = MiniTest.new_set()

T["prefetch"]["should fetch, create the worktree and write the cache"] = function()
  local result = cli("prefetch", "5")
  eq(result.stderr, "")
  eq(result.code, 0)
  local wt = T_DIR .. "/repo-topic"
  eq(vim.trim(result.stdout), wt)
  eq(vim.trim(git(wt, "branch", "--show-current")), "topic")
  eq(vim.trim(git(wt, "rev-parse", "--abbrev-ref", "@{u}")), "origin/topic")
  eq(vim.trim(git(repo, "rev-parse", "origin/pr/5")), vim.trim(git(origin, "rev-parse", "topic")))
  local cached = vim.json.decode(table.concat(vim.fn.readfile(cache_file()), "\n"))
  eq(cached.title, "Topic")
  eq(cached.head, "topic")
end

T["prefetch"]["should reuse the worktree on a second run"] = function()
  eq(cli("prefetch", "#5").code, 0)
  local result = cli("prefetch", "#5")
  eq(result.code, 0)
  eq(vim.trim(result.stdout), T_DIR .. "/repo-topic")
  eq(#vim.split(vim.trim(git(repo, "worktree", "list")), "\n"), 2)
end

T["prefetch"]["should still make the worktree and exit 1 when gh fails"] = function()
  vim.fn.writefile({}, T_DIR .. "/gh.fail")
  local result = cli("prefetch", "5")
  eq(result.code, 1)
  expect_match(result.stderr, "cache not refreshed: gh api graphql failed: gh: offline")
  eq(vim.trim(result.stdout), T_DIR .. "/repo-topic")
  eq(vim.fn.filereadable(cache_file()), 0)
end

T["prefetch"]["should fail for a pr the remote does not have"] = function()
  local result = cli("prefetch", "99")
  eq(result.code, 1)
  expect_match(result.stderr, "^fathom prefetch: git fetch failed")
end

T["prefetch"]["should fail for something that is not a pr"] = function()
  local result = cli("prefetch", "nope")
  eq(result.code, 1)
  expect_match(result.stderr, "Not a pull request: nope")
end

T["main"] = MiniTest.new_set()

T["main"]["should print usage and exit 2 for a missing or unknown command"] = function()
  for _, args in ipairs({ {}, { "prefetch" }, { "sync", "5" }, { "prefetch", "5", "extra" } }) do
    local result = cli(unpack(args))
    eq(result.code, 2)
    expect_match(result.stderr, "usage: nvim %-l")
  end
end

return T
