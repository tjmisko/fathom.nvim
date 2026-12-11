-- The end of a PR review round for the existing comment store: submit to
-- GitHub with gh, pause, or end the round. The finish screen itself is
-- lua/fathom/ui/finish.lua; the GitHub submit here stays until the new
-- submit (step 4 of docs/design/new-core.md) replaces it.
local M = {}

local store = require("fathom.store")
local storage = require("fathom.storage")

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "fathom.nvim" })
end

local VERDICT = {
  comment = "--comment",
  approve = "--approve",
  changes = "--request-changes",
}

---Submit a review with `gh pr review`. `callback` runs on the main loop with
---nil on success or the reason it failed.
---@param session FathomPrSession
---@param decision "comment"|"changes"|"approve"
---@param markdown string the review body
---@param callback fun(err: string|nil)
function M.github_submit(session, decision, markdown, callback)
  local flag = VERDICT[decision]
  if not flag then
    vim.schedule(function()
      callback("unknown decision: " .. tostring(decision))
    end)
    return
  end
  local body = vim.fn.tempname()
  vim.fn.writefile(vim.split(markdown or "", "\n"), body)
  local ok, err = pcall(vim.system, {
    "gh", "pr", "review", tostring(session.number), "-R", session.repo.slug, flag, "--body-file", body,
  }, { text = true, cwd = session.repo.root }, function(result)
    vim.schedule(function()
      os.remove(body)
      if result.code ~= 0 then
        local stderr = vim.trim(result.stderr or "")
        callback(stderr ~= "" and stderr or ("gh pr review exited " .. result.code))
        return
      end
      callback(nil)
    end)
  end)
  if not ok then
    os.remove(body)
    vim.schedule(function()
      callback("could not run gh: " .. tostring(err))
    end)
  end
end

---End the round: archive the comments, clear marks and reviewed files, close
---the review. Edits in the PR's checkout stay uncommitted; the state dir is
---kept when there are any, so the next open treats them as yours.
---@param session FathomPrSession
---@param message string
function M.round_end(session, message)
  store.archive_and_clear()
  require("fathom.marks").clear_all()
  storage.clear_reviewed()
  local pr = require("fathom.pr")
  local edits = session.worktree and vim.fn.isdirectory(session.worktree) == 1 and pr.edit_count(session.worktree) or 0
  if edits == 0 then
    vim.fn.delete(session.state, "rf")
  else
    message = message .. string.format("; kept your edits to %d file(s) uncommitted in %s", edits, session.worktree)
  end
  notify(message)
  pr.close_session()
end

---Pause: keep the comments, reviewed files and edits; close the review.
---@param session FathomPrSession
function M.round_pause(session)
  notify(string.format("Paused #%d; drafts kept. Resume with :Fathom %d", session.number, session.number))
  require("fathom.pr").close_session()
end

return M
