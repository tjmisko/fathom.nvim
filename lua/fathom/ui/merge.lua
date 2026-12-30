-- The merge question: after an approval is on GitHub, whether to merge the
-- PR too, and how. A read-only box with plain keys. It merges only on a key,
-- only the commit that was reviewed, and not where GitHub's rules say no.
local M = {}

local frame = require("fathom.ui.frame")
local github = require("fathom.github")

M.WIDTH = 72
-- GitHub works out whether a PR can be merged only once it is asked.
M.UNKNOWN_RETRIES = 5
M.UNKNOWN_RETRY_MS = 1000

local PAD = 2

---@class fathom.MergeMethod
---@field id "MERGE"|"SQUASH"|"REBASE"
---@field key string
---@field label string

---@type fathom.MergeMethod[]
M.METHODS = {
  { id = "MERGE", key = "m", label = "Create a merge commit" },
  { id = "SQUASH", key = "s", label = "Squash and merge" },
  { id = "REBASE", key = "r", label = "Rebase and merge" },
}

---@class fathom.MergeState
---@field number integer
---@field title string
---@field repo string
---@field commit string the commit that was reviewed: the only one merged
---@field unpushed integer commits in the checkout that the PR does not have
---@field edits integer files with uncommitted edits in the checkout
---@field step "reading"|"ready"|"merging"
---@field status fathom.MergeStatus|nil
---@field error string|nil why reading or merging failed

---Why the PR cannot be merged from here; nil when it can.
---@param status fathom.MergeStatus
---@param commit string
---@return string|nil
function M.blocker(status, commit)
  if status.state == "MERGED" then
    return "It is already merged"
  end
  if status.state ~= "OPEN" then
    return "It is closed"
  end
  if status.head_oid ~= commit then
    return string.format("It has new commits: its head is %s, and you reviewed %s", status.head_oid:sub(1, 7), commit:sub(1, 7))
  end
  if not status.can_push then
    return "You cannot merge in this repository"
  end
  if status.mergeable == "CONFLICTING" or status.merge_state == "DIRTY" then
    return "It has conflicts with " .. status.base
  end
  if status.merge_state == "BLOCKED" then
    return string.format("The rules of %s do not allow it yet: a review or a check is missing", status.base)
  end
  if status.merge_state == "BEHIND" then
    return string.format("It must be brought up to date with %s first", status.base)
  end
  if #status.methods == 0 then
    return "The repository allows no way of merging"
  end
  return nil
end

---What to know before merging.
---@param state fathom.MergeState
---@return string[]
function M.warnings(state)
  local out = {}
  local status = state.status
  if status and status.is_draft then
    table.insert(out, "It is a draft; merging marks it ready first")
  end
  if status and status.merge_state == "UNSTABLE" then
    table.insert(out, "A check failed or is still running")
  end
  if state.unpushed > 0 then
    table.insert(out, string.format("Not in the PR: %d commit%s in your checkout", state.unpushed, state.unpushed == 1 and "" or "s"))
  end
  if state.edits > 0 then
    table.insert(out, string.format("Not in the PR: your edits to %d file%s", state.edits, state.edits == 1 and "" or "s"))
  end
  return out
end

---The ways of merging offered now.
---@param state fathom.MergeState
---@return fathom.MergeMethod[]
function M.methods(state)
  local status = state.status
  if state.step ~= "ready" or not status or M.blocker(status, state.commit) then
    return {}
  end
  return vim.tbl_filter(function(method)
    return vim.tbl_contains(status.methods, method.id)
  end, M.METHODS)
end

---@param state fathom.MergeState
---@param width integer
---@return fathom.Canvas header
---@return fathom.Canvas body
function M.render(state, width)
  local inner = width - PAD * 2
  local pad = { frame.spaces(PAD), nil }
  local header, body = frame.canvas_new(), frame.canvas_new()
  local number = "#" .. state.number
  header.line({ pad, { number .. " ", "FathomMuted" }, { frame.text_truncate(state.title, inner - #number - 1), "FathomTitle" } })
  local base = state.status and state.status.base or "…"
  header.line({ pad, { state.repo .. "  ", "FathomMuted" }, { state.commit:sub(1, 7), "FathomKey" }, { " → ", "FathomFaint" }, { base, "FathomMuted" } })

  local function wrapped(canvas, message, group)
    for _, line in ipairs(frame.text_wrap(message, inner)) do
      canvas.line({ pad, { line, group } })
    end
  end
  if state.step == "reading" then
    wrapped(body, "Asking GitHub whether it can be merged…", "FathomMuted")
  elseif state.step == "merging" then
    wrapped(body, "Merging…", "FathomMuted")
  else
    if state.error then
      wrapped(body, "✗ " .. state.error, "FathomError")
    end
    local blocked = state.status and M.blocker(state.status, state.commit)
    if blocked then
      wrapped(body, blocked, "FathomWarn")
    else
      for _, warning in ipairs(M.warnings(state)) do
        wrapped(body, warning, "FathomWarn")
      end
    end
    if #body.lines > 0 then
      body.line()
    end
    for _, method in ipairs(M.methods(state)) do
      body.line({ pad, { method.key, "FathomKey" }, { "  " .. method.label, nil } })
    end
    if #M.methods(state) == 0 then
      body.line({ pad, { "R", "FathomKey" }, { "  Ask GitHub again", nil } })
    end
    body.line({ pad, { "q", "FathomKey" }, { "  Do not merge", nil } })
  end
  return header, body
end

---Ask whether to merge the PR of `session`. `callback(base)` runs once: with
---the branch it was merged into, or nil when it was not merged.
---@param session FathomPrSession
---@param opts { commit: string, unpushed: integer|nil, edits: integer|nil }
---@param callback fun(base: string|nil)
function M.open(session, opts, callback)
  ---@type fathom.MergeState
  local state = {
    number = session.number,
    title = session.title or "",
    repo = session.repo.slug,
    commit = opts.commit,
    unpushed = opts.unpushed or 0,
    edits = opts.edits or 0,
    step = "reading",
  }
  local request = { slug = session.repo.slug, number = session.number }
  local box, merged_into, answered = nil, nil, false

  local function answer()
    if not answered then
      answered = true
      callback(merged_into)
    end
  end
  local function draw()
    if not frame.frame_is_open(box) then
      return
    end
    local header, body = M.render(state, frame.width_for(box.opts))
    frame.canvas_paint(box.header_buf, header)
    frame.canvas_paint(box.list_buf, body)
    frame.frame_resize(box, #header.lines, #body.lines)
  end
  frame.highlights_setup()
  box = frame.frame_open({
    title = "Merge?",
    width = M.WIDTH,
    on_resize = draw,
    on_close = function()
      -- Closed while GitHub is merging: its answer still ends the round.
      if state.step ~= "merging" then
        answer()
      end
    end,
  })
  vim.bo[box.list_buf].filetype = "fathom_merge"

  local function read(retries)
    state.step, state.error = "reading", nil
    draw()
    github.merge_status(request, nil, function(err, status)
      if answered then
        return
      end
      if status and status.mergeable == "UNKNOWN" and status.state == "OPEN" and retries > 0 then
        vim.defer_fn(function()
          if not answered then
            read(retries - 1)
          end
        end, M.UNKNOWN_RETRY_MS)
        return
      end
      state.step, state.status = "ready", status
      state.error = err or (status and status.mergeable == "UNKNOWN" and "GitHub has not worked out yet whether it can be merged" or nil)
      if state.error then
        state.status = nil
      end
      draw()
    end)
  end

  local function merge(method)
    local status = state.status
    if not status or not vim.tbl_contains(vim.tbl_map(function(offered)
      return offered.id
    end, M.methods(state)), method.id) then
      return
    end
    state.step, state.error = "merging", nil
    draw()
    github.merge(vim.tbl_extend("force", request, {
      commit = state.commit,
      method = method.id,
      status = status,
      blocker = function(now)
        return M.blocker(now, state.commit)
      end,
    }), nil, function(err, now)
      state.step = "ready"
      state.status, state.error = now or status, err
      merged_into = not err and status.base or nil
      if not frame.frame_is_open(box) then
        if err then
          vim.notify(string.format("#%d was not merged: %s", state.number, err), vim.log.levels.ERROR, { title = "fathom.nvim" })
        end
        answer()
        return
      end
      if merged_into then
        frame.frame_close(box)
        return
      end
      draw()
    end)
  end

  local function map(key, fn)
    vim.keymap.set("n", key, fn, { buffer = box.list_buf, nowait = true })
  end
  for _, method in ipairs(M.METHODS) do
    map(method.key, function()
      merge(method)
    end)
  end
  map("R", function()
    if state.step == "ready" then
      read(M.UNKNOWN_RETRIES)
    end
  end)
  for _, key in ipairs({ "q", "<Esc>" }) do
    map(key, function()
      frame.frame_close(box)
    end)
  end
  read(M.UNKNOWN_RETRIES)
end

return M
