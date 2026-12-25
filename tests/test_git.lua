local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match

local git = require("fathom.git")
local process = require("fathom.process")

-- A runner that records each command and answers through `respond`, which
-- returns a result table, or nil to hang (never answer).
local calls
local function runner_stub(respond)
  return function(cmd, opts, on_exit)
    local call = { cmd = cmd, opts = opts, on_exit = on_exit }
    table.insert(calls, call)
    local result = respond(cmd, call)
    if result then
      on_exit(result)
    end
    return {
      kill = function()
        call.killed = true
      end,
    }
  end
end

local function ok(stdout)
  return { code = 0, stdout = stdout or "", stderr = "" }
end

local function failed(stderr, code)
  return { code = code or 1, stdout = "", stderr = stderr or "" }
end

-- Call fn(callback) and wait for the callback; returns its arguments.
local function await(fn, timeout)
  local done, results = false, nil
  fn(function(...)
    done, results = true, { n = select("#", ...), ... }
  end)
  vim.wait(timeout or 1000, function()
    return done
  end, 5)
  if not done then
    return nil
  end
  return unpack(results, 1, results.n)
end

local function args_after_root(cmd)
  return vim.list_slice(cmd, 4)
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      calls = {}
    end,
    post_case = function()
      git.runner_set(nil)
    end,
  },
})

T["process_run"] = MiniTest.new_set()

T["process_run"]["should answer after returning when the runner answers at once"] = function()
  local answered = false
  process.process_run(runner_stub(function()
    return ok("x")
  end), { "x" }, nil, function()
    answered = true
  end)
  eq(answered, false)
  vim.wait(500, function()
    return answered
  end, 5)
  eq(answered, true)
end

T["process_run"]["should give code 127 when the runner throws"] = function()
  local result = await(function(cb)
    process.process_run(function()
      error("ENOENT: no such file")
    end, { "nope" }, nil, cb)
  end)
  eq(result.code, 127)
  expect_match(result.stderr, "ENOENT")
end

T["process_run"]["should time out, kill the process and drop a late answer when it hangs"] = function()
  local answers = {}
  process.process_run(runner_stub(function()
    return nil
  end), { "hang" }, { timeout = 20 }, function(result)
    table.insert(answers, result)
  end)
  vim.wait(500, function()
    return #answers > 0
  end, 5)
  eq(#answers, 1)
  eq(answers[1].code, 124)
  expect_match(answers[1].stderr, "timed out after 20ms")
  eq(calls[1].killed, true)
  calls[1].on_exit(ok("late"))
  vim.wait(50)
  eq(#answers, 1)
end

T["process_run"]["should never answer and never block when it hangs without a timeout"] = function()
  local answered = false
  local started = vim.uv.hrtime()
  process.process_run(runner_stub(function()
    return nil
  end), { "hang" }, nil, function()
    answered = true
  end)
  eq((vim.uv.hrtime() - started) / 1e6 < 50, true)
  vim.wait(50)
  eq(answered, false)
end

T["process_run"]["should fill missing fields of a runner's result"] = function()
  local result = await(function(cb)
    process.process_run(runner_stub(function()
      return { code = 0 }
    end), { "x" }, nil, cb)
  end)
  eq(result, { code = 0, signal = 0, stdout = "", stderr = "" })
end

T["fetch"] = MiniTest.new_set()

T["fetch"]["should fetch every refspec in one git call"] = function()
  git.runner_set(runner_stub(function()
    return ok()
  end))
  local err = await(function(cb)
    git.fetch("/repo", "origin", { "+refs/pull/7/head:refs/remotes/origin/pr/7", "+refs/heads/main:refs/remotes/origin/main" }, nil, cb)
  end)
  eq(err, nil)
  eq(#calls, 1)
  eq(calls[1].cmd, {
    "git", "-C", "/repo", "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "origin",
    "+refs/pull/7/head:refs/remotes/origin/pr/7", "+refs/heads/main:refs/remotes/origin/main",
  })
end

T["fetch"]["should report stderr when git fetch fails"] = function()
  git.runner_set(runner_stub(function()
    return failed("fatal: couldn't find remote ref refs/pull/9/head", 128)
  end))
  local err = await(function(cb)
    git.fetch("/repo", "origin", { "+refs/pull/9/head:refs/remotes/origin/pr/9" }, nil, cb)
  end)
  eq(err, "git fetch failed: fatal: couldn't find remote ref refs/pull/9/head")
end

T["fetch"]["should refuse without refspecs or remote and run nothing"] = function()
  git.runner_set(runner_stub(function()
    return ok()
  end))
  eq(await(function(cb)
    git.fetch("/repo", "origin", {}, nil, cb)
  end), "git fetch needs at least one refspec")
  eq(await(function(cb)
    git.fetch("/repo", "", { "x" }, nil, cb)
  end), "git fetch needs a remote")
  eq(#calls, 0)
end

T["fetch"]["should run fetches into one repository one at a time"] = function()
  local pending = {}
  git.runner_set(runner_stub(function(_, call)
    table.insert(pending, call)
    return nil
  end))
  local done = {}
  git.fetch("/repo", "origin", { "a" }, nil, function()
    table.insert(done, "a")
  end)
  git.fetch("/repo", "origin", { "b" }, nil, function()
    table.insert(done, "b")
  end)
  git.fetch("/other", "origin", { "c" }, nil, function()
    table.insert(done, "c")
  end)
  -- /repo's second fetch waits; /other runs alongside.
  eq(#calls, 2)
  eq(calls[1].cmd[#calls[1].cmd], "a")
  eq(calls[2].cmd[#calls[2].cmd], "c")
  pending[1].on_exit(ok())
  vim.wait(200, function()
    return #calls == 3
  end, 5)
  eq(calls[3].cmd[#calls[3].cmd], "b")
  pending[3].on_exit(ok())
  pending[2].on_exit(ok())
  vim.wait(200, function()
    return #done == 3
  end, 5)
  eq(done, { "a", "b", "c" })
end

T["fetch"]["should let the next fetch run when one fails"] = function()
  local n = 0
  git.runner_set(runner_stub(function()
    n = n + 1
    return n == 1 and failed("boom") or ok()
  end))
  local errs = {}
  git.fetch("/repo", "origin", { "a" }, nil, function(err)
    errs[1] = err or false
  end)
  git.fetch("/repo", "origin", { "b" }, nil, function(err)
    errs[2] = err or false
  end)
  vim.wait(500, function()
    return errs[2] ~= nil
  end, 5)
  expect_match(errs[1], "boom")
  eq(errs[2], false)
end

T["fetch"]["should time out a hanging fetch and free the queue"] = function()
  local n = 0
  git.runner_set(runner_stub(function()
    n = n + 1
    return n > 1 and ok() or nil
  end))
  local errs = {}
  git.fetch("/repo", "origin", { "a" }, { timeout = 20 }, function(err)
    errs[1] = err or false
  end)
  git.fetch("/repo", "origin", { "b" }, nil, function(err)
    errs[2] = err or false
  end)
  vim.wait(500, function()
    return errs[2] ~= nil
  end, 5)
  expect_match(errs[1], "timed out")
  eq(errs[2], false)
end

T["rev_parse"] = MiniTest.new_set()

T["rev_parse"]["should give the commit a revision names"] = function()
  git.runner_set(runner_stub(function()
    return ok("0123abcd\n")
  end))
  local err, oid = await(function(cb)
    git.rev_parse("/repo", "origin/pr/7", cb)
  end)
  eq(err, nil)
  eq(oid, "0123abcd")
  eq(args_after_root(calls[1].cmd), { "rev-parse", "--verify", "--quiet", "origin/pr/7^{commit}" })
end

T["rev_parse"]["should give an error when the revision does not exist"] = function()
  git.runner_set(runner_stub(function()
    return failed("", 1)
  end))
  local err, oid = await(function(cb)
    git.rev_parse("/repo", "nope", cb)
  end)
  eq(err, "unknown revision nope")
  eq(oid, nil)
end

T["rev_parse"]["should give an error when git prints nothing"] = function()
  git.runner_set(runner_stub(function()
    return ok("\n")
  end))
  local err = await(function(cb)
    git.rev_parse("/repo", "x", cb)
  end)
  eq(err, "unknown revision x")
end

T["worktree"] = MiniTest.new_set()

local PORCELAIN = table.concat({
  "worktree /src/repo",
  "HEAD 1111",
  "branch refs/heads/main",
  "",
  "worktree /src/repo-feat-x",
  "HEAD 2222",
  "branch refs/heads/feat/x",
  "",
  "worktree /src/detached",
  "HEAD 3333",
  "detached",
  "",
}, "\n")

T["worktree"]["should parse branches, heads and detached worktrees"] = function()
  eq(git.worktree_list_parse(PORCELAIN), {
    { path = "/src/repo", head = "1111", branch = "main" },
    { path = "/src/repo-feat-x", head = "2222", branch = "feat/x" },
    { path = "/src/detached", head = "3333" },
  })
end

T["worktree"]["should parse nothing from empty or garbage output"] = function()
  eq(git.worktree_list_parse(""), {})
  eq(git.worktree_list_parse(nil), {})
  eq(git.worktree_list_parse("HEAD 1111\nbranch refs/heads/x\n"), {})
end

T["worktree"]["should parse crlf line endings"] = function()
  eq(git.worktree_list_parse("worktree /a\r\nHEAD 1\r\nbranch refs/heads/b\r\n"), { { path = "/a", head = "1", branch = "b" } })
end

T["worktree"]["should find the checkout of a branch"] = function()
  git.runner_set(runner_stub(function()
    return ok(PORCELAIN)
  end))
  local err, path = await(function(cb)
    git.worktree_find_branch("/src/repo", "feat/x", cb)
  end)
  eq(err, nil)
  eq(path, "/src/repo-feat-x")
end

T["worktree"]["should find no checkout for a branch nobody has, nor a prefix of one"] = function()
  git.runner_set(runner_stub(function()
    return ok(PORCELAIN)
  end))
  local err, path = await(function(cb)
    git.worktree_find_branch("/src/repo", "feat", cb)
  end)
  eq(err, nil)
  eq(path, nil)
end

T["worktree"]["should pass on a failure to list worktrees"] = function()
  git.runner_set(runner_stub(function()
    return failed("fatal: not a git repository", 128)
  end))
  local err, path = await(function(cb)
    git.worktree_find_branch("/nowhere", "x", cb)
  end)
  expect_match(err, "not a git repository")
  eq(path, nil)
end

T["worktree"]["should create a new branch at start when the branch does not exist"] = function()
  git.runner_set(runner_stub(function(cmd)
    if cmd[4] == "show-ref" then
      return failed("", 1)
    end
    return ok()
  end))
  local err, path = await(function(cb)
    git.worktree_create("/src/repo", { branch = "feat/x", start = "origin/pr/7", upstream = "origin/feat/x" }, cb)
  end)
  eq(err, nil)
  eq(path, "/src/repo-feat-x")
  eq(args_after_root(calls[1].cmd), { "show-ref", "--verify", "--quiet", "refs/heads/feat/x" })
  eq(args_after_root(calls[2].cmd), { "worktree", "add", "--quiet", "-b", "feat/x", "/src/repo-feat-x", "origin/pr/7" })
  eq(calls[3].cmd, { "git", "-C", "/src/repo-feat-x", "branch", "--quiet", "--set-upstream-to=origin/feat/x" })
end

T["worktree"]["should check out an existing branch without creating it"] = function()
  git.runner_set(runner_stub(function()
    return ok()
  end))
  local err = await(function(cb)
    git.worktree_create("/src/repo", { branch = "feat", start = "origin/pr/7", path = "/wt" }, cb)
  end)
  eq(err, nil)
  eq(args_after_root(calls[2].cmd), { "worktree", "add", "--quiet", "/wt", "feat" })
  eq(#calls, 2)
end

T["worktree"]["should still give the path when setting the upstream fails"] = function()
  git.runner_set(runner_stub(function(cmd)
    if cmd[4] == "branch" then
      return failed("no such upstream")
    end
    return ok()
  end))
  local err, path = await(function(cb)
    git.worktree_create("/src/repo", { branch = "b", start = "s", path = "/wt", upstream = "origin/b" }, cb)
  end)
  eq(err, nil)
  eq(path, "/wt")
end

T["worktree"]["should report a failed worktree add"] = function()
  git.runner_set(runner_stub(function(cmd)
    if cmd[4] == "worktree" then
      return failed("fatal: '/wt' already exists", 128)
    end
    return ok()
  end))
  local err, path = await(function(cb)
    git.worktree_create("/src/repo", { branch = "b", start = "s", path = "/wt" }, cb)
  end)
  expect_match(err, "already exists")
  eq(path, nil)
end

T["worktree"]["should use the last line a worktree_cmd prints as the path"] = function()
  git.runner_set(runner_stub(function()
    return ok("created\n/custom/feature\n")
  end))
  local err, path = await(function(cb)
    git.worktree_create("/src/repo", { branch = "feature", start = "s", cmd = { "make-wt", "feature" } }, cb)
  end)
  eq(err, nil)
  eq(path, "/custom/feature")
  eq(calls[1].cmd, { "make-wt", "feature" })
  eq(calls[1].opts.cwd, "/src/repo")
end

T["worktree"]["should report a worktree_cmd that prints nothing or fails"] = function()
  git.runner_set(runner_stub(function()
    return ok("\n  \n")
  end))
  eq(await(function(cb)
    git.worktree_create("/src/repo", { branch = "f", start = "s", cmd = { "x" } }, cb)
  end), "pr.worktree_cmd printed no path")
  git.runner_set(runner_stub(function()
    return failed("nope")
  end))
  eq(await(function(cb)
    git.worktree_create("/src/repo", { branch = "f", start = "s", cmd = { "x" } }, cb)
  end), "pr.worktree_cmd failed: nope")
end

T["worktree"]["should refuse a spec without a branch"] = function()
  git.runner_set(runner_stub(function()
    return ok()
  end))
  eq(await(function(cb)
    git.worktree_create("/src/repo", { branch = "", start = "s" }, cb)
  end), "worktree needs a branch")
  eq(#calls, 0)
end

T["diff_text"] = MiniTest.new_set()

local DIFF_ARGS = require("fathom.core.anchor").DIFF_ARGS

T["diff_text"]["should diff two commits, or from their merge base when asked"] = function()
  git.runner_set(runner_stub(function()
    return ok("diff --git a/x b/x\n")
  end))
  local err, text = await(function(cb)
    git.diff_text("/repo", "aaa", "bbb", nil, cb)
  end)
  eq(err, nil)
  eq(text, "diff --git a/x b/x\n")
  eq(args_after_root(calls[1].cmd), vim.iter({ "diff", DIFF_ARGS, "aaa", "bbb", "--" }):flatten():totable())
  await(function(cb)
    git.diff_text("/repo", "origin/main", "origin/pr/7", { merge_base = true }, cb)
  end)
  eq(args_after_root(calls[2].cmd), vim.iter({ "diff", DIFF_ARGS, "origin/main...origin/pr/7", "--" }):flatten():totable())
end

T["diff_text"]["should give empty text for identical commits"] = function()
  git.runner_set(runner_stub(function()
    return ok("")
  end))
  local err, text = await(function(cb)
    git.diff_text("/repo", "a", "a", nil, cb)
  end)
  eq(err, nil)
  eq(text, "")
end

T["diff_text"]["should report a bad revision"] = function()
  git.runner_set(runner_stub(function()
    return failed("fatal: bad revision 'zzz'", 128)
  end))
  local err, text = await(function(cb)
    git.diff_text("/repo", "zzz", "a", nil, cb)
  end)
  eq(err, "git diff failed: fatal: bad revision 'zzz'")
  eq(text, nil)
end

T["refs"] = MiniTest.new_set()

T["refs"]["should list the short names of refs at a commit, sorted"] = function()
  git.runner_set(runner_stub(function()
    return ok("refs/remotes/origin/zeta\nrefs/remotes/origin/feat/x\n")
  end))
  local err, names = await(function(cb)
    git.refs_pointing_at("/repo", "refs/remotes/origin/", "abc", cb)
  end)
  eq(err, nil)
  eq(names, { "feat/x", "zeta" })
  eq(args_after_root(calls[1].cmd), { "for-each-ref", "--points-at=abc", "--format=%(refname)", "refs/remotes/origin/" })
end

T["refs"]["should give the remote's default branch, or nil when it has none"] = function()
  git.runner_set(runner_stub(function()
    return ok("refs/remotes/origin/trunk\n")
  end))
  local err, branch = await(function(cb)
    git.remote_default_branch("/repo", "origin", cb)
  end)
  eq(err, nil)
  eq(branch, "trunk")
  git.runner_set(runner_stub(function()
    return failed("", 1)
  end))
  err, branch = await(function(cb)
    git.remote_default_branch("/repo", "origin", cb)
  end)
  eq(err, nil)
  eq(branch, nil)
end

T["remote_head_query"] = MiniTest.new_set()

T["remote_head_query"]["should read the branch from ls-remote --symref when the remote names one"] = function()
  git.runner_set(runner_stub(function()
    return ok("ref: refs/heads/trunk\tHEAD\n4b825dc642cb6eb9a060e54bf8d69288fbee4904\tHEAD\n")
  end))
  local err, branch = await(function(cb)
    git.remote_head_query("/repo", "origin", nil, cb)
  end)
  eq({ err, branch }, { nil, "trunk" })
  eq(args_after_root(calls[1].cmd), { "ls-remote", "--symref", "origin", "HEAD" })
end

T["remote_head_query"]["should answer nil when the remote names no branch"] = function()
  for _, stdout in ipairs({ "", "4b825dc\tHEAD\n", "ref: refs/tags/v1\tHEAD\n", "garbage" }) do
    git.runner_set(runner_stub(function()
      return ok(stdout)
    end))
    local err, branch = await(function(cb)
      git.remote_head_query("/repo", "origin", nil, cb)
    end)
    eq({ err, branch }, { nil, nil })
  end
end

T["remote_head_query"]["should report an error when ls-remote fails"] = function()
  git.runner_set(runner_stub(function()
    return failed("fatal: could not read from remote", 128)
  end))
  local err, branch = await(function(cb)
    git.remote_head_query("/repo", "origin", nil, cb)
  end)
  expect_match(err, "could not read from remote")
  eq(branch, nil)
end

T["real git"] = MiniTest.new_set()

T["real git"]["should fetch a pr ref and create its worktree in a real repository"] = function()
  local dir = vim.uv.fs_realpath(vim.fn.tempname()) or vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  dir = vim.uv.fs_realpath(dir)
  local function sh(...)
    local cmd = { "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", ... }
    local out = vim.fn.system(cmd)
    assert(vim.v.shell_error == 0, table.concat(cmd, " ") .. "\n" .. out)
    return out
  end
  sh("init", "-q", "--bare", dir .. "/origin.git")
  sh("init", "-q", "--initial-branch=main", dir .. "/seed")
  vim.fn.writefile({ "one" }, dir .. "/seed/a.txt")
  sh("-C", dir .. "/seed", "add", ".")
  sh("-C", dir .. "/seed", "commit", "-q", "-m", "base")
  sh("-C", dir .. "/seed", "checkout", "-q", "-b", "feature")
  vim.fn.writefile({ "two" }, dir .. "/seed/a.txt")
  sh("-C", dir .. "/seed", "commit", "-q", "-am", "feature")
  sh("-C", dir .. "/seed", "push", "-q", dir .. "/origin.git", "main", "feature")
  sh("-C", dir .. "/origin.git", "update-ref", "refs/pull/7/head", "refs/heads/feature")
  sh("clone", "-q", dir .. "/origin.git", dir .. "/repo")
  local root = dir .. "/repo"

  eq(await(function(cb)
    git.fetch(root, "origin", { "+refs/pull/7/head:refs/remotes/origin/pr/7", "+refs/heads/feature*:refs/remotes/origin/feature*" }, nil, cb)
  end, 10000), nil)
  local err, oid = await(function(cb)
    git.rev_parse(root, "origin/pr/7", cb)
  end, 5000)
  eq(err, nil)
  eq(oid, vim.trim(sh("-C", root, "rev-parse", "origin/feature")))

  local create_err, path = await(function(cb)
    git.worktree_create(root, { branch = "feature", start = "origin/pr/7", upstream = "origin/feature" }, cb)
  end, 10000)
  eq(create_err, nil)
  eq(path, dir .. "/repo-feature")
  eq(vim.trim(sh("-C", path, "rev-parse", "--abbrev-ref", "@{u}")), "origin/feature")
  local _, found = await(function(cb)
    git.worktree_find_branch(root, "feature", cb)
  end, 5000)
  eq(found, path)

  local _, text = await(function(cb)
    git.diff_text(root, "origin/main", "origin/pr/7", { merge_base = true }, cb)
  end, 5000)
  expect_match(text, "%-one\n%+two")
  local _, default = await(function(cb)
    git.remote_default_branch(root, "origin", cb)
  end, 5000)
  eq(default, "main")
  vim.fn.delete(dir, "rf")
end

T["real git"]["should give the same diff whatever the user's git config says about diffs"] = function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir .. "/a/sub", "p")
  local function sh(...)
    return vim.trim(H.git(dir, ...))
  end
  local lines = {}
  for number = 1, 60 do
    lines[number] = "line " .. number
  end
  sh("init", "-q")
  vim.fn.writefile({ "*.txt diff=upper" }, dir .. "/.gitattributes")
  vim.fn.writefile(lines, dir .. "/a/x.txt")
  vim.fn.writefile(lines, dir .. "/a/old name.txt")
  sh("add", ".")
  sh("commit", "-q", "-m", "one")
  lines[5], lines[20] = "changed", "changed too"
  vim.fn.writefile(lines, dir .. "/a/x.txt")
  sh("mv", "a/old name.txt", "a/new name.txt")
  sh("commit", "-q", "-am", "two")
  local function diff()
    local err, text = await(function(cb)
      git.diff_text(dir, "HEAD^", "HEAD", nil, cb)
    end, 5000)
    eq(err, nil)
    return text
  end
  local plain = diff()
  expect_match(plain, "--- a/a/x.txt", true)
  for name, value in pairs({
    ["diff.context"] = "12",
    ["diff.interHunkContext"] = "20",
    ["diff.noprefix"] = "true",
    ["diff.mnemonicPrefix"] = "true",
    ["diff.srcPrefix"] = "x/",
    ["diff.renames"] = "false",
    ["diff.external"] = "false",
    ["diff.upper.textconv"] = "tr a-z A-Z <",
    ["color.ui"] = "always",
  }) do
    sh("config", name, value)
    eq({ name, diff() }, { name, plain })
    sh("config", "--unset", name)
  end
  vim.fn.delete(dir, "rf")
end

T["untracked_in_the_way"] = MiniTest.new_set()

T["untracked_in_the_way"]["should name ignored files the move would replace, and no tracked ones"] = function()
  local root = vim.fn.tempname()
  vim.fn.mkdir(root .. "/dir", "p")
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(root .. "/" .. path), "p")
    vim.fn.writefile({ text }, root .. "/" .. path)
  end
  H.git(root, "init", "-q", "--initial-branch=main")
  write("swap", "a tracked file, a directory after the move")
  write("dir/tracked", "a tracked directory, a file after it")
  vim.fn.writefile({ "ignored", "conf", "out", "[[]odd]*" }, root .. "/.gitignore")
  H.git(root, "add", "-A")
  H.git(root, "commit", "-q", "-m", "one")
  H.git(root, "rm", "-q", "-r", "swap", "dir")
  write("swap/inside", "x")
  write("dir", "x")
  write("ignored", "theirs")
  write("conf/inside", "theirs")
  write("out", "theirs")
  write("[odd] name", "theirs")
  write("new", "theirs")
  H.git(root, "add", "-A", "-f")
  H.git(root, "commit", "-q", "-m", "two")
  H.git(root, "checkout", "-q", "--detach", "HEAD~1")
  local function in_the_way()
    local answer
    git.untracked_in_the_way(root, "HEAD", "main", function(err, paths)
      answer = { err = err, paths = paths }
    end)
    vim.wait(5000, function()
      return answer ~= nil
    end, 5)
    table.sort(answer.paths or {})
    return answer
  end
  eq(in_the_way(), { paths = {} })
  write("ignored", "mine")
  write("conf", "mine: a file where the move wants a directory")
  write("out/deep", "mine: a directory where the move wants a file")
  write("[odd] name", "mine")
  eq(in_the_way(), { paths = { "[odd] name", "conf", "ignored", "out/deep" } })
  vim.fn.delete(root, "rf")
end

return T
