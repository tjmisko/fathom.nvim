-- The finish screen of a PR review: one key sends, submits, pauses or
-- abandons it, and settles your edits.
local M = {}

local store = require("review.store")
local storage = require("review.storage")
local export = require("review.export")

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "review.nvim" })
end

local EDIT_CHOICES = { "keep", "commit", "discard" }

---@class ReviewFinishState
---@field session ReviewPrSession
---@field markdown string|nil
---@field edits integer
---@field edit_choice string
---@field buf integer
---@field win integer
---@field busy boolean

---@type ReviewFinishState|nil
local current = nil

---@param state ReviewFinishState
---@return string[] lines, table[] highlights { line, col_start, col_end, group }
local function render(state)
  local s = state.session
  local lines, hls = {}, {}
  local function add(text, group)
    table.insert(lines, text)
    if group then
      table.insert(hls, { #lines - 1, 0, -1, group })
    end
  end
  local function key(k, label, note)
    add(string.format("  %s  %-18s%s", k, label, note or ""))
    table.insert(hls, { #lines - 1, 2, 3, "Special" })
    if note then
      table.insert(hls, { #lines - 1, 23, -1, "Comment" })
    end
  end

  add(string.format(" #%d  %s", s.number, s.title), "Title")
  add(string.format(" %d comments · %d reviewed · %d edited", store.count(), vim.tbl_count(storage.load_reviewed()), state.edits), "Comment")
  add("")
  if s.prompt_buf and vim.api.nvim_buf_is_valid(s.prompt_buf) then
    key("s", "Send to Claude")
  end
  key("c", "Comment")
  key("a", "Approve")
  key("r", "Request changes")
  key("p", "Pause", "keep everything, resume later")
  key("x", "Abandon", "submit nothing, clear comments")
  if state.edits > 0 then
    add("")
    local parts = {}
    for _, choice in ipairs(EDIT_CHOICES) do
      table.insert(parts, choice == state.edit_choice and ("[" .. choice .. "]") or choice)
    end
    key("e", "Edits", table.concat(parts, "  "))
  end
  add("")
  add(" " .. string.rep("─", 60), "NonText")
  if state.markdown then
    vim.list_extend(lines, vim.split(state.markdown, "\n"))
  else
    add(" No comments.", "Comment")
  end
  return lines, hls
end

local ns = vim.api.nvim_create_namespace("review_finish")

---@param state ReviewFinishState
local function redraw(state)
  local lines, hls = render(state)
  vim.bo[state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
  vim.bo[state.buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
  for _, hl in ipairs(hls) do
    vim.api.nvim_buf_set_extmark(state.buf, ns, hl[1], hl[2], {
      end_col = hl[3] >= 0 and hl[3] or #lines[hl[1] + 1],
      hl_group = hl[4],
    })
  end
end

local function close_window()
  if current and vim.api.nvim_win_is_valid(current.win) then
    vim.api.nvim_win_close(current.win, true)
  end
  current = nil
end

---Commit, keep or stash the edits in the PR's checkout.
---@param state ReviewFinishState
---@return boolean kept true when edits stay uncommitted
local function settle_edits(state)
  local s = state.session
  if state.edits == 0 then
    return false
  end
  if state.edit_choice == "commit" then
    local dir = s.worktree
    local add = vim.system({ "git", "-C", dir, "add", "-A" }):wait()
    local commit = add.code == 0 and vim.system({ "git", "-C", dir, "commit", "-q", "-m", "refactor: review edits for #" .. s.number }):wait()
    if commit and commit.code == 0 then
      notify("Committed your edits in " .. dir)
      return false
    end
    notify("Commit failed; kept your edits uncommitted in " .. dir, vim.log.levels.ERROR)
    return true
  end
  if state.edit_choice == "discard" then
    if require("review.pr").stash_edits(s.worktree, s.number) then
      notify("Discarded your edits (recover with: git -C " .. s.worktree .. " stash pop)")
      return false
    end
    notify("Stash failed; kept your edits in " .. s.worktree, vim.log.levels.ERROR)
    return true
  end
  notify("Kept your edits uncommitted in " .. s.worktree)
  return true
end

---End the round: clear comments and marks, settle edits, close the review.
---@param state ReviewFinishState
---@param message string
local function finish_round(state, message)
  local s = state.session
  close_window()
  store.archive_and_clear()
  require("review.marks").clear_all()
  storage.clear_reviewed()
  local kept = settle_edits(state)
  -- Kept edits keep the state dir, so the next open treats them as yours.
  if not kept then
    vim.fn.delete(s.state, "rf")
  end
  notify(message)
  require("review.pr").close_session()
end

---@param state ReviewFinishState
---@return boolean
local function confirm_discard(state)
  if state.edits == 0 or state.edit_choice ~= "discard" then
    return true
  end
  local answer = vim.fn.confirm(string.format("Discard your edits to %d file(s)? They are stashed.", state.edits), "&Discard\n&Cancel", 2)
  return answer == 1
end

local VERDICT = {
  comment = { flag = "--comment", done = "Commented on" },
  approve = { flag = "--approve", done = "Approved" },
  request = { flag = "--request-changes", done = "Requested changes on" },
}

---@param state ReviewFinishState
---@param verdict "comment"|"approve"|"request"
local function submit(state, verdict)
  if not state.markdown and verdict ~= "approve" then
    notify(verdict == "comment" and "No comments to submit" or "Request changes needs a comment", vim.log.levels.WARN)
    return
  end
  if state.busy or not confirm_discard(state) then
    return
  end
  local s = state.session
  local body = vim.fn.tempname()
  vim.fn.writefile(vim.split(state.markdown or "", "\n"), body)
  state.busy = true
  local pr = require("review.pr")
  pr._progress.set("Submitting #" .. s.number .. "…")
  vim.system({
    "gh", "pr", "review", tostring(s.number), "-R", s.repo.slug, VERDICT[verdict].flag, "--body-file", body,
  }, { text = true, cwd = s.repo.root }, function(result)
    vim.schedule(function()
      pr._progress.stop()
      os.remove(body)
      state.busy = false
      if result.code ~= 0 then
        notify("gh pr review failed: " .. vim.trim(result.stderr or ""), vim.log.levels.ERROR)
        return
      end
      finish_round(state, VERDICT[verdict].done .. " #" .. s.number)
    end)
  end)
end

---Append the export to the buffer :Review was called from and save it.
---@param state ReviewFinishState
local function send(state)
  local s = state.session
  if not state.markdown then
    notify("No comments to send", vim.log.levels.WARN)
    return
  end
  if not (s.prompt_buf and vim.api.nvim_buf_is_valid(s.prompt_buf)) or not confirm_discard(state) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(s.prompt_buf, 0, -1, false)
  while #lines > 0 and vim.trim(lines[#lines]) == "" do
    table.remove(lines)
  end
  if #lines > 0 then
    table.insert(lines, "")
  end
  vim.list_extend(lines, vim.split(state.markdown, "\n"))
  vim.api.nvim_buf_set_lines(s.prompt_buf, 0, -1, false, lines)
  vim.api.nvim_buf_call(s.prompt_buf, function()
    vim.cmd("silent write")
  end)
  finish_round(state, "Sent the review of #" .. s.number .. " to the prompt")
end

---@param state ReviewFinishState
local function pause(state)
  local s = state.session
  close_window()
  notify(string.format("Paused #%d. Resume with :Review %d", s.number, s.number))
  require("review.pr").close_session()
end

---@param state ReviewFinishState
local function abandon(state)
  if not confirm_discard(state) then
    return
  end
  finish_round(state, "Abandoned the review of #" .. state.session.number .. "; nothing submitted")
end

---@param session ReviewPrSession
function M.open(session)
  if current and vim.api.nvim_win_is_valid(current.win) then
    vim.api.nvim_set_current_win(current.win)
    return
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "review_finish"
  local width = math.min(vim.o.columns - 4, 100)
  local height = math.max(vim.o.lines - 6, 10)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    border = "rounded",
    title = " Finish review ",
    title_pos = "center",
  })
  vim.wo[win].wrap = true
  vim.wo[win].cursorline = false

  ---@type ReviewFinishState
  local state = {
    session = session,
    markdown = store.count() > 0 and export.generate_markdown() or nil,
    edits = require("review.pr").edit_count(session.worktree),
    edit_choice = "keep",
    buf = buf,
    win = win,
    busy = false,
  }
  current = state
  redraw(state)

  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true })
  end
  if session.prompt_buf and vim.api.nvim_buf_is_valid(session.prompt_buf) then
    map("s", function() send(state) end)
  end
  map("c", function() submit(state, "comment") end)
  map("a", function() submit(state, "approve") end)
  map("r", function() submit(state, "request") end)
  map("p", function() pause(state) end)
  map("x", function() abandon(state) end)
  if state.edits > 0 then
    map("e", function()
      local i = vim.fn.index(EDIT_CHOICES, state.edit_choice) + 1
      state.edit_choice = EDIT_CHOICES[i % #EDIT_CHOICES + 1]
      redraw(state)
    end)
  end
  map("<Esc>", close_window)
  map("q", close_window)
end

---@return ReviewFinishState|nil
function M._current()
  return current
end

return M
