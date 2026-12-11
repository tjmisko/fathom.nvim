-- Run a process without blocking, through a runner with vim.system's shape.
-- git.lua and github.lua go through here, so tests replace the runner and
-- make a process hang, fail or answer partway, without spawning anything.

local M = {}

---@alias fathom.Runner fun(cmd: string[], opts: table, on_exit: fun(result: vim.SystemCompleted)): any

---The real runner: vim.system.
---@type fathom.Runner
function M.runner_system(cmd, opts, on_exit)
  return vim.system(cmd, opts, on_exit)
end

M.CODE_SPAWN_FAILED = 127
M.CODE_TIMED_OUT = 124

---@class fathom.ProcessOpts
---@field cwd string|nil
---@field timeout integer|nil ms; nil waits as long as the process runs

---Run `cmd` and call `callback(result)` exactly once, on the main loop, never
---before this returns. A runner that throws gives code 127 with the error in
---stderr. With `opts.timeout`, a process that has not answered in time is
---killed (when the runner returned a handle with :kill) and gives code 124;
---an answer after that is dropped.
---@param runner fathom.Runner
---@param cmd string[]
---@param opts fathom.ProcessOpts|nil
---@param callback fun(result: vim.SystemCompleted)
function M.process_run(runner, cmd, opts, callback)
  opts = opts or {}
  local answered = false
  local timer = nil

  local function answer(result)
    if answered then
      return
    end
    answered = true
    if timer and not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    vim.schedule(function()
      callback({
        code = result.code or 0,
        signal = result.signal or 0,
        stdout = result.stdout or "",
        stderr = result.stderr or "",
      })
    end)
  end

  local ok, handle = pcall(runner, cmd, { cwd = opts.cwd, text = true }, answer)
  if not ok then
    answer({ code = M.CODE_SPAWN_FAILED, stderr = tostring(handle) })
    return
  end
  if not opts.timeout or answered then
    return
  end
  timer = vim.uv.new_timer()
  timer:start(opts.timeout, 0, function()
    if answered then
      return
    end
    if type(handle) == "table" and type(handle.kill) == "function" then
      pcall(handle.kill, handle, 15)
    end
    answer({ code = M.CODE_TIMED_OUT, stderr = string.format("timed out after %dms", opts.timeout) })
  end)
end

---One line describing a failed result: stderr when there is any.
---@param label string what ran, e.g. "git fetch"
---@param result vim.SystemCompleted
---@return string
function M.process_error(label, result)
  local stderr = vim.trim(result.stderr or "")
  if stderr ~= "" then
    return string.format("%s failed: %s", label, stderr)
  end
  return string.format("%s exited %d", label, result.code)
end

return M
