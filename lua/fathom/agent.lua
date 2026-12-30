-- Sending a review to a coding agent: detect the agent's prompt buffer,
-- write the export into the prompt, and end the editor session with exit
-- status 0 (agents drop the edit on a non-zero exit, so :cq is never used).
--
-- Agents strip trailing whitespace from the prompt. The export never relies
-- on it: no two-space line breaks, no meaningful trailing blanks; structure
-- comes from leading indentation and blank lines only.
local M = {}

---@param value any
---@return boolean
local function string_nonempty(value)
  return type(value) == "string" and value ~= ""
end

---@param path string
---@return string path with forward slashes and no trailing slash
local function path_normalize(path)
  local normalized = path:gsub("\\", "/"):gsub("/+$", "")
  return normalized
end

---The temp directories a prompt file may live under: $TMPDIR, /tmp, and the
---parent of Neovim's own temp files. Each also as its resolved path, so a
---symlinked temp dir (macOS /var -> /private/var) matches either way.
---@param env table<string, string>
---@return string[]
function M.temp_dirs_default(env)
  local candidates = { "/tmp" }
  if string_nonempty(env.TMPDIR) then
    table.insert(candidates, 1, env.TMPDIR)
  end
  local ok, tempname = pcall(vim.fn.tempname)
  if ok and string_nonempty(tempname) then
    table.insert(candidates, vim.fs.dirname(tempname))
  end
  local dirs = {}
  for _, dir in ipairs(candidates) do
    if string_nonempty(dir) then
      table.insert(dirs, dir)
      local resolved = vim.fn.resolve(dir)
      if string_nonempty(resolved) and resolved ~= dir then
        table.insert(dirs, resolved)
      end
    end
  end
  return dirs
end

---Is `path` a markdown file somewhere under one of `temp_dirs`?
---@param path string normalized
---@param temp_dirs string[]
---@return boolean
local function path_is_temp_markdown(path, temp_dirs)
  if not path:lower():match("%.md$") then
    return false
  end
  for _, dir in ipairs(temp_dirs) do
    if string_nonempty(dir) then
      local prefix = path_normalize(dir) .. "/"
      if prefix ~= "/" and path:sub(1, #prefix) == prefix then
        return true
      end
    end
  end
  return false
end

---The agent whose prompt file this is: "Codex", "pi", "Claude Code", or nil
---when the buffer is not an agent's prompt.
---
---Codex and pi are told by the prompt's path. Environment variables (pi's
---AI_AGENT=pi or PI_CODING_AGENT, Claude Code's AI_AGENT=claude-code* or
---CLAUDECODE=1) count only for a markdown file under a temp directory, so an
---editor an agent started on a source file is never taken for its prompt.
---@param path string|nil the buffer's file
---@param env table<string, string>|nil environment; defaults to vim.env
---@param temp_dirs string[]|nil defaults to temp_dirs_default(env)
---@return string|nil
function M.agent_detect(path, env, temp_dirs)
  if not string_nonempty(path) then
    return nil
  end
  ---@cast path string
  env = env or vim.env
  path = path_normalize(path)
  if path:match("/%.codex/editor/%.tmp[^/]*%.md$") then
    return "Codex"
  end
  if path:match("/pi%-editor%-[^/]*/prompt%.md$") then
    return "pi"
  end
  if not path_is_temp_markdown(path, temp_dirs or M.temp_dirs_default(env)) then
    return nil
  end
  local ai_agent = string_nonempty(env.AI_AGENT) and env.AI_AGENT or ""
  if ai_agent == "pi" or string_nonempty(env.PI_CODING_AGENT) then
    return "pi"
  end
  if ai_agent:sub(1, #"claude-code") == "claude-code" or env.CLAUDECODE == "1" then
    return "Claude Code"
  end
  return nil
end

---The agent's name for the finish screen: detected, else "agent".
---@param path string|nil
---@param env table<string, string>|nil
---@return string
function M.agent_name(path, env)
  return M.agent_detect(path, env) or "agent"
end

---@param draft fathom.Draft
---@return string
local function draft_location(draft)
  local anchor = draft.anchor
  if not anchor then
    return draft.reply_to and ("reply to thread " .. draft.reply_to) or "general"
  end
  if not anchor.line then
    return anchor.path
  end
  local old = anchor.side == "LEFT" and "~" or ""
  if anchor.line_end and anchor.line_end ~= anchor.line then
    return string.format("%s:%s%d-%s%d", anchor.path, old, anchor.line, old, anchor.line_end)
  end
  return string.format("%s:%s%d", anchor.path, old, anchor.line)
end

---Lines of `text` with trailing whitespace removed and blank lines empty.
---@param text string
---@return string[]
local function lines_clean(text)
  local out = {}
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    local cleaned = line:gsub("%s+$", "")
    table.insert(out, cleaned)
  end
  while #out > 0 and out[1] == "" do
    table.remove(out, 1)
  end
  while #out > 0 and out[#out] == "" do
    table.remove(out)
  end
  return out
end

---The review with its drafts on the lines the files on disk have now. A PR
---review's lines are those of the commit under review, but an agent reads the
---checkout, where you may have edited above them. Outdated drafts and the old
---side stay as they are.
---@param review fathom.Review
---@param session table|nil the open review
---@return fathom.Review review itself when nothing moves
function M.review_on_disk(review, session)
  if type(session) ~= "table" or session.kind == "local" or not session.worktree then
    return review
  end
  local line_map = require("fathom.line_map")
  local copy = vim.deepcopy(review)
  for _, draft in ipairs(copy.drafts) do
    local anchor = draft.anchor
    if anchor and anchor.line and anchor.side ~= "LEFT" and not draft.outdated then
      local place = { root = session.worktree, rev = anchor.commit, path = anchor.path }
      local first, last = line_map.on_disk(place, anchor.line, anchor.line_end or anchor.line)
      anchor.line, anchor.line_end = first, last > first and last or nil
    end
  end
  return copy
end

---The review as markdown: the body, then the header and a numbered list of
---drafts. A draft's later lines are indented under its item. No line ends in
---whitespace. Empty when there is neither a body nor a draft.
---@param review { body: string|nil, drafts: fathom.Draft[]|nil }
---@param header string|nil text before the list; nil uses config export.header
---@return string
function M.agent_export(review, header)
  if header == nil then
    local ok, config = pcall(require, "fathom.config")
    header = ok and (config.get().export or {}).header or ""
  end
  local out = {}
  local body = lines_clean(review.body or "")
  vim.list_extend(out, body)

  local drafts = {}
  for _, draft in ipairs(review.drafts or {}) do
    if type(draft.body) == "string" and vim.trim(draft.body) ~= "" then
      table.insert(drafts, draft)
    end
  end
  if #drafts == 0 then
    return table.concat(out, "\n")
  end

  local header_lines = lines_clean(header or "")
  if #header_lines > 0 then
    if #out > 0 then
      table.insert(out, "")
    end
    vim.list_extend(out, header_lines)
  end
  if #out > 0 then
    table.insert(out, "")
  end
  for index, draft in ipairs(drafts) do
    local marker = string.format("%d. ", index)
    local text = lines_clean(draft.body)
    -- An outdated draft's lines are on a commit the review moved past.
    local outdated = draft.outdated and " (outdated)" or ""
    table.insert(out, string.format("%s**[%s]** `%s`%s - %s", marker, draft.type:upper(), draft_location(draft), outdated, text[1] or ""))
    local indent = string.rep(" ", #marker)
    for i = 2, #text do
      table.insert(out, text[i] == "" and "" or (indent .. text[i]))
    end
  end
  return table.concat(out, "\n")
end

---The export of a finished review, for the agent's prompt and the clipboard.
---The decision comes first when it is to approve or to request changes. A
---comment is said only when the review has nothing else, so it is never empty.
---@param review fathom.Review
---@param header string|nil as in agent_export
---@return string
function M.review_export(review, header)
  local export = M.agent_export(review, header)
  if export ~= "" and review.decision == "comment" then
    return export
  end
  local texts = require("fathom.core.review").DECISION_TEXT
  local decision = texts[review.decision] or texts.comment
  return export == "" and decision or (decision .. "\n\n" .. export)
end

---@class fathom.PromptTarget
---@field buf integer|nil the prompt buffer, used when it is still valid
---@field path string|nil the prompt file, used when the buffer is gone

---Lines of the prompt with the export appended after one blank line. Blank
---lines at the end of the prompt are dropped first, so it does not matter
---whether the agent left trailing whitespace or newlines.
---@param existing string[]
---@param markdown string
---@return string[]
function M.prompt_lines(existing, markdown)
  local lines = vim.deepcopy(existing)
  while #lines > 0 and vim.trim(lines[#lines]) == "" do
    table.remove(lines)
  end
  if #lines > 0 then
    table.insert(lines, "")
  end
  vim.list_extend(lines, vim.split(markdown, "\n", { plain = true }))
  return lines
end

---Append the export to the prompt and save it.
---@param target fathom.PromptTarget
---@param markdown string
---@return boolean|nil ok
---@return string|nil err
function M.agent_prompt_write(target, markdown)
  if type(target) ~= "table" then
    return nil, "no prompt to write to"
  end
  if type(markdown) ~= "string" or vim.trim(markdown) == "" then
    return nil, "nothing to send"
  end
  local buf = target.buf
  if buf and vim.api.nvim_buf_is_valid(buf) then
    local name = vim.api.nvim_buf_get_name(buf)
    if name == "" then
      return nil, "the prompt buffer has no file"
    end
    local lines_before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local lines = M.prompt_lines(lines_before, markdown)
    local was_modifiable = vim.bo[buf].modifiable
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = was_modifiable
    local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
      vim.cmd("silent write!")
    end)
    if not ok then
      -- As it was, or a retry would add the review a second time.
      vim.bo[buf].modifiable = true
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines_before)
      vim.bo[buf].modifiable = was_modifiable
      return nil, "could not save the prompt: " .. (tostring(err):match("E%d+:[^\n]*") or tostring(err))
    end
    return true
  end
  local path = target.path
  if not string_nonempty(path) then
    return nil, "the prompt buffer is gone"
  end
  local existing = {}
  if vim.fn.filereadable(path) == 1 then
    local read_ok, read = pcall(vim.fn.readfile, path)
    if not read_ok then
      return nil, "could not read the prompt: " .. tostring(read)
    end
    existing = read
  end
  local ok, result = pcall(vim.fn.writefile, M.prompt_lines(existing, markdown), path)
  if not ok or result ~= 0 then
    return nil, "could not write the prompt: " .. tostring(ok and path or result)
  end
  return true
end

---Quit Neovim. Replaced in tests. Always a plain quit, never :cq.
function M.quit()
  vim.cmd("qall")
end

---End the editor session with exit status 0, so the agent keeps the prompt.
---Saves what can be saved first; if Neovim still cannot quit (an unsaved
---buffer), it says so and stays open rather than exiting non-zero.
---@return boolean quit_requested
function M.agent_session_end()
  pcall(vim.cmd, "silent! wall")
  local ok, err = pcall(M.quit)
  if ok then
    return true
  end
  vim.notify(
    "Sent to the agent, but Neovim could not quit: " .. tostring(err) .. ". Quit with :qa (not :cq).",
    vim.log.levels.WARN,
    { title = "fathom.nvim" }
  )
  return false
end

return M
