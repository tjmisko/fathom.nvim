-- Has codediff fetch its native library and file watcher, then quits; run by
-- `make deps`. Exits with an error when the watcher does not arrive in time.
local WATCHER_TIMEOUT_MS = 2 * 60 * 1000

require("codediff.core.diff")

local watcher_settled = false
require("codediff.core.installer.watcher").ensure(function()
  watcher_settled = true
end)

if vim.wait(WATCHER_TIMEOUT_MS, function()
  return watcher_settled
end, 50) then
  vim.cmd("qall!")
end
io.stderr:write("codediff's file watcher did not install in time\n")
vim.cmd("cquit 1")
