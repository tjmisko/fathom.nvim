-- Headless entry point, for nvim -l:
--
--   nvim -l <fathom.nvim>/lua/fathom/cli.lua prefetch <pr>
--
-- prefetch: fetch the PR, find or create its worktree, refresh its cache, so
-- the next :Fathom <pr> opens without waiting. Run from inside the repository
-- (or give owner/repo#N with pr.repo_dirs set). Not wired to any hook (v1).

local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local plugin_root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(script)))
if not vim.tbl_contains(vim.opt.rtp:get(), plugin_root) then
  vim.opt.rtp:prepend(plugin_root)
end

local M = {}

M.USAGE = "usage: nvim -l lua/fathom/cli.lua prefetch <pr>   (18, #18 or owner/repo#18)"

-- prefetch waits on git fetch, worktree creation and gh at most this long.
M.PREFETCH_TIMEOUT_MS = 300000

---@param text string
local function stderr_write(text)
  io.stderr:write(text .. "\n")
end

---@param text string
local function stdout_write(text)
  io.stdout:write(text .. "\n")
end

---Run prefetch and wait for it.
---@param arg string
---@return integer exit code
function M.prefetch(arg)
  local config = require("fathom.config")
  if not config.get() then
    config.setup({})
  end
  local done, failure, result = false, nil, nil
  require("fathom.pr").prefetch(arg, function(err, prefetched)
    done, failure, result = true, err, prefetched
  end)
  vim.wait(M.PREFETCH_TIMEOUT_MS, function()
    return done
  end, 20)
  if not done then
    stderr_write("fathom prefetch: timed out")
    return 1
  end
  if failure then
    stderr_write("fathom prefetch: " .. failure)
    return 1
  end
  ---@cast result -nil
  stdout_write(result.worktree)
  if result.cache_error then
    -- The worktree is ready; only the title and threads are missing.
    stderr_write("fathom prefetch: cache not refreshed: " .. result.cache_error)
    return 1
  end
  return 0
end

---@param args string[] command-line arguments after the script
---@return integer exit code
function M.main(args)
  local command = args[1]
  if command == "prefetch" and args[2] and args[3] == nil then
    return M.prefetch(args[2])
  end
  stderr_write(M.USAGE)
  return 2
end

-- Run as a script (nvim -l), not when required.
local script_arg = rawget(_G, "arg")
if type(script_arg) == "table" and script_arg[0] and vim.fn.fnamemodify(script_arg[0], ":p") == script then
  local args = {}
  for i = 1, #script_arg do
    args[i] = script_arg[i]
  end
  local code = M.main(args)
  io.stdout:flush()
  io.stderr:flush()
  os.exit(code)
end

return M
